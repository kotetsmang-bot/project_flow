-- 30_postpone_evidence.sql
-- Tambah dukungan lampiran bukti foto / file (opsional, disimpan privat di Google Drive)
-- pada fitur Postpone (Ditunda) untuk Project, Task, Subtask, dan Job Order.

-- 1. Tambah kolom postponeEvidenceJson (idempoten)
ALTER TABLE projectflow_import."Projects"
  ADD COLUMN IF NOT EXISTS "postponeEvidenceJson" text;

ALTER TABLE projectflow_import."Tasks"
  ADD COLUMN IF NOT EXISTS "postponeEvidenceJson" text;

ALTER TABLE projectflow_import."Subtasks"
  ADD COLUMN IF NOT EXISTS "postponeEvidenceJson" text;

ALTER TABLE projectflow_import."JobOrders"
  ADD COLUMN IF NOT EXISTS "postponeEvidenceJson" text;

ALTER TABLE public.projectflow_drive_evidence_staging
  DROP CONSTRAINT IF EXISTS projectflow_drive_evidence_staging_scope_check;

ALTER TABLE public.projectflow_drive_evidence_staging
  ADD CONSTRAINT projectflow_drive_evidence_staging_scope_check
  CHECK (scope = ANY (ARRAY['task-progress'::text, 'job-order'::text, 'field-form'::text, 'project-document'::text, 'material-reference'::text, 'postpone-evidence'::text]));

-- 2. Perbarui RPC projectflow_set_postpone_state agar mendukung p_evidence jsonb
DROP FUNCTION IF EXISTS public.projectflow_set_postpone_state(text, text, text, text, text);
DROP FUNCTION IF EXISTS public.projectflow_set_postpone_state(text, text, text, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.projectflow_set_postpone_state(
  p_entity_type text,
  p_id text,
  p_action text,
  p_reason text DEFAULT '',
  p_resume_date text DEFAULT '',
  p_evidence jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_entity text := lower(trim(coalesce(p_entity_type, '')));
  v_act text := lower(trim(coalesce(p_action, '')));
  v_reason text := trim(coalesce(p_reason, ''));
  v_resume_date text := trim(coalesce(p_resume_date, ''));
  v_now text := to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_proj record;
  v_task record;
  v_sub record;
  v_job record;
  v_creator text := '';
  v_creator_active boolean := false;
  v_creator_label text := '';
  v_title text := '';
  v_prev_status text := '';
  v_new_status text := '';
  v_allowed boolean := false;
  v_entity_label text := '';
  v_project_id text := '';
  v_task_id text := '';
  v_ev_input jsonb := coalesce(p_evidence, '[]'::jsonb);
  v_ev_item jsonb;
  v_ev_clean jsonb := '[]'::jsonb;
  v_ev_json text := '';
  v_file_id text;
  v_file_name text;
  v_file_mime text;
  v_stage_size bigint;
  v_total_bytes bigint := 0;
BEGIN
  SELECT * INTO v_user
  FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
  END IF;

  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF 'director' = ANY(v_roles) AND NOT ('admin' = ANY(v_roles)) THEN
    RAISE EXCEPTION 'Direksi hanya memiliki akses pantau dan tidak dapat mengubah status Postpone/Resume.' USING ERRCODE = '42501';
  END IF;

  IF v_entity IN ('job-order', 'joborder', 'job_order') THEN
    v_entity := 'job_order';
  END IF;
  IF v_entity NOT IN ('project', 'task', 'subtask', 'job_order') THEN
    RAISE EXCEPTION 'Jenis pekerjaan tidak valid.';
  END IF;
  IF v_act NOT IN ('postpone', 'resume') THEN
    RAISE EXCEPTION 'Aksi tidak valid. Pilih postpone atau resume.';
  END IF;
  IF coalesce(trim(p_id), '') = '' THEN
    RAISE EXCEPTION 'ID pekerjaan tidak valid.';
  END IF;

  IF v_act = 'postpone' THEN
    IF v_reason = '' THEN
      RAISE EXCEPTION 'Alasan penundaan (Postpone) wajib diisi.';
    END IF;
    IF length(v_reason) > 2000 THEN
      RAISE EXCEPTION 'Alasan penundaan maksimal 2.000 karakter.';
    END IF;
    IF v_resume_date <> '' AND v_resume_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
      RAISE EXCEPTION 'Format estimasi tanggal lanjut tidak valid (YYYY-MM-DD).';
    END IF;
    IF jsonb_typeof(v_ev_input) IS DISTINCT FROM 'array' THEN
      RAISE EXCEPTION 'Daftar bukti penundaan tidak valid.';
    END IF;
    IF jsonb_array_length(v_ev_input) > 5 THEN
      RAISE EXCEPTION 'Maksimal 5 bukti foto/file untuk Postpone.';
    END IF;
  END IF;

  -- Validasi akses terlebih dahulu sebelum mengonsumsi bukti Drive staging
  IF v_entity = 'project' THEN
    v_entity_label := 'Proyek';
    SELECT * INTO v_proj FROM projectflow_import."Projects" WHERE "id" = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
    v_title := coalesce(nullif(v_proj."name", ''), 'Proyek');
    v_project_id := v_proj."id";
    v_creator := coalesce(nullif(trim(v_proj."createdBy"), ''), nullif(trim(v_proj."manager"), ''), nullif(trim(v_proj."sponsor"), ''), '');

    IF v_act = 'postpone' THEN
      IF lower(coalesce(v_proj."status", '')) IN ('postponed', 'completed', 'closed', 'archived', 'technical-complete') THEN
        RAISE EXCEPTION 'Proyek dengan status saat ini tidak dapat ditunda (Postpone).';
      END IF;
      v_allowed := (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator'])
        OR lower(v_user.username) = ANY(public.projectflow_project_member_list(v_proj."members"))
        OR lower(v_user.username) IN (lower(coalesce(v_proj."manager", '')), lower(coalesce(v_proj."supervisor", '')), lower(v_creator))
        OR EXISTS (
          SELECT 1 FROM projectflow_import."Tasks" t
          WHERE t."projectId" = v_proj."id"
            AND (public.projectflow_user_is_assignee(v_user.username, t."assignedUsernames", t."assignedTo")
              OR EXISTS (
                SELECT 1 FROM projectflow_import."Subtasks" s
                WHERE s."taskId" = t."id"
                  AND public.projectflow_user_is_assignee(v_user.username, s."assignedUsernames", s."assignedTo")
              ))
        );
      IF NOT v_allowed THEN
        RAISE EXCEPTION 'Anda tidak memiliki akses untuk menunda proyek ini.' USING ERRCODE = '42501';
      END IF;
    END IF;

  ELSIF v_entity = 'task' THEN
    v_entity_label := 'Task';
    SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id" = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
    SELECT * INTO v_proj FROM projectflow_import."Projects" WHERE "id" = v_task."projectId";
    v_title := coalesce(nullif(v_task."title", ''), 'Task');
    v_project_id := coalesce(v_task."projectId", '');
    v_task_id := v_task."id";
    v_creator := coalesce(nullif(trim(v_task."createdBy"), ''), nullif(trim(v_task."coordinator"), ''), nullif(trim(v_proj."manager"), ''), '');

    IF v_act = 'postpone' THEN
      IF lower(coalesce(v_task."status", '')) IN ('done', 'postponed') THEN
        RAISE EXCEPTION 'Task yang sudah selesai atau sedang ditunda tidak dapat di-Postpone.';
      END IF;
      v_allowed := (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator'])
        OR public.projectflow_user_is_assignee(v_user.username, v_task."assignedUsernames", v_task."assignedTo")
        OR lower(coalesce(v_task."coordinator", '')) = lower(v_user.username)
        OR lower(v_creator) = lower(v_user.username)
        OR EXISTS (
          SELECT 1 FROM projectflow_import."Subtasks" s
          WHERE s."taskId" = v_task."id"
            AND public.projectflow_user_is_assignee(v_user.username, s."assignedUsernames", s."assignedTo")
        );
      IF NOT v_allowed THEN
        RAISE EXCEPTION 'Anda tidak memiliki akses untuk menunda task ini.' USING ERRCODE = '42501';
      END IF;
    END IF;

  ELSIF v_entity = 'subtask' THEN
    v_entity_label := 'Subtask';
    SELECT * INTO v_sub FROM projectflow_import."Subtasks" WHERE "id" = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
    SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id" = v_sub."taskId";
    SELECT * INTO v_proj FROM projectflow_import."Projects" WHERE "id" = v_task."projectId";
    v_title := coalesce(nullif(v_sub."text", ''), 'Subtask');
    v_project_id := coalesce(v_task."projectId", '');
    v_task_id := coalesce(v_sub."taskId", '');
    v_creator := coalesce(nullif(trim(v_sub."createdBy"), ''), nullif(trim(v_task."createdBy"), ''), nullif(trim(v_task."coordinator"), ''), nullif(trim(v_proj."manager"), ''), '');

    IF v_act = 'postpone' THEN
      IF lower(coalesce(v_sub."isCompleted", 'false')) = 'true' THEN
        RAISE EXCEPTION 'Subtask yang sudah selesai tidak dapat di-Postpone.';
      END IF;
      IF lower(coalesce(v_sub."postponed", 'false')) = 'true' THEN
        RAISE EXCEPTION 'Subtask ini sudah dalam status ditunda (Postpone).';
      END IF;
      v_allowed := (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator'])
        OR public.projectflow_user_is_assignee(v_user.username, v_sub."assignedUsernames", v_sub."assignedTo")
        OR public.projectflow_user_is_assignee(v_user.username, v_task."assignedUsernames", v_task."assignedTo")
        OR lower(coalesce(v_task."coordinator", '')) = lower(v_user.username)
        OR lower(v_creator) = lower(v_user.username);
      IF NOT v_allowed THEN
        RAISE EXCEPTION 'Anda tidak memiliki akses untuk menunda subtask ini.' USING ERRCODE = '42501';
      END IF;
    END IF;

  ELSIF v_entity = 'job_order' THEN
    v_entity_label := 'Job Order';
    SELECT * INTO v_job FROM projectflow_import."JobOrders" WHERE "id" = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Job Order tidak ditemukan.'; END IF;
    v_title := coalesce(nullif(v_job."jobOrderNo", '') || ' · ', '') || coalesce(nullif(v_job."title", ''), 'Job Order');
    v_creator := coalesce(nullif(trim(v_job."issuedBy"), ''), '');

    IF v_act = 'postpone' THEN
      IF lower(coalesce(v_job."status", '')) IN ('done', 'postponed') THEN
        RAISE EXCEPTION 'Job Order yang sudah selesai atau sedang ditunda tidak dapat di-Postpone.';
      END IF;
      v_allowed := (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator'])
        OR public.projectflow_user_is_assignee(v_user.username, v_job."assignedUsernames", v_job."assignedTo")
        OR lower(coalesce(v_job."issuedBy", '')) = lower(v_user.username)
        OR public.projectflow_job_order_approver_is(v_job."approverUsername", v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name);
      IF NOT v_allowed THEN
        RAISE EXCEPTION 'Anda tidak memiliki akses untuk menunda Job Order ini.' USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;

  -- Konsumsi bukti Drive staging jika ada (saat postpone)
  IF v_act = 'postpone' AND jsonb_array_length(v_ev_input) > 0 THEN
    FOR v_ev_item IN SELECT value FROM jsonb_array_elements(v_ev_input) LOOP
      v_file_id := trim(coalesce(v_ev_item->>'fileId', ''));
      v_file_name := left(trim(coalesce(v_ev_item->>'fileName', v_ev_item->>'name', '')), 200);
      v_file_mime := lower(trim(coalesce(v_ev_item->>'mimeType', '')));
      IF v_file_id NOT LIKE 'drive:%' OR length(v_file_name) NOT BETWEEN 1 AND 200 OR v_file_mime = '' THEN
        RAISE EXCEPTION 'Metadata bukti penundaan tidak valid.';
      END IF;
      v_stage_size := public.projectflow_consume_drive_evidence(
        v_file_id,
        'postpone-evidence',
        v_entity || ':' || p_id,
        v_file_name,
        v_file_mime
      );
      IF v_stage_size IS NULL THEN
        RAISE EXCEPTION 'Bukti foto/file tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE = '42501';
      END IF;
      v_total_bytes := v_total_bytes + v_stage_size;
      IF v_total_bytes > 25 * 1024 * 1024 THEN
        RAISE EXCEPTION 'Total ukuran bukti penundaan maksimal 25 MB.';
      END IF;
      v_ev_clean := v_ev_clean || jsonb_build_array(jsonb_build_object(
        'fileId', v_file_id,
        'fileName', v_file_name,
        'mimeType', v_file_mime
      ));
    END LOOP;
    v_ev_json := v_ev_clean::text;
  END IF;

  -- Terapkan perubahan status
  IF v_entity = 'project' THEN
    IF v_act = 'postpone' THEN
      v_prev_status := coalesce(nullif(trim(v_proj."status"), ''), 'in-progress');
      v_new_status := 'postponed';
      UPDATE projectflow_import."Projects"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
          "postponeEvidenceJson" = v_ev_json
      WHERE "id" = v_proj."id";
    ELSE
      IF lower(coalesce(v_proj."status", '')) <> 'postponed' THEN
        RAISE EXCEPTION 'Proyek ini tidak sedang dalam status ditunda (Postpone).';
      END IF;
      SELECT EXISTS (
        SELECT 1 FROM public.projectflow_app_users u
        WHERE lower(u.username) = lower(v_creator) AND u.status = 'active'
      ), coalesce(
        (SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(v_creator) LIMIT 1),
        nullif(v_creator, ''),
        'Pembuat'
      ) INTO v_creator_active, v_creator_label;
      IF NOT (lower(v_creator) = lower(v_user.username) OR ('admin' = ANY(v_roles) AND NOT v_creator_active)) THEN
        RAISE EXCEPTION 'Hanya pembuat proyek (%) yang dapat melanjutkan (Resume) proyek yang ditunda.', v_creator_label USING ERRCODE = '42501';
      END IF;
      v_new_status := coalesce(nullif(trim(v_proj."prePostponeStatus"), ''), 'in-progress');
      UPDATE projectflow_import."Projects"
      SET "status" = v_new_status,
          "prePostponeStatus" = '',
          "postponeReason" = '',
          "postponedAt" = '',
          "postponedBy" = '',
          "postponeResumeDate" = '',
          "postponeEvidenceJson" = ''
      WHERE "id" = v_proj."id";
    END IF;

  ELSIF v_entity = 'task' THEN
    IF v_act = 'postpone' THEN
      v_prev_status := coalesce(nullif(trim(v_task."status"), ''), 'in-progress');
      v_new_status := 'postponed';
      UPDATE projectflow_import."Tasks"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
          "postponeEvidenceJson" = v_ev_json,
          "updatedAt" = v_now
      WHERE "id" = v_task."id";
    ELSE
      IF lower(coalesce(v_task."status", '')) <> 'postponed' THEN
        RAISE EXCEPTION 'Task ini tidak sedang dalam status ditunda (Postpone).';
      END IF;
      SELECT EXISTS (
        SELECT 1 FROM public.projectflow_app_users u
        WHERE lower(u.username) = lower(v_creator) AND u.status = 'active'
      ), coalesce(
        (SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(v_creator) LIMIT 1),
        nullif(v_creator, ''),
        'Pembuat'
      ) INTO v_creator_active, v_creator_label;
      IF NOT (lower(v_creator) = lower(v_user.username) OR ('admin' = ANY(v_roles) AND NOT v_creator_active)) THEN
        RAISE EXCEPTION 'Hanya pembuat task (%) yang dapat melanjutkan (Resume) task yang ditunda.', v_creator_label USING ERRCODE = '42501';
      END IF;
      v_new_status := coalesce(nullif(trim(v_task."prePostponeStatus"), ''), 'in-progress');
      UPDATE projectflow_import."Tasks"
      SET "status" = v_new_status,
          "prePostponeStatus" = '',
          "postponeReason" = '',
          "postponedAt" = '',
          "postponedBy" = '',
          "postponeResumeDate" = '',
          "postponeEvidenceJson" = '',
          "updatedAt" = v_now
      WHERE "id" = v_task."id";
    END IF;

  ELSIF v_entity = 'subtask' THEN
    IF v_act = 'postpone' THEN
      v_new_status := 'postponed';
      UPDATE projectflow_import."Subtasks"
      SET "postponed" = 'true',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
          "postponeEvidenceJson" = v_ev_json,
          "updatedAt" = v_now
      WHERE "id" = v_sub."id";
    ELSE
      IF lower(coalesce(v_sub."postponed", 'false')) <> 'true' THEN
        RAISE EXCEPTION 'Subtask ini tidak sedang dalam status ditunda (Postpone).';
      END IF;
      SELECT EXISTS (
        SELECT 1 FROM public.projectflow_app_users u
        WHERE lower(u.username) = lower(v_creator) AND u.status = 'active'
      ), coalesce(
        (SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(v_creator) LIMIT 1),
        nullif(v_creator, ''),
        'Pembuat'
      ) INTO v_creator_active, v_creator_label;
      IF NOT (lower(v_creator) = lower(v_user.username) OR ('admin' = ANY(v_roles) AND NOT v_creator_active)) THEN
        RAISE EXCEPTION 'Hanya pembuat subtask (%) yang dapat melanjutkan (Resume) subtask yang ditunda.', v_creator_label USING ERRCODE = '42501';
      END IF;
      v_new_status := CASE WHEN coalesce(nullif(v_sub."progress", '')::numeric, 0) > 0 THEN 'in-progress' ELSE 'todo' END;
      UPDATE projectflow_import."Subtasks"
      SET "postponed" = 'false',
          "postponeReason" = '',
          "postponedAt" = '',
          "postponedBy" = '',
          "postponeResumeDate" = '',
          "postponeEvidenceJson" = '',
          "updatedAt" = v_now
      WHERE "id" = v_sub."id";
    END IF;

  ELSIF v_entity = 'job_order' THEN
    IF v_act = 'postpone' THEN
      v_prev_status := coalesce(nullif(trim(v_job."status"), ''), 'assigned');
      v_new_status := 'postponed';
      UPDATE projectflow_import."JobOrders"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
          "postponeEvidenceJson" = v_ev_json,
          "updatedAt" = v_now
      WHERE "id" = v_job."id";
      INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
      VALUES (gen_random_uuid()::text, v_job."id", 'postponed', coalesce(v_job."progress", '0'),
        'Postpone: ' || v_reason ||
        CASE WHEN v_resume_date <> '' THEN ' (Estimasi lanjut: ' || v_resume_date || ')' ELSE '' END ||
        CASE WHEN jsonb_array_length(v_ev_clean) > 0 THEN ' · ' || jsonb_array_length(v_ev_clean) || ' bukti lampiran' ELSE '' END,
        v_user.username, v_user.full_name, v_now);
    ELSE
      IF lower(coalesce(v_job."status", '')) <> 'postponed' THEN
        RAISE EXCEPTION 'Job Order ini tidak sedang dalam status ditunda (Postpone).';
      END IF;
      SELECT EXISTS (
        SELECT 1 FROM public.projectflow_app_users u
        WHERE lower(u.username) = lower(v_creator) AND u.status = 'active'
      ), coalesce(
        (SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(v_creator) LIMIT 1),
        nullif(v_creator, ''),
        'Pembuat'
      ) INTO v_creator_active, v_creator_label;
      IF NOT (lower(v_creator) = lower(v_user.username) OR ('admin' = ANY(v_roles) AND NOT v_creator_active)) THEN
        RAISE EXCEPTION 'Hanya pembuat Job Order (%) yang dapat melanjutkan (Resume) Job Order yang ditunda.', v_creator_label USING ERRCODE = '42501';
      END IF;
      v_new_status := coalesce(nullif(trim(v_job."prePostponeStatus"), ''), 'assigned');
      UPDATE projectflow_import."JobOrders"
      SET "status" = v_new_status,
          "prePostponeStatus" = '',
          "postponeReason" = '',
          "postponedAt" = '',
          "postponedBy" = '',
          "postponeResumeDate" = '',
          "postponeEvidenceJson" = '',
          "updatedAt" = v_now
      WHERE "id" = v_job."id";
      INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
      VALUES (gen_random_uuid()::text, v_job."id", 'resumed', coalesce(v_job."progress", '0'),
        'Dilanjutkan kembali ke status ' || v_new_status || '.',
        v_user.username, v_user.full_name, v_now);
    END IF;
  END IF;

  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (
    gen_random_uuid()::text,
    v_user.legacy_user_id,
    v_act,
    v_entity,
    p_id,
    CASE WHEN v_act = 'postpone'
      THEN 'Menunda (Postpone) ' || v_entity_label || ' "' || v_title || '": ' || v_reason ||
           CASE WHEN v_resume_date <> '' THEN ' (Estimasi lanjut: ' || v_resume_date || ')' ELSE '' END ||
           CASE WHEN jsonb_array_length(v_ev_clean) > 0 THEN ' · ' || jsonb_array_length(v_ev_clean) || ' lampiran bukti' ELSE '' END
      ELSE 'Melanjutkan (Resume) ' || v_entity_label || ' "' || v_title || '" ke status ' || v_new_status || '.'
    END,
    v_now
  );

  RETURN jsonb_build_object(
    'success', true,
    'entityType', v_entity,
    'id', p_id,
    'projectId', v_project_id,
    'taskId', v_task_id,
    'action', v_act,
    'status', v_new_status,
    'postponed', v_act = 'postpone',
    'postponeReason', CASE WHEN v_act = 'postpone' THEN v_reason ELSE '' END,
    'postponedAt', CASE WHEN v_act = 'postpone' THEN v_now ELSE '' END,
    'postponedBy', CASE WHEN v_act = 'postpone' THEN v_user.username ELSE '' END,
    'postponeResumeDate', CASE WHEN v_act = 'postpone' THEN v_resume_date ELSE '' END,
    'postponeEvidence', CASE WHEN v_act = 'postpone' THEN v_ev_clean ELSE '[]'::jsonb END,
    'postponeEvidenceJson', CASE WHEN v_act = 'postpone' THEN v_ev_json ELSE '' END,
    'title', v_title,
    'message', CASE WHEN v_act = 'postpone'
      THEN v_entity_label || ' berhasil ditunda (Postpone). Notifikasi dikirim ke Koordinator, Supervisor, dan Manager.'
      ELSE v_entity_label || ' berhasil dilanjutkan kembali.'
    END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_set_postpone_state(text, text, text, text, text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_set_postpone_state(text, text, text, text, text, jsonb) TO authenticated;

-- 3. RPC aman untuk membaca metadata bukti lampiran Postpone sesuai hak akses
CREATE OR REPLACE FUNCTION public.projectflow_get_postpone_evidence(
  p_entity_type text,
  p_id text,
  p_file_id text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_entity text := lower(trim(coalesce(p_entity_type, '')));
  v_raw text := '';
  v_arr jsonb;
  v_found jsonb;
BEGIN
  SELECT * INTO v_user
  FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
  END IF;
  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF v_entity IN ('job-order', 'joborder', 'job_order') THEN
    v_entity := 'job_order';
  END IF;

  IF v_entity = 'project' THEN
    SELECT coalesce(p."postponeEvidenceJson", '') INTO v_raw
    FROM projectflow_import."Projects" p
    WHERE p."id" = p_id
      AND (v_roles && ARRAY['admin', 'director', 'project_manager', 'supervisor', 'coordinator']
           OR lower(v_user.username) = ANY(public.projectflow_project_member_list(p."members"))
           OR lower(coalesce(p."manager", '')) = lower(v_user.username)
           OR lower(coalesce(p."supervisor", '')) = lower(v_user.username)
           OR lower(coalesce(p."createdBy", '')) = lower(v_user.username));
    IF NOT FOUND THEN RAISE EXCEPTION 'Akses bukti penundaan proyek tidak diizinkan.' USING ERRCODE = '42501'; END IF;
  ELSIF v_entity = 'task' THEN
    IF NOT public.projectflow_task_visible_to_user(v_user, p_id) THEN
      RAISE EXCEPTION 'Akses bukti penundaan task tidak diizinkan.' USING ERRCODE = '42501';
    END IF;
    SELECT coalesce(t."postponeEvidenceJson", '') INTO v_raw
    FROM projectflow_import."Tasks" t WHERE t."id" = p_id;
  ELSIF v_entity = 'subtask' THEN
    IF NOT public.projectflow_subtask_visible_to_user(v_user, p_id) THEN
      RAISE EXCEPTION 'Akses bukti penundaan subtask tidak diizinkan.' USING ERRCODE = '42501';
    END IF;
    SELECT coalesce(s."postponeEvidenceJson", '') INTO v_raw
    FROM projectflow_import."Subtasks" s WHERE s."id" = p_id;
  ELSIF v_entity = 'job_order' THEN
    SELECT coalesce(j."postponeEvidenceJson", '') INTO v_raw
    FROM projectflow_import."JobOrders" j
    WHERE j."id" = p_id
      AND public.projectflow_can_view_job_order(v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name, v_roles, j."issuedBy", coalesce(j."assignedUsernames", j."assignedTo"), j."approverUsername");
    IF NOT FOUND THEN RAISE EXCEPTION 'Akses bukti penundaan Job Order tidak diizinkan.' USING ERRCODE = '42501'; END IF;
  ELSE
    RAISE EXCEPTION 'Jenis pekerjaan tidak valid.';
  END IF;

  IF trim(coalesce(v_raw, '')) = '' THEN
    RAISE EXCEPTION 'Bukti penundaan tidak ditemukan.';
  END IF;
  BEGIN
    v_arr := v_raw::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Metadata bukti penundaan tidak valid.';
  END;
  IF jsonb_typeof(v_arr) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Metadata bukti penundaan tidak valid.';
  END IF;
  SELECT elem INTO v_found
  FROM jsonb_array_elements(v_arr) AS elem
  WHERE elem->>'fileId' = p_file_id
  LIMIT 1;
  IF v_found IS NULL THEN
    RAISE EXCEPTION 'Bukti penundaan tidak ditemukan.';
  END IF;
  RETURN v_found;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_postpone_evidence(text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_postpone_evidence(text, text, text) TO authenticated;

-- 4. Ekspos postponeEvidenceJson di read RPCs
DO $$
DECLARE
  v_def text;
  v_sig text;
BEGIN
  v_def := pg_get_functiondef('public.projectflow_get_workflow_data(jsonb)'::regprocedure);
  IF position('postponeEvidenceJson' IN v_def) = 0 THEN
    v_def := regexp_replace(
      v_def,
      '''postponeResumeDate'',\s*coalesce\(p\."postponeResumeDate",\s*''''\)',
      '''postponeResumeDate'', coalesce(p."postponeResumeDate", ''''), ''postponeEvidenceJson'', coalesce(p."postponeEvidenceJson", '''')',
      'g'
    );
    v_def := regexp_replace(
      v_def,
      '''postponeResumeDate'',\s*coalesce\(t\."postponeResumeDate",\s*''''\)',
      '''postponeResumeDate'', coalesce(t."postponeResumeDate", ''''), ''postponeEvidenceJson'', coalesce(t."postponeEvidenceJson", '''')',
      'g'
    );
    v_def := regexp_replace(
      v_def,
      '''postponeResumeDate'',\s*coalesce\(s\."postponeResumeDate",\s*''''\)',
      '''postponeResumeDate'', coalesce(s."postponeResumeDate", ''''), ''postponeEvidenceJson'', coalesce(s."postponeEvidenceJson", '''')',
      'g'
    );
    IF position('p."postponeEvidenceJson"' IN v_def) = 0
       OR position('t."postponeEvidenceJson"' IN v_def) = 0
       OR position('s."postponeEvidenceJson"' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Assertion gagal pada projectflow_get_workflow_data.';
    END IF;
    EXECUTE v_def;
  END IF;

  FOREACH v_sig IN ARRAY ARRAY[
    'public.projectflow_get_subtasks(text)',
    'public.projectflow_get_subtasks_batch(text[])'
  ] LOOP
    v_def := pg_get_functiondef(v_sig::regprocedure);
    IF position('postponeEvidenceJson' IN v_def) = 0 THEN
      v_def := regexp_replace(
        v_def,
        '''postponeResumeDate'',\s*coalesce\(s\."postponeResumeDate",\s*''''\)',
        '''postponeResumeDate'', coalesce(s."postponeResumeDate", ''''), ''postponeEvidenceJson'', coalesce(s."postponeEvidenceJson", '''')',
        'g'
      );
      IF position('s."postponeEvidenceJson"' IN v_def) = 0 THEN
        RAISE EXCEPTION 'Assertion gagal pada %.', v_sig;
      END IF;
      EXECUTE v_def;
    END IF;
  END LOOP;
END;
$$;

NOTIFY pgrst, 'reload schema';
