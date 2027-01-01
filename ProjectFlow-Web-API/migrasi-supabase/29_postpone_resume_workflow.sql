-- 29_postpone_resume_workflow.sql
-- Fitur Postpone (Ditunda) & Resume (Lanjutkan) untuk Project, Task, Subtask, dan Job Order:
--   - Siapa yang bisa Postpone: Teknisi/PIC yang ditugaskan, anggota proyek, Koordinator, Supervisor, Manager, Admin, pembuat (wajib isi alasan).
--   - Notifikasi saat Postpone: Koordinator, Supervisor, dan Manager (bell notification + push FCM Android).
--   - Siapa yang bisa Resume: HANYA pembuat Project/Task/Subtask/Job Order (fallback admin hanya jika pembuat kosong/nonaktif).
--   - Item yang di-Postpone (dan task/subtask di dalam proyek yang di-Postpone) tidak dianggap terlambat dan tidak memicu alarm Monitor TV.

-- 1. Tambah kolom pendukung Postpone & createdBy (idempoten)
ALTER TABLE projectflow_import."Projects"
  ADD COLUMN IF NOT EXISTS "createdBy" text,
  ADD COLUMN IF NOT EXISTS "postponeReason" text,
  ADD COLUMN IF NOT EXISTS "postponedAt" text,
  ADD COLUMN IF NOT EXISTS "postponedBy" text,
  ADD COLUMN IF NOT EXISTS "postponeResumeDate" text,
  ADD COLUMN IF NOT EXISTS "prePostponeStatus" text;

ALTER TABLE projectflow_import."Tasks"
  ADD COLUMN IF NOT EXISTS "createdBy" text,
  ADD COLUMN IF NOT EXISTS "postponeReason" text,
  ADD COLUMN IF NOT EXISTS "postponedAt" text,
  ADD COLUMN IF NOT EXISTS "postponedBy" text,
  ADD COLUMN IF NOT EXISTS "postponeResumeDate" text,
  ADD COLUMN IF NOT EXISTS "prePostponeStatus" text;

ALTER TABLE projectflow_import."Subtasks"
  ADD COLUMN IF NOT EXISTS "createdBy" text,
  ADD COLUMN IF NOT EXISTS "postponed" text,
  ADD COLUMN IF NOT EXISTS "postponeReason" text,
  ADD COLUMN IF NOT EXISTS "postponedAt" text,
  ADD COLUMN IF NOT EXISTS "postponedBy" text,
  ADD COLUMN IF NOT EXISTS "postponeResumeDate" text;

ALTER TABLE projectflow_import."JobOrders"
  ADD COLUMN IF NOT EXISTS "postponeReason" text,
  ADD COLUMN IF NOT EXISTS "postponedAt" text,
  ADD COLUMN IF NOT EXISTS "postponedBy" text,
  ADD COLUMN IF NOT EXISTS "postponeResumeDate" text,
  ADD COLUMN IF NOT EXISTS "prePostponeStatus" text;

-- 2. Backfill createdBy dari Activity Log (action='create'), lalu fallback ke penanggung jawab/manajer
WITH creators AS (
  SELECT DISTINCT ON (a."entity", a."entityId")
    lower(a."entity") AS entity,
    a."entityId" AS entity_id,
    u.username
  FROM projectflow_import."Activity" a
  JOIN public.projectflow_app_users u ON u.legacy_user_id = a."userId"
  WHERE lower(a."action") = 'create'
    AND coalesce(a."entityId", '') <> ''
    AND coalesce(u.username, '') <> ''
  ORDER BY a."entity", a."entityId", a."createdAt" ASC
)
UPDATE projectflow_import."Projects" p
SET "createdBy" = c.username
FROM creators c
WHERE c.entity = 'project' AND c.entity_id = p."id"
  AND coalesce(trim(p."createdBy"), '') = '';

UPDATE projectflow_import."Projects" p
SET "createdBy" = coalesce(nullif(trim(p."manager"), ''), nullif(trim(p."sponsor"), ''), '')
WHERE coalesce(trim(p."createdBy"), '') = '';

WITH creators AS (
  SELECT DISTINCT ON (a."entity", a."entityId")
    lower(a."entity") AS entity,
    a."entityId" AS entity_id,
    u.username
  FROM projectflow_import."Activity" a
  JOIN public.projectflow_app_users u ON u.legacy_user_id = a."userId"
  WHERE lower(a."action") = 'create'
    AND coalesce(a."entityId", '') <> ''
    AND coalesce(u.username, '') <> ''
  ORDER BY a."entity", a."entityId", a."createdAt" ASC
)
UPDATE projectflow_import."Tasks" t
SET "createdBy" = c.username
FROM creators c
WHERE c.entity = 'task' AND c.entity_id = t."id"
  AND coalesce(trim(t."createdBy"), '') = '';

UPDATE projectflow_import."Tasks" t
SET "createdBy" = coalesce(nullif(trim(t."coordinator"), ''), p."manager", '')
FROM projectflow_import."Projects" p
WHERE p."id" = t."projectId"
  AND coalesce(trim(t."createdBy"), '') = '';

UPDATE projectflow_import."Tasks" t
SET "createdBy" = coalesce(nullif(trim(t."coordinator"), ''), '')
WHERE coalesce(trim(t."createdBy"), '') = '';

WITH creators AS (
  SELECT DISTINCT ON (a."entity", a."entityId")
    lower(a."entity") AS entity,
    a."entityId" AS entity_id,
    u.username
  FROM projectflow_import."Activity" a
  JOIN public.projectflow_app_users u ON u.legacy_user_id = a."userId"
  WHERE lower(a."action") = 'create'
    AND coalesce(a."entityId", '') <> ''
    AND coalesce(u.username, '') <> ''
  ORDER BY a."entity", a."entityId", a."createdAt" ASC
)
UPDATE projectflow_import."Subtasks" s
SET "createdBy" = c.username
FROM creators c
WHERE c.entity = 'subtask' AND c.entity_id = s."id"
  AND coalesce(trim(s."createdBy"), '') = '';

UPDATE projectflow_import."Subtasks" s
SET "createdBy" = coalesce(nullif(trim(t."createdBy"), ''), nullif(trim(t."coordinator"), ''), p."manager", '')
FROM projectflow_import."Tasks" t
LEFT JOIN projectflow_import."Projects" p ON p."id" = t."projectId"
WHERE t."id" = s."taskId"
  AND coalesce(trim(s."createdBy"), '') = '';

-- 3. Catat createdBy secara otomatis pada pembuatan Project / Task / Subtask baru
DO $$
DECLARE
  v_def text;
BEGIN
  -- 3a. projectflow_create_project
  v_def := pg_get_functiondef('public.projectflow_create_project(jsonb)'::regprocedure);
  IF position('SET "createdBy"=v_user.username' IN v_def) = 0 THEN
    IF position('SELECT to_jsonb(p) INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_id;' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Anchor INSERT tidak ditemukan pada projectflow_create_project.';
    END IF;
    v_def := replace(
      v_def,
      'SELECT to_jsonb(p) INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_id;',
      'UPDATE projectflow_import."Projects" SET "createdBy"=v_user.username WHERE "id"=v_id; SELECT to_jsonb(p) INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_id;'
    );
    EXECUTE v_def;
  END IF;

  -- 3b. projectflow_create_task_v2
  v_def := pg_get_functiondef('public.projectflow_create_task_v2(jsonb)'::regprocedure);
  IF position('"createdBy"=' IN v_def) = 0 THEN
    IF position('UPDATE projectflow_import."Tasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Anchor UPDATE tidak ditemukan pada projectflow_create_task_v2.';
    END IF;
    v_def := replace(
      v_def,
      'UPDATE projectflow_import."Tasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;',
      'UPDATE projectflow_import."Tasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text,"createdBy"=coalesce((SELECT u.username FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status=''active'' LIMIT 1),"createdBy") WHERE "id"=v_id;'
    );
    EXECUTE v_def;
  END IF;

  -- 3c. projectflow_add_subtask_v2
  v_def := pg_get_functiondef('public.projectflow_add_subtask_v2(jsonb)'::regprocedure);
  IF position('"createdBy"=' IN v_def) = 0 THEN
    IF position('UPDATE projectflow_import."Subtasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Anchor UPDATE tidak ditemukan pada projectflow_add_subtask_v2.';
    END IF;
    v_def := replace(
      v_def,
      'UPDATE projectflow_import."Subtasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;',
      'UPDATE projectflow_import."Subtasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text,"createdBy"=coalesce((SELECT u.username FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status=''active'' LIMIT 1),"createdBy") WHERE "id"=v_id;'
    );
    EXECUTE v_def;
  END IF;
END;
$$;

-- 4. RPC tunggal Postpone / Resume untuk Project, Task, Subtask, dan Job Order
CREATE OR REPLACE FUNCTION public.projectflow_set_postpone_state(
  p_entity_type text,
  p_id text,
  p_action text,
  p_reason text DEFAULT '',
  p_resume_date text DEFAULT ''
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
  END IF;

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
      v_prev_status := coalesce(nullif(trim(v_proj."status"), ''), 'in-progress');
      v_new_status := 'postponed';
      UPDATE projectflow_import."Projects"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date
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
          "postponeResumeDate" = ''
      WHERE "id" = v_proj."id";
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
      v_prev_status := coalesce(nullif(trim(v_task."status"), ''), 'in-progress');
      v_new_status := 'postponed';
      UPDATE projectflow_import."Tasks"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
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
          "updatedAt" = v_now
      WHERE "id" = v_task."id";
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
      v_new_status := 'postponed';
      UPDATE projectflow_import."Subtasks"
      SET "postponed" = 'true',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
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
          "updatedAt" = v_now
      WHERE "id" = v_sub."id";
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
      v_prev_status := coalesce(nullif(trim(v_job."status"), ''), 'assigned');
      v_new_status := 'postponed';
      UPDATE projectflow_import."JobOrders"
      SET "prePostponeStatus" = v_prev_status,
          "status" = 'postponed',
          "postponeReason" = v_reason,
          "postponedAt" = v_now,
          "postponedBy" = v_user.username,
          "postponeResumeDate" = v_resume_date,
          "updatedAt" = v_now
      WHERE "id" = v_job."id";
      INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
      VALUES (gen_random_uuid()::text, v_job."id", 'postponed', coalesce(v_job."progress", '0'),
        'Postpone: ' || v_reason || CASE WHEN v_resume_date <> '' THEN ' (Estimasi lanjut: ' || v_resume_date || ')' ELSE '' END,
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
           CASE WHEN v_resume_date <> '' THEN ' (Estimasi lanjut: ' || v_resume_date || ')' ELSE '' END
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
    'title', v_title,
    'message', CASE WHEN v_act = 'postpone'
      THEN v_entity_label || ' berhasil ditunda (Postpone). Notifikasi dikirim ke Koordinator, Supervisor, dan Manager.'
      ELSE v_entity_label || ' berhasil dilanjutkan kembali.'
    END
  );
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_set_postpone_state(text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_set_postpone_state(text, text, text, text, text) TO authenticated;

-- 5. Ekspos field Postpone & createdBy pada read RPCs
DO $$
DECLARE
  v_def text;
  v_sig text;
BEGIN
  -- 5a. projectflow_get_workflow_data
  v_def := pg_get_functiondef('public.projectflow_get_workflow_data(jsonb)'::regprocedure);
  IF position('''postponeReason''' IN v_def) = 0 THEN
    v_def := replace(
      v_def,
      '''closedAt'', p."closedAt", ''preArchiveStatus'', p."preArchiveStatus"',
      '''closedAt'', p."closedAt", ''preArchiveStatus'', p."preArchiveStatus", ''createdBy'', coalesce(p."createdBy",''''), ''postponeReason'', coalesce(p."postponeReason",''''), ''postponedAt'', coalesce(p."postponedAt",''''), ''postponedBy'', coalesce(p."postponedBy",''''), ''postponeResumeDate'', coalesce(p."postponeResumeDate",''''), ''prePostponeStatus'', coalesce(p."prePostponeStatus",'''')'
    );
    v_def := replace(
      v_def,
      '''approvalNote'', t."approvalNote", ''updatedAt'', t."updatedAt", ''completionNote'', t."completionNote"',
      '''approvalNote'', t."approvalNote", ''updatedAt'', t."updatedAt", ''completionNote'', t."completionNote", ''createdBy'', coalesce(t."createdBy",''''), ''postponeReason'', coalesce(t."postponeReason",''''), ''postponedAt'', coalesce(t."postponedAt",''''), ''postponedBy'', coalesce(t."postponedBy",''''), ''postponeResumeDate'', coalesce(t."postponeResumeDate",''''), ''prePostponeStatus'', coalesce(t."prePostponeStatus",'''')'
    );
    v_def := replace(
      v_def,
      '''coordinator'', t."coordinator", ''updatedAt'', t."updatedAt"',
      '''coordinator'', t."coordinator", ''updatedAt'', t."updatedAt", ''createdBy'', coalesce(t."createdBy",''''), ''postponeReason'', coalesce(t."postponeReason",''''), ''postponedAt'', coalesce(t."postponedAt",''''), ''postponedBy'', coalesce(t."postponedBy",''''), ''postponeResumeDate'', coalesce(t."postponeResumeDate",''''), ''prePostponeStatus'', coalesce(t."prePostponeStatus",'''')'
    );
    v_def := replace(
      v_def,
      '''updatedAt'', s."updatedAt", ''parentTaskTitle'', t."title", ''projectId'', t."projectId"',
      '''updatedAt'', s."updatedAt", ''parentTaskTitle'', t."title", ''projectId'', t."projectId", ''createdBy'', coalesce(s."createdBy",''''), ''postponed'', lower(coalesce(s."postponed",''false'')) = ''true'', ''postponeReason'', coalesce(s."postponeReason",''''), ''postponedAt'', coalesce(s."postponedAt",''''), ''postponedBy'', coalesce(s."postponedBy",''''), ''postponeResumeDate'', coalesce(s."postponeResumeDate",'''')'
    );
    IF position('p."postponeReason"' IN v_def) = 0
       OR position('t."postponeReason"' IN v_def) = 0
       OR position('s."postponeReason"' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Assertion gagal pada projectflow_get_workflow_data.';
    END IF;
    EXECUTE v_def;
  END IF;

  -- 5b. projectflow_get_subtasks & projectflow_get_subtasks_batch
  FOREACH v_sig IN ARRAY ARRAY[
    'public.projectflow_get_subtasks(text)',
    'public.projectflow_get_subtasks_batch(text[])'
  ] LOOP
    v_def := pg_get_functiondef(v_sig::regprocedure);
    IF position('''postponeReason''' IN v_def) = 0 THEN
      v_def := replace(
        v_def,
        '''startDate'', s."startDate", ''dueDate'', s."dueDate", ''createdAt'', s."createdAt", ''updatedAt'', s."updatedAt"',
        '''startDate'', s."startDate", ''dueDate'', s."dueDate", ''createdAt'', s."createdAt", ''updatedAt'', s."updatedAt", ''createdBy'', coalesce(s."createdBy",''''), ''postponed'', lower(coalesce(s."postponed",''false'')) = ''true'', ''postponeReason'', coalesce(s."postponeReason",''''), ''postponedAt'', coalesce(s."postponedAt",''''), ''postponedBy'', coalesce(s."postponedBy",''''), ''postponeResumeDate'', coalesce(s."postponeResumeDate",'''')'
      );
      IF position('s."postponeReason"' IN v_def) = 0 THEN
        RAISE EXCEPTION 'Assertion gagal pada %.', v_sig;
      END IF;
      EXECUTE v_def;
    END IF;
  END LOOP;

  -- 5c. projectflow_get_job_orders: tambah tab 'postponed' dan count
  v_def := pg_get_functiondef('public.projectflow_get_job_orders(jsonb)'::regprocedure);
  IF position('''postponed'',coalesce(v_postponed,0)' IN v_def) = 0 THEN
    v_def := replace(
      v_def,
      'v_active integer; v_done integer;',
      'v_active integer; v_postponed integer; v_done integer;'
    );
    v_def := replace(
      v_def,
      'IN (''active'',''done'',''all'')',
      'IN (''active'',''postponed'',''done'',''all'')'
    );
    v_def := replace(
      v_def,
      'count(*) FILTER (WHERE lower(status)<>''done'')::integer',
      'count(*) FILTER (WHERE lower(status)=''postponed'')::integer, count(*) FILTER (WHERE lower(status) NOT IN (''done'',''postponed''))::integer'
    );
    v_def := replace(
      v_def,
      'INTO v_done,v_active FROM visible;',
      'INTO v_done,v_postponed,v_active FROM visible;'
    );
    v_def := replace(
      v_def,
      '(v_status=''all'' OR (v_status=''done'' AND lower(j."status")=''done'') OR (v_status=''active'' AND lower(j."status")<>''done''))',
      '(v_status=''all'' OR (v_status=''done'' AND lower(j."status")=''done'') OR (v_status=''postponed'' AND lower(j."status")=''postponed'') OR (v_status=''active'' AND lower(j."status") NOT IN (''done'',''postponed'')))'
    );
    v_def := replace(
      v_def,
      '''jobOrderCounts'',jsonb_build_object(''active'',coalesce(v_active,0),''done'',coalesce(v_done,0))',
      '''jobOrderCounts'',jsonb_build_object(''active'',coalesce(v_active,0),''postponed'',coalesce(v_postponed,0),''done'',coalesce(v_done,0))'
    );
    IF position('v_postponed' IN v_def) = 0 OR position('''postponed'',coalesce(v_postponed,0)' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Assertion gagal pada projectflow_get_job_orders.';
    END IF;
    EXECUTE v_def;
  END IF;

  -- 5d. projectflow_monitor: sertakan status & alasan postpone
  v_def := pg_get_functiondef('public.projectflow_monitor()'::regprocedure);
  IF position('''postponeReason''' IN v_def) = 0 THEN
    v_def := replace(
      v_def,
      '''status'',CASE WHEN lower(s."isCompleted")=''true'' THEN ''done''',
      '''postponeReason'',coalesce(s."postponeReason",''''),''postponeResumeDate'',coalesce(s."postponeResumeDate",''''),''status'',CASE WHEN lower(coalesce(s."postponed",''false''))=''true'' THEN ''postponed'' WHEN lower(s."isCompleted")=''true'' THEN ''done'''
    );
    v_def := replace(
      v_def,
      '''id'',t.id,''title'',t.title,''assignee'',t.pic,''status'',t.status,',
      '''id'',t.id,''title'',t.title,''assignee'',t.pic,''status'',t.status,''postponeReason'',coalesce(t."postponeReason",''''),''postponeResumeDate'',coalesce(t."postponeResumeDate",''''),'
    );
    v_def := replace(
      v_def,
      '''id'',p.id,''name'',p.name,''status'',p.state,''color'',p.color,',
      '''id'',p.id,''name'',p.name,''status'',p.state,''color'',p.color,''postponeReason'',coalesce(p."postponeReason",''''),''postponeResumeDate'',coalesce(p."postponeResumeDate",''''),'
    );
    v_def := replace(
      v_def,
      '''jobOrderNo'',j."jobOrderNo",''title'',j.title,''status'',j.state,''priority'',j.priority,',
      '''jobOrderNo'',j."jobOrderNo",''title'',j.title,''status'',j.state,''priority'',j.priority,''postponeReason'',coalesce(j."postponeReason",''''),''postponeResumeDate'',coalesce(j."postponeResumeDate",''''),'
    );
    IF position('postponeReason' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Assertion gagal pada projectflow_monitor.';
    END IF;
    EXECUTE v_def;
  END IF;
END;
$$;

-- 6. Perbarui notifikasi bell (projectflow_get_notifications) & push FCM (projectflow_resolve_push_targets)
DO $$
DECLARE
  v_def text;
  v_old text;
  v_new text;
BEGIN
  v_def := pg_get_functiondef('public.projectflow_get_notifications(jsonb)'::regprocedure);
  IF position('work-postponed' IN v_def) = 0 THEN
    -- 6a. Kecualikan task yang di-postpone atau berada di proyek yang di-postpone dari pengingat deadline/aktif
    v_def := replace(
      v_def,
      E'FROM projectflow_import."Tasks" t\r\n      WHERE lower(coalesce(t."status", \'\')) <> \'done\'',
      E'FROM projectflow_import."Tasks" t\n      LEFT JOIN projectflow_import."Projects" tp ON tp."id" = t."projectId"\n      WHERE lower(coalesce(t."status", \'\')) NOT IN (\'done\', \'postponed\')\n        AND lower(coalesce(tp."status", \'\')) <> \'postponed\''
    );
    v_def := replace(
      v_def,
      E'FROM projectflow_import."Tasks" t\n      WHERE lower(coalesce(t."status", \'\')) <> \'done\'',
      E'FROM projectflow_import."Tasks" t\n      LEFT JOIN projectflow_import."Projects" tp ON tp."id" = t."projectId"\n      WHERE lower(coalesce(t."status", \'\')) NOT IN (\'done\', \'postponed\')\n        AND lower(coalesce(tp."status", \'\')) <> \'postponed\''
    );

    -- 6b. Kecualikan subtask yang di-postpone atau induk task/proyeknya di-postpone
    v_def := replace(
      v_def,
      E'JOIN projectflow_import."Tasks" t ON t."id" = st."taskId"\r\n      WHERE lower(coalesce(st."isCompleted", \'false\')) <> \'true\'\r\n        AND lower(coalesce(t."status", \'\')) <> \'done\'',
      E'JOIN projectflow_import."Tasks" t ON t."id" = st."taskId"\n      LEFT JOIN projectflow_import."Projects" sp ON sp."id" = t."projectId"\n      WHERE lower(coalesce(st."isCompleted", \'false\')) <> \'true\'\n        AND lower(coalesce(st."postponed", \'false\')) <> \'true\'\n        AND lower(coalesce(t."status", \'\')) NOT IN (\'done\', \'postponed\')\n        AND lower(coalesce(sp."status", \'\')) <> \'postponed\''
    );
    v_def := replace(
      v_def,
      E'JOIN projectflow_import."Tasks" t ON t."id" = st."taskId"\n      WHERE lower(coalesce(st."isCompleted", \'false\')) <> \'true\'\n        AND lower(coalesce(t."status", \'\')) <> \'done\'',
      E'JOIN projectflow_import."Tasks" t ON t."id" = st."taskId"\n      LEFT JOIN projectflow_import."Projects" sp ON sp."id" = t."projectId"\n      WHERE lower(coalesce(st."isCompleted", \'false\')) <> \'true\'\n        AND lower(coalesce(st."postponed", \'false\')) <> \'true\'\n        AND lower(coalesce(t."status", \'\')) NOT IN (\'done\', \'postponed\')\n        AND lower(coalesce(sp."status", \'\')) <> \'postponed\''
    );

    -- 6c. Tambah section 8: notifikasi Postpone untuk Koordinator, Supervisor, Manager, dan pembuat/penyetuju
    v_old := 'SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC), ''[]''::jsonb) INTO v_items FROM notifications;';
    v_new := $postpone_notif$
    UNION ALL

    -- 8A. Notifikasi Proyek ditunda (Postpone)
    SELECT jsonb_build_object(
      'type', 'work-postponed',
      'entityType', 'project',
      'projectId', p."id",
      'message', '[Postpone] Proyek "' || coalesce(nullif(p."name", ''), 'Proyek') || '" ditunda oleh ' ||
        coalesce((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(coalesce(p."postponedBy", '')) LIMIT 1), nullif(p."postponedBy", ''), 'Tim') ||
        CASE WHEN coalesce(p."postponeReason", '') <> '' THEN ': ' || left(p."postponeReason", 140) ELSE '' END,
      'icon', 'pause-circle',
      'color', 'warning',
      'time', coalesce(nullif(p."postponedAt", ''), p."createdAt", '')
    ) AS item, coalesce(nullif(p."postponedAt", ''), p."createdAt", '') AS sort_time
    FROM projectflow_import."Projects" p
    WHERE lower(coalesce(p."status", '')) = 'postponed'
      AND (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator']
           OR lower(coalesce(p."createdBy", '')) = lower(v_user.username)
           OR lower(coalesce(p."manager", '')) = lower(v_user.username)
           OR lower(coalesce(p."supervisor", '')) = lower(v_user.username))

    UNION ALL

    -- 8B. Notifikasi Task ditunda (Postpone)
    SELECT jsonb_build_object(
      'type', 'work-postponed',
      'entityType', 'task',
      'taskId', t."id",
      'projectId', t."projectId",
      'message', '[Postpone] Task "' || coalesce(nullif(t."title", ''), 'Task') || '" ditunda oleh ' ||
        coalesce((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(coalesce(t."postponedBy", '')) LIMIT 1), nullif(t."postponedBy", ''), 'Tim') ||
        CASE WHEN coalesce(t."postponeReason", '') <> '' THEN ': ' || left(t."postponeReason", 140) ELSE '' END,
      'icon', 'pause-circle',
      'color', 'warning',
      'time', coalesce(nullif(t."postponedAt", ''), t."updatedAt", t."createdAt", '')
    ) AS item, coalesce(nullif(t."postponedAt", ''), t."updatedAt", t."createdAt", '') AS sort_time
    FROM projectflow_import."Tasks" t
    WHERE lower(coalesce(t."status", '')) = 'postponed'
      AND public.projectflow_task_visible_to_user(v_user, t."id")
      AND (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator']
           OR lower(coalesce(t."createdBy", '')) = lower(v_user.username)
           OR lower(coalesce(t."coordinator", '')) = lower(v_user.username))

    UNION ALL

    -- 8C. Notifikasi Subtask ditunda (Postpone)
    SELECT jsonb_build_object(
      'type', 'work-postponed',
      'entityType', 'subtask',
      'taskId', s."taskId",
      'subtaskId', s."id",
      'projectId', t."projectId",
      'message', '[Postpone] Subtask "' || coalesce(nullif(s."text", ''), 'Subtask') || '" ditunda oleh ' ||
        coalesce((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(coalesce(s."postponedBy", '')) LIMIT 1), nullif(s."postponedBy", ''), 'Tim') ||
        CASE WHEN coalesce(s."postponeReason", '') <> '' THEN ': ' || left(s."postponeReason", 140) ELSE '' END,
      'icon', 'pause-circle',
      'color', 'warning',
      'time', coalesce(nullif(s."postponedAt", ''), s."updatedAt", s."createdAt", '')
    ) AS item, coalesce(nullif(s."postponedAt", ''), s."updatedAt", s."createdAt", '') AS sort_time
    FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id" = s."taskId"
    WHERE lower(coalesce(s."postponed", 'false')) = 'true'
      AND public.projectflow_subtask_visible_to_user(v_user, s."id")
      AND (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator']
           OR lower(coalesce(s."createdBy", '')) = lower(v_user.username)
           OR lower(coalesce(t."coordinator", '')) = lower(v_user.username))

    UNION ALL

    -- 8D. Notifikasi Job Order ditunda (Postpone)
    SELECT jsonb_build_object(
      'type', 'work-postponed',
      'entityType', 'job_order',
      'jobOrderId', j."id",
      'jobOrderNo', coalesce(j."jobOrderNo", ''),
      'message', '[Postpone] ' || coalesce(nullif(j."jobOrderNo", '') || ' · ', '') || coalesce(nullif(j."title", ''), 'Job Order') || ' ditunda oleh ' ||
        coalesce((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username) = lower(coalesce(j."postponedBy", '')) LIMIT 1), nullif(j."postponedBy", ''), 'Tim') ||
        CASE WHEN coalesce(j."postponeReason", '') <> '' THEN ': ' || left(j."postponeReason", 140) ELSE '' END,
      'icon', 'pause-circle',
      'color', 'warning',
      'time', coalesce(nullif(j."postponedAt", ''), j."updatedAt", j."createdAt", '')
    ) AS item, coalesce(nullif(j."postponedAt", ''), j."updatedAt", j."createdAt", '') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE lower(coalesce(j."status", '')) = 'postponed'
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders')
      AND (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator']
           OR lower(coalesce(j."issuedBy", '')) = lower(v_user.username)
           OR public.projectflow_job_order_approver_is(j."approverUsername", v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name))
  )
  SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC), '[]'::jsonb) INTO v_items FROM notifications;$postpone_notif$;

    IF position('SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC), ''[]''::jsonb) INTO v_items FROM notifications;' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Anchor akhir CTE tidak ditemukan pada projectflow_get_notifications.';
    END IF;
    -- Replace trailing closing paren right before SELECT coalesce(...)
    v_def := regexp_replace(
      v_def,
      '\)\s*\r?\n\s*SELECT coalesce\(jsonb_agg\(item ORDER BY sort_time DESC\), ''\[\]''::jsonb\) INTO v_items FROM notifications;',
      v_new
    );
    IF position('work-postponed' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Patch work-postponed gagal pada projectflow_get_notifications.';
    END IF;
    EXECUTE v_def;
  END IF;

  -- 6d. projectflow_resolve_push_targets: tambah trigger setWorkPostponeState
  v_def := pg_get_functiondef('public.projectflow_resolve_push_targets(text,jsonb,jsonb)'::regprocedure);
  IF position('setWorkPostponeState' IN v_def) = 0 THEN
    v_old := 'IF coalesce(array_length(v_usernames, 1), 0) > 0 AND v_title <> '''' THEN';
    v_new := $postpone_push$ELSIF p_action = 'setWorkPostponeState' THEN
    DECLARE
      v_pe text := lower(coalesce(p_result->>'entityType', p_args->>1, ''));
      v_pa text := lower(coalesce(p_result->>'action', p_args->>3, ''));
      v_pr text := coalesce(p_result->>'postponeReason', p_args->>4, '');
      v_pt text := coalesce(p_result->>'title', 'Pekerjaan');
      v_pl text;
      v_proj_rec projectflow_import."Projects"%ROWTYPE;
      v_sub_rec projectflow_import."Subtasks"%ROWTYPE;
    BEGIN
      v_id := coalesce(p_result->>'id', p_args->>2, '');
      v_pl := CASE v_pe WHEN 'project' THEN 'Proyek' WHEN 'task' THEN 'Task' WHEN 'subtask' THEN 'Subtask' WHEN 'job_order' THEN 'Job Order' ELSE 'Pekerjaan' END;
      v_route := CASE v_pe WHEN 'job_order' THEN 'job-orders' WHEN 'project' THEN 'projects' ELSE 'my-tasks' END;

      IF v_pa = 'postpone' THEN
        SELECT array_agg(DISTINCT lower(u.username)) INTO v_usernames
        FROM public.projectflow_app_users u
        WHERE u.status = 'active'
          AND public.projectflow_role_list(u.role, u.additional_roles) && ARRAY['coordinator', 'supervisor', 'project_manager'];

        IF v_pe = 'project' THEN
          SELECT * INTO v_proj_rec FROM projectflow_import."Projects" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := coalesce(v_usernames, ARRAY[]::text[]) || ARRAY[
              lower(coalesce(v_proj_rec."createdBy", '')),
              lower(coalesce(v_proj_rec."manager", '')),
              lower(coalesce(v_proj_rec."supervisor", ''))
            ];
          END IF;
        ELSIF v_pe = 'task' THEN
          SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := coalesce(v_usernames, ARRAY[]::text[]) || ARRAY[
              lower(coalesce(v_task."createdBy", '')),
              lower(coalesce(v_task."coordinator", ''))
            ];
          END IF;
        ELSIF v_pe = 'subtask' THEN
          SELECT * INTO v_sub_rec FROM projectflow_import."Subtasks" WHERE "id" = v_id;
          IF FOUND THEN
            SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id" = v_sub_rec."taskId";
            v_usernames := coalesce(v_usernames, ARRAY[]::text[]) || ARRAY[
              lower(coalesce(v_sub_rec."createdBy", '')),
              lower(coalesce(v_task."coordinator", ''))
            ];
          END IF;
        ELSIF v_pe = 'job_order' THEN
          SELECT * INTO v_job FROM projectflow_import."JobOrders" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := coalesce(v_usernames, ARRAY[]::text[]) || ARRAY[
              lower(coalesce(v_job."issuedBy", '')),
              lower(coalesce(v_job."approverUsername", ''))
            ];
          END IF;
        END IF;

        v_title := 'ProjectFlow · ' || v_pl || ' Ditunda (Postpone)';
        v_body := coalesce(v_actor.full_name, v_actor.username) || ' menunda ' || v_pl || ' "' || v_pt || '": ' || left(v_pr, 100);
      ELSIF v_pa = 'resume' THEN
        IF v_pe = 'project' THEN
          SELECT * INTO v_proj_rec FROM projectflow_import."Projects" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := public.projectflow_project_member_list(v_proj_rec."members") || ARRAY[
              lower(coalesce(v_proj_rec."manager", '')),
              lower(coalesce(v_proj_rec."supervisor", ''))
            ];
          END IF;
        ELSIF v_pe = 'task' THEN
          SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := public.projectflow_assignee_usernames(v_task."assignedUsernames", v_task."assignedTo") || ARRAY[
              lower(coalesce(v_task."coordinator", ''))
            ];
          END IF;
        ELSIF v_pe = 'subtask' THEN
          SELECT * INTO v_sub_rec FROM projectflow_import."Subtasks" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := public.projectflow_assignee_usernames(v_sub_rec."assignedUsernames", v_sub_rec."assignedTo");
          END IF;
        ELSIF v_pe = 'job_order' THEN
          SELECT * INTO v_job FROM projectflow_import."JobOrders" WHERE "id" = v_id;
          IF FOUND THEN
            v_usernames := public.projectflow_assignee_usernames(v_job."assignedUsernames", v_job."assignedTo");
          END IF;
        END IF;

        v_title := 'ProjectFlow · ' || v_pl || ' Dilanjutkan';
        v_body := coalesce(v_actor.full_name, v_actor.username) || ' melanjutkan kembali ' || v_pl || ' "' || v_pt || '".';
      END IF;

      SELECT coalesce(array_agg(DISTINCT x), ARRAY[]::text[]) INTO v_usernames
      FROM unnest(coalesce(v_usernames, ARRAY[]::text[])) AS x
      WHERE coalesce(trim(x), '') <> '';
    END;
  END IF;

  IF coalesce(array_length(v_usernames, 1), 0) > 0 AND v_title <> '' THEN$postpone_push$;

    IF position('END IF;' || E'\n\n' || '  IF coalesce(array_length(v_usernames, 1), 0) > 0' IN v_def) = 0
       AND position(v_old IN v_def) = 0 THEN
      RAISE EXCEPTION 'Anchor tidak ditemukan pada projectflow_resolve_push_targets.';
    END IF;
    v_def := regexp_replace(
      v_def,
      'END IF;\s*\r?\n\s*IF coalesce\(array_length\(v_usernames, 1\), 0\) > 0 AND v_title <> '''' THEN',
      v_new
    );
    IF position('setWorkPostponeState' IN v_def) = 0 THEN
      RAISE EXCEPTION 'Patch setWorkPostponeState gagal pada projectflow_resolve_push_targets.';
    END IF;
    EXECUTE v_def;
  END IF;
END;
$$;

NOTIFY pgrst, 'reload schema';
