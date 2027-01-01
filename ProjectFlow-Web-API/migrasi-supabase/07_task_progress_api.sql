-- Submit, review bertahap, dan bukti progres Task/Subtask.
-- Jalankan setelah 03_auth_profiles.sql, 04_core_read_api.sql, 05_core_write_api.sql, dan 06_job_order_api.sql.
BEGIN;

-- Indeks untuk membaca alur review progres dan bukti per pekerjaan.
CREATE INDEX IF NOT EXISTS projectflow_progress_updates_task_target_idx
  ON projectflow_import."TaskProgressUpdates" ("taskId", "targetType", "targetId", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_progress_reviews_update_stage_idx
  ON projectflow_import."TaskProgressReviews" ("updateId", "stage", "createdAt");
CREATE INDEX IF NOT EXISTS projectflow_progress_evidence_update_idx
  ON projectflow_import."TaskProgressEvidence" ("updateId", "createdAt");

CREATE OR REPLACE FUNCTION public.projectflow_task_visible_to_user(p_user public.projectflow_app_users,p_task_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Tasks" t
    JOIN projectflow_import."Projects" p ON p."id"=t."projectId"
    WHERE t."id"=p_task_id
      AND (public.projectflow_user_menu_enabled(p_user.role,p_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(p_user.role,p_user.additional_roles,'projects'))
      AND (
        public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','project_manager','director']
        OR (
          NOT EXISTS (
            SELECT 1 FROM public.projectflow_app_users assigned_user
            WHERE lower(assigned_user.username)=lower(trim(t."assignedTo"))
              AND 'project_manager'=ANY(public.projectflow_role_list(assigned_user.role,assigned_user.additional_roles))
          )
          AND (
            'supervisor'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
            OR 'coordinator'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
            OR 'technician'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
            OR 'rnd'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
          )
        )
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_subtask_visible_to_user(p_user public.projectflow_app_users,p_subtask_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE s."id"=p_subtask_id
      AND public.projectflow_task_visible_to_user(p_user,t."id")
      AND (
        public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','project_manager','director']
        OR (NOT EXISTS (
          SELECT 1 FROM public.projectflow_app_users assigned_user
          WHERE lower(assigned_user.username)=lower(trim(s."assignedTo"))
            AND 'project_manager'=ANY(public.projectflow_role_list(assigned_user.role,assigned_user.additional_roles))
        ) AND NOT EXISTS (
          SELECT 1 FROM public.projectflow_app_users assigned_user
          WHERE lower(assigned_user.username)=lower(trim(t."assignedTo"))
            AND 'project_manager'=ANY(public.projectflow_role_list(assigned_user.role,assigned_user.additional_roles))
        ))
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_task_progress_stages(
  p_route text,p_submitted text,p_coordinator text,p_supervisor text,p_manager text
) RETURNS text[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE
    WHEN p_route='manager_self' THEN ARRAY['manager_auto']::text[]
    WHEN p_route='supervisor_manager' THEN ARRAY['manager']::text[]
    WHEN coalesce(p_submitted,'')=coalesce(p_coordinator,'') AND EXISTS (
      SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(coalesce(p_submitted,''))
        AND u.status='active' AND 'project_manager'=ANY(public.projectflow_role_list(u.role,u.additional_roles))
    ) THEN ARRAY['manager_auto']::text[]
    WHEN coalesce(p_supervisor,'')='' THEN ARRAY['supervisor']::text[]
    WHEN coalesce(p_coordinator,'')='' OR p_coordinator=p_supervisor THEN ARRAY['supervisor']::text[]
    ELSE ARRAY['coordinator','supervisor']::text[] END
$$;

CREATE OR REPLACE FUNCTION public.projectflow_task_progress_state(p_update_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_update projectflow_import."TaskProgressUpdates"%ROWTYPE;
  v_stages text[]; v_stage text; v_reviews jsonb; v_review jsonb; v_next_stage text:=''; v_next_username text:=''; v_state text:='approved';
  v_legacy record; v_stage_review record; v_latest jsonb:='null'::jsonb;
BEGIN
  SELECT * INTO v_update FROM projectflow_import."TaskProgressUpdates" WHERE "id"=p_update_id;
  IF NOT FOUND THEN RETURN jsonb_build_object('state','missing','reviews','[]'::jsonb); END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r."createdAt",r."id"),'[]'::jsonb) INTO v_reviews
  FROM projectflow_import."TaskProgressReviews" r WHERE r."updateId"=p_update_id;
  SELECT r.* INTO v_legacy FROM projectflow_import."TaskProgressReviews" r
  WHERE r."updateId"=p_update_id AND coalesce(trim(r."stage"),'')=''
  ORDER BY r."createdAt" DESC,r."id" DESC LIMIT 1;
  IF FOUND THEN
    v_latest:=to_jsonb(v_legacy);
    v_state:=CASE WHEN v_legacy."decision"='approved' THEN 'approved' ELSE 'revision' END;
    RETURN jsonb_build_object('state',v_state,'review',v_latest,'reviews',v_reviews,'nextStage','','nextReviewerUsername','');
  END IF;
  v_stages:=public.projectflow_task_progress_stages(v_update."approvalRoute",v_update."submittedByUsername",v_update."coordinatorUsername",v_update."supervisorUsername",v_update."managerUsername");
  FOREACH v_stage IN ARRAY v_stages LOOP
    SELECT r.* INTO v_stage_review FROM projectflow_import."TaskProgressReviews" r
    WHERE r."updateId"=p_update_id AND r."stage"=v_stage
    ORDER BY r."createdAt" DESC,r."id" DESC LIMIT 1;
    IF NOT FOUND THEN
      v_state:='pending'; v_next_stage:=v_stage;
      v_next_username:=CASE v_stage WHEN 'coordinator' THEN v_update."coordinatorUsername" WHEN 'supervisor' THEN v_update."supervisorUsername" WHEN 'manager' THEN v_update."managerUsername" ELSE v_update."submittedByUsername" END;
      EXIT;
    END IF;
    v_latest:=to_jsonb(v_stage_review);
    IF v_stage_review."decision"='revision' THEN v_state:='revision'; EXIT; END IF;
  END LOOP;
  v_review:=CASE WHEN v_latest='null'::jsonb THEN 'null'::jsonb ELSE v_latest END;
  RETURN jsonb_build_object('state',v_state,'review',v_review,'reviews',v_reviews,'nextStage',v_next_stage,'nextReviewerUsername',v_next_username);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_submit_task_progress(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record; v_subtask record;
  v_target_type text; v_target_id text; v_target_title text; v_assignee text; v_assignee_user public.projectflow_app_users%ROWTYPE;
  v_progress integer; v_note text; v_work_date text; v_result text; v_issues text; v_next text;
  v_route text; v_coordinator text; v_supervisor text; v_manager text; v_update_id text; v_now text; v_latest record;
  v_has_latest boolean:=false; v_supersedes text:=''; v_state jsonb; v_stages text[]; v_evidence jsonb; v_file jsonb; v_file_id text; v_stage_size bigint; v_effective numeric:=0; v_project_progress numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) THEN RAISE EXCEPTION 'Menu Task Saya belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_target_type:=coalesce(p_data->>'targetType',''); v_target_id:=coalesce(p_data->>'targetId','');
  IF v_target_type NOT IN ('task','subtask') OR v_target_id='' THEN RAISE EXCEPTION 'Task atau Subtask yang dipilih tidak valid.'; END IF;
  BEGIN v_progress:=round((p_data->>'progress')::numeric)::integer; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Progres harus berupa angka antara 0 sampai 100%%.'; END;
  IF v_progress NOT BETWEEN 0 AND 100 THEN RAISE EXCEPTION 'Progres harus antara 0 sampai 100%%.'; END IF;
  IF v_progress < 1 THEN RAISE EXCEPTION 'Progres harus lebih dari nol persen. Pilih progres sebelum dikirim untuk persetujuan.'; END IF;
  v_note:=trim(coalesce(p_data->>'note','')); v_work_date:=coalesce(p_data->>'workDate','');
  v_result:=trim(coalesce(p_data->>'resultSummary','')); v_issues:=trim(coalesce(p_data->>'issuesAndResolution','')); v_next:=trim(coalesce(p_data->>'nextPlan',''));
  IF length(v_note)>2000 OR length(v_result)>3000 OR length(v_issues)>3000 OR length(v_next)>3000 THEN RAISE EXCEPTION 'Catatan progres melewati batas panjang yang diizinkan.'; END IF;
  IF v_result='' THEN RAISE EXCEPTION 'Hasil atau deliverable pekerjaan wajib diisi.'; END IF;
  IF coalesce(v_work_date,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END IF;
  BEGIN PERFORM v_work_date::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END;
  IF v_target_type='task' THEN
    SELECT t.*,p."manager" AS project_manager,p."supervisor" AS project_supervisor INTO v_task
    FROM projectflow_import."Tasks" t JOIN projectflow_import."Projects" p ON p."id"=t."projectId" WHERE t."id"=v_target_id FOR UPDATE OF t;
    IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,v_target_id) OR lower(coalesce(v_task."status",''))='done' OR lower(trim(v_task."assignedTo"))<>lower(v_user.username) THEN
      RAISE EXCEPTION 'Task tidak ditemukan atau Anda bukan PIC yang dapat mengirim progresnya.' USING ERRCODE='42501';
    END IF;
    v_target_title:=v_task."title"; v_assignee:=v_task."assignedTo"; v_supervisor:=coalesce(v_task.project_supervisor,''); v_manager:=coalesce(v_task.project_manager,''); v_coordinator:=coalesce(v_task."coordinator",'');
    IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_target_id) THEN
      IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_target_id AND lower(coalesce(s."isCompleted",'false'))<>'true') OR v_progress<>100 THEN
        RAISE EXCEPTION 'Task utama baru dapat diajukan setelah seluruh Subtask disetujui dan mencapai 100%%.';
      END IF;
      v_progress:=100;
    END IF;
  ELSE
    SELECT s.*,t."projectId",t."assignedTo" AS task_assignee,t."coordinator",p."manager" AS project_manager,p."supervisor" AS project_supervisor
    INTO v_subtask FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    JOIN projectflow_import."Projects" p ON p."id"=t."projectId" WHERE s."id"=v_target_id FOR UPDATE OF s,t;
    IF NOT FOUND OR NOT public.projectflow_subtask_visible_to_user(v_user,v_target_id)
      OR lower(coalesce((SELECT t."status" FROM projectflow_import."Tasks" t WHERE t."id"=v_subtask."taskId"),''))='done'
      OR lower(trim(v_subtask."assignedTo"))<>lower(v_user.username) THEN
      RAISE EXCEPTION 'Subtask tidak ditemukan atau Anda bukan PIC yang dapat mengirim progresnya.' USING ERRCODE='42501';
    END IF;
    SELECT t.*,p."manager" AS project_manager,p."supervisor" AS project_supervisor INTO v_task
    FROM projectflow_import."Tasks" t JOIN projectflow_import."Projects" p ON p."id"=t."projectId" WHERE t."id"=v_subtask."taskId";
    v_target_title:=v_subtask."text"; v_assignee:=v_subtask."assignedTo"; v_supervisor:=coalesce(v_subtask.project_supervisor,''); v_manager:=coalesce(v_subtask.project_manager,''); v_coordinator:=coalesce(v_subtask."coordinator",'');
    IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId"=v_subtask."taskId" AND child."parentSubtaskId"=v_target_id) THEN
      IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId"=v_subtask."taskId" AND child."parentSubtaskId"=v_target_id AND lower(coalesce(child."isCompleted",'false'))<>'true') OR v_progress<>100 OR lower(coalesce(v_subtask."isCompleted",'false'))='true' THEN
        RAISE EXCEPTION 'Subtask induk hanya dapat diajukan setelah semua Subtask turunannya disetujui.';
      END IF;
      v_progress:=100;
    END IF;
  END IF;
  SELECT * INTO v_assignee_user FROM public.projectflow_app_users u WHERE lower(u.username)=lower(trim(v_assignee)) AND u.status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun PIC tidak aktif.'; END IF;
  IF public.projectflow_normalize_role(v_assignee_user.role)='supervisor' THEN v_route:='supervisor_manager';
  ELSIF 'project_manager'=ANY(public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles)) THEN v_route:='manager_self';
  ELSIF 'supervisor'=ANY(public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles)) THEN v_route:='supervisor_manager';
  ELSE v_route:='responsible_supervisor'; END IF;
  IF v_route<>'manager_self' AND v_note='' THEN RAISE EXCEPTION 'Catatan pekerjaan wajib diisi.'; END IF;
  IF v_route='responsible_supervisor' AND (v_supervisor='' OR NOT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(v_supervisor) AND u.status='active'
      AND 'supervisor'=ANY(public.projectflow_role_list(u.role,u.additional_roles)))) THEN
    RAISE EXCEPTION 'Proyek belum memiliki Supervisor aktif.';
  END IF;
  IF v_route='supervisor_manager' AND (v_manager='' OR NOT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(v_manager) AND u.status='active'
      AND public.projectflow_role_list(u.role,u.additional_roles) && ARRAY['admin','project_manager'])) THEN
    RAISE EXCEPTION 'Proyek belum memiliki Manager aktif untuk mengonfirmasi progres Supervisor.';
  END IF;
  IF v_route='responsible_supervisor' AND v_coordinator<>'' AND v_coordinator<>v_supervisor AND NOT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(v_coordinator) AND u.status='active'
      AND public.projectflow_role_list(u.role,u.additional_roles) && ARRAY['project_manager','coordinator','supervisor']) THEN
    RAISE EXCEPTION 'Penanggung jawab Task harus akun Manager, Koordinator, atau Supervisor aktif.';
  END IF;
  IF v_route='responsible_supervisor' AND (lower(v_user.username)=lower(v_supervisor) OR (v_coordinator<>'' AND v_coordinator<>v_supervisor AND lower(v_user.username)=lower(v_coordinator))) THEN
    RAISE EXCEPTION 'PIC tidak dapat mengonfirmasi pengajuan progresnya sendiri.';
  END IF;
  IF v_route='supervisor_manager' AND lower(v_user.username)=lower(v_manager) THEN RAISE EXCEPTION 'Manager proyek tidak dapat mengonfirmasi progresnya sendiri sebagai Supervisor PIC.'; END IF;
  v_evidence:=p_data->'evidenceFiles';
  IF v_evidence IS NULL OR jsonb_typeof(v_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar bukti pekerjaan tidak valid.'; END IF;
  IF jsonb_array_length(v_evidence)<1 OR jsonb_array_length(v_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 foto atau berkas bukti.'; END IF;
  SELECT u.* INTO v_latest FROM projectflow_import."TaskProgressUpdates" u
  WHERE u."taskId"=v_task."id" AND u."targetType"=v_target_type AND u."targetId"=v_target_id
  ORDER BY u."createdAt" DESC,u."id" DESC LIMIT 1;
  v_has_latest:=FOUND;
  IF v_has_latest THEN
    v_state:=public.projectflow_task_progress_state(v_latest."id");
    IF v_state->>'state'='pending' THEN RAISE EXCEPTION 'Pengajuan progres sebelumnya masih menunggu konfirmasi.'; END IF;
    IF v_state->>'state'='revision' THEN v_supersedes:=v_latest."id"; END IF;
  END IF;
  v_update_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."TaskProgressUpdates" ("id","taskId","targetType","targetId","targetTitle","requestedProgress","note","submittedBy","submittedByUsername","supersedesUpdateId","createdAt","coordinatorUsername","supervisorUsername","approvalRoute","managerUsername","workDate","resultSummary","issuesAndResolution","nextPlan")
  VALUES (v_update_id,v_task."id",v_target_type,v_target_id,v_target_title,v_progress::text,v_note,v_user.legacy_user_id,v_user.username,v_supersedes,v_now,v_coordinator,v_supervisor,v_route,v_manager,v_work_date,v_result,v_issues,v_next);
  FOR v_file IN SELECT value FROM jsonb_array_elements(v_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId','');
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'task-progress',v_target_type||':'||v_target_id,
        left(v_file->>'fileName',200),lower(coalesce(v_file->>'mimeType','')));
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Bukti Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    ELSIF v_file_id NOT LIKE 'storage:'||v_task."id"||'/'||v_target_type||'-'||v_target_id||'/%' OR v_file_id LIKE '%..%' THEN
      RAISE EXCEPTION 'Metadata bukti progres tidak valid.';
    END IF;
    IF coalesce(v_file->>'fileName','')='' OR length(v_file->>'fileName')>200 OR length(coalesce(v_file->>'caption',''))>300 THEN RAISE EXCEPTION 'Metadata bukti progres tidak valid.'; END IF;
    INSERT INTO projectflow_import."TaskProgressEvidence" ("id","updateId","fileId","fileName","mimeType","fileUrl","previewUrl","uploadedBy","createdAt","caption")
    VALUES (gen_random_uuid()::text,v_update_id,v_file_id,v_file->>'fileName',coalesce(v_file->>'mimeType','application/octet-stream'),'', '',v_user.legacy_user_id,v_now,coalesce(v_file->>'caption',''));
  END LOOP;
  v_stages:=public.projectflow_task_progress_stages(v_route,v_user.username,v_coordinator,v_supervisor,v_manager);
  IF v_route='manager_self' THEN
    IF v_target_type='task' THEN
      UPDATE projectflow_import."Tasks" SET "progress"=v_progress::text,"status"=CASE WHEN v_progress>=100 THEN 'done' WHEN v_progress>0 THEN 'in-progress' ELSE 'todo' END,"updatedAt"=v_now WHERE "id"=v_task."id";
    ELSE
      UPDATE projectflow_import."Subtasks" SET "progress"=v_progress::text,"isCompleted"=(v_progress>=100)::text,"updatedAt"=v_now WHERE "id"=v_target_id;
      PERFORM public.projectflow_recalculate_task_progress(v_task."id");
    END IF;
    INSERT INTO projectflow_import."TaskProgressReviews" ("id","updateId","decision","comment","reviewedBy","reviewedByUsername","createdAt","stage")
    VALUES (gen_random_uuid()::text,v_update_id,'approved','Persetujuan otomatis: PIC Manager mengirim bukti pekerjaan.','system','system',v_now,'manager_auto');
    SELECT CASE WHEN count(*)=0 THEN 0 ELSE round(avg(CASE WHEN lower(t."status")='done' THEN 100 WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t."progress"::numeric) ELSE 0 END)) END
      INTO v_project_progress FROM projectflow_import."Tasks" t WHERE t."projectId"=v_task."projectId";
    UPDATE projectflow_import."Projects" SET "progress"=coalesce(v_project_progress,0)::text WHERE "id"=v_task."projectId";
  ELSIF v_target_type='task' AND NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task."id") AND v_progress>=100 THEN
    UPDATE projectflow_import."Tasks" SET "status"='review',"updatedAt"=v_now WHERE "id"=v_task."id";
  END IF;
  IF v_route<>'manager_self' THEN
    SELECT CASE WHEN count(*)=0 THEN 0 ELSE round(avg(CASE WHEN lower(t."status")='done' THEN 100 WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t."progress"::numeric) ELSE 0 END)) END
      INTO v_project_progress FROM projectflow_import."Tasks" t WHERE t."projectId"=v_task."projectId";
  END IF;
  IF v_route='manager_self' THEN v_effective:=CASE WHEN v_target_type='task' THEN v_progress ELSE coalesce((SELECT nullif(s."progress",'')::numeric FROM projectflow_import."Subtasks" s WHERE s."id"=v_target_id),0) END;
  ELSE v_effective:=CASE WHEN v_target_type='task' THEN coalesce(nullif(v_task."progress",'')::numeric,0) ELSE coalesce(nullif(v_subtask."progress",'')::numeric,0) END; END IF;
  RETURN jsonb_build_object('success',true,'message',CASE WHEN v_route='manager_self' THEN 'Bukti terkirim. Progres Manager langsung disetujui.' WHEN v_route='supervisor_manager' THEN 'Bukti terkirim dan menunggu persetujuan Manager proyek.' ELSE 'Pengajuan progres dan bukti terkirim untuk konfirmasi Penanggung Jawab/Supervisor.' END,
    'update',jsonb_build_object('id',v_update_id,'taskId',v_task."id",'targetType',v_target_type,'targetId',v_target_id,'targetTitle',v_target_title,'progress',v_progress,'note',v_note,'workDate',v_work_date,'resultSummary',v_result,'issuesAndResolution',v_issues,'nextPlan',v_next,'submittedBy',v_user.legacy_user_id,'submittedByUsername',v_user.username,'coordinatorUsername',v_coordinator,'supervisorUsername',v_supervisor,'supersedesUpdateId',v_supersedes,'createdAt',v_now,'state',CASE WHEN v_route='manager_self' THEN 'approved' ELSE 'pending' END,'evidence',v_evidence),
    'effectiveProgress',v_effective,'task',to_jsonb(v_task),'projectId',v_task."projectId",'projectProgress',coalesce(v_project_progress,0));
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_review_task_progress(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_update record; v_task record; v_project record; v_state jsonb;
  v_stage text; v_reviewer text; v_decision text; v_comment text; v_stages text[]; v_final_stage text; v_now text; v_progress numeric; v_subtask record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) THEN RAISE EXCEPTION 'Menu Task Saya belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles); v_decision:=lower(coalesce(p_data->>'decision','')); v_comment:=trim(coalesce(p_data->>'comment',''));
  IF v_decision='approve' THEN v_decision:='approved'; END IF;
  IF v_decision NOT IN ('approved','revision') THEN RAISE EXCEPTION 'Pilih Setujui atau Minta Revisi.'; END IF;
  IF (v_decision='revision' AND v_comment='') OR length(v_comment)>2000 THEN RAISE EXCEPTION 'Catatan revisi wajib diisi dan maksimal 2.000 karakter.'; END IF;
  SELECT u.* INTO v_update FROM projectflow_import."TaskProgressUpdates" u WHERE u."id"=p_data->>'updateId' FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan progres tidak ditemukan.'; END IF;
  SELECT t.*,p."manager" AS project_manager,p."supervisor" AS project_supervisor INTO v_task
  FROM projectflow_import."Tasks" t JOIN projectflow_import."Projects" p ON p."id"=t."projectId" WHERE t."id"=v_update."taskId";
  IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,v_task."id") THEN RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  v_state:=public.projectflow_task_progress_state(v_update."id");
  IF v_state->>'state'<>'pending' OR coalesce(v_state->>'nextStage','')='' THEN RAISE EXCEPTION 'Pengajuan ini sudah ditinjau atau tidak lagi menunggu konfirmasi.'; END IF;
  v_stage:=v_state->>'nextStage'; v_reviewer:=coalesce(v_state->>'nextReviewerUsername','');
  IF lower(v_reviewer)<>lower(v_user.username) THEN RAISE EXCEPTION 'Pengajuan saat ini menunggu konfirmasi reviewer berikutnya.' USING ERRCODE='42501'; END IF;
  IF lower(v_update."submittedByUsername")=lower(v_user.username) AND v_stage<>'manager_auto' THEN RAISE EXCEPTION 'Pengaju tidak dapat mengonfirmasi progresnya sendiri.' USING ERRCODE='42501'; END IF;
  IF (v_stage='manager' AND NOT (v_roles && ARRAY['admin','project_manager']))
     OR (v_stage='manager_auto' AND NOT 'project_manager'=ANY(v_roles))
     OR (v_stage='supervisor' AND NOT 'supervisor'=ANY(v_roles))
     OR (v_stage='coordinator' AND NOT (v_roles && ARRAY['project_manager','coordinator'] OR ('supervisor'=ANY(v_roles) AND v_task."coordinator"=v_user.username))) THEN
    RAISE EXCEPTION 'Role Anda tidak berwenang mengonfirmasi tahap ini.' USING ERRCODE='42501';
  END IF;
  IF v_decision='approved' THEN
    IF coalesce(nullif(v_update."requestedProgress",'')::numeric,0)<1 THEN
      RAISE EXCEPTION 'Pengajuan ini mencatat progres nol. Minta PIC merevisi dan mengajukan ulang dengan progres di atas nol persen.';
    END IF;
    IF v_update."targetType"='task' AND EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task."id") THEN
      IF coalesce(nullif(v_update."requestedProgress",'')::numeric,0)<>100 OR EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task."id" AND lower(coalesce(s."isCompleted",'false'))<>'true') THEN
        RAISE EXCEPTION 'Bukti penyelesaian Task utama hanya dapat disetujui setelah seluruh Subtask selesai.';
      END IF;
    ELSIF v_update."targetType"='subtask' THEN
      SELECT s.* INTO v_subtask FROM projectflow_import."Subtasks" s WHERE s."id"=v_update."targetId" AND s."taskId"=v_task."id";
      IF NOT FOUND OR (EXISTS (SELECT 1 FROM projectflow_import."Subtasks" c WHERE c."taskId"=v_task."id" AND c."parentSubtaskId"=v_update."targetId") AND
        (coalesce(nullif(v_update."requestedProgress",'')::numeric,0)<>100 OR EXISTS (SELECT 1 FROM projectflow_import."Subtasks" c WHERE c."taskId"=v_task."id" AND c."parentSubtaskId"=v_update."targetId" AND lower(coalesce(c."isCompleted",'false'))<>'true'))) THEN
        RAISE EXCEPTION 'Subtask target tidak lagi dapat dikonfirmasi dalam keadaan saat ini.';
      END IF;
    ELSIF v_update."targetType"<>'task' THEN RAISE EXCEPTION 'Jenis target pengajuan progres tidak valid.';
    END IF;
  END IF;
  v_stages:=public.projectflow_task_progress_stages(v_update."approvalRoute",v_update."submittedByUsername",v_update."coordinatorUsername",v_update."supervisorUsername",v_update."managerUsername");
  v_final_stage:=v_stages[array_length(v_stages,1)];
  v_now:=now()::text;
  INSERT INTO projectflow_import."TaskProgressReviews" ("id","updateId","decision","comment","reviewedBy","reviewedByUsername","createdAt","stage")
  VALUES (gen_random_uuid()::text,v_update."id",v_decision,v_comment,v_user.legacy_user_id,v_user.username,v_now,v_stage);
  IF v_decision='approved' AND v_stage=v_final_stage THEN
    v_progress:=coalesce(nullif(v_update."requestedProgress",'')::numeric,0);
    IF v_update."targetType"='task' THEN
      UPDATE projectflow_import."Tasks" SET "progress"=v_progress::text,"status"=CASE WHEN v_progress>=100 THEN 'done' WHEN v_progress>0 THEN 'in-progress' ELSE 'todo' END,"updatedAt"=v_now WHERE "id"=v_task."id";
    ELSE
      IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task."id" AND s."parentSubtaskId"=v_update."targetId") THEN
        UPDATE projectflow_import."Subtasks" SET "isCompleted"='true',"updatedAt"=v_now WHERE "id"=v_update."targetId";
      ELSE
        UPDATE projectflow_import."Subtasks" SET "progress"=v_progress::text,"isCompleted"=(v_progress>=100)::text,"updatedAt"=v_now WHERE "id"=v_update."targetId";
      END IF;
      PERFORM public.projectflow_recalculate_task_progress(v_task."id");
    END IF;
    SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
    SELECT CASE WHEN count(*)=0 THEN 0 ELSE round(avg(CASE WHEN lower(t."status")='done' THEN 100 WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t."progress"::numeric) ELSE 0 END)) END
    INTO v_progress FROM projectflow_import."Tasks" t WHERE t."projectId"=v_task."projectId";
    UPDATE projectflow_import."Projects" SET "progress"=coalesce(v_progress,0)::text WHERE "id"=v_task."projectId";
  END IF;
  v_state:=public.projectflow_task_progress_state(v_update."id");
  RETURN jsonb_build_object('success',true,'decision',v_decision,'stage',v_stage,'updateId',v_update."id",
    'projectId',v_task."projectId",'projectProgress',coalesce(nullif((SELECT p."progress" FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId"),'')::numeric,0),
    'message',CASE WHEN v_decision='revision' THEN 'Pengajuan dikembalikan untuk revisi.' WHEN v_state->>'state'='approved' THEN 'Konfirmasi selesai; progres efektif diperbarui.' ELSE 'Konfirmasi tahap tersimpan; pengajuan menunggu reviewer berikutnya.' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_progress_workflow(p_task_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_can_review boolean; v_can_see_task_updates boolean; v_updates jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu Task Saya belum aktif.' USING ERRCODE='42501'; END IF;
  SELECT t.*,p."supervisor" AS project_supervisor INTO v_task FROM projectflow_import."Tasks" t JOIN projectflow_import."Projects" p ON p."id"=t."projectId" WHERE t."id"=p_task_id;
  IF NOT FOUND OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_can_review:='director'<>ALL(v_roles) AND (
    v_roles && ARRAY['admin','project_manager'] OR ('supervisor'=ANY(v_roles) AND v_task.project_supervisor=v_user.username)
    OR (v_task."coordinator"=v_user.username AND v_roles && ARRAY['project_manager','coordinator','supervisor'])
  );
  v_can_see_task_updates:=v_can_review OR v_task."coordinator"=v_user.username OR v_roles && ARRAY['admin','project_manager','supervisor'];
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',u."id",'taskId',u."taskId",'targetType',u."targetType",'targetId',u."targetId",'targetTitle',u."targetTitle",
    'progress',CASE WHEN u."requestedProgress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN u."requestedProgress"::numeric ELSE 0 END,
    'note',u."note",'workDate',u."workDate",'resultSummary',u."resultSummary",'issuesAndResolution',u."issuesAndResolution",'nextPlan',u."nextPlan",
    'submittedBy',u."submittedBy",'submittedByUsername',u."submittedByUsername",'coordinatorUsername',coalesce(nullif(u."coordinatorUsername",''),v_task."coordinator"),
    'supervisorUsername',coalesce(nullif(u."supervisorUsername",''),v_task.project_supervisor),'supersedesUpdateId',u."supersedesUpdateId",'createdAt',u."createdAt",
    'state',st.value->>'state','reviewComment',coalesce(st.value->'review'->>'comment',''),'reviewedByUsername',coalesce(st.value->'review'->>'reviewedByUsername',''),
    'reviewedAt',coalesce(st.value->'review'->>'createdAt',''),'nextReviewStage',coalesce(st.value->>'nextStage',''),'nextReviewerUsername',coalesce(st.value->>'nextReviewerUsername',''),
    'reviewHistory',coalesce(st.value->'reviews','[]'::jsonb),'canReview',
      (st.value->>'state'='pending' AND lower(st.value->>'nextReviewerUsername')=lower(v_user.username) AND (
        ((st.value->>'nextStage')='manager' AND v_roles && ARRAY['admin','project_manager']) OR
        ((st.value->>'nextStage')='manager_auto' AND 'project_manager'=ANY(v_roles)) OR
        ((st.value->>'nextStage')='supervisor' AND 'supervisor'=ANY(v_roles)) OR
        ((st.value->>'nextStage')='coordinator' AND (v_roles && ARRAY['project_manager','coordinator'] OR ('supervisor'=ANY(v_roles) AND v_task."coordinator"=v_user.username)))
      )),
    'evidence',coalesce(ev.files,'[]'::jsonb)
  ) ORDER BY u."createdAt",u."id"),'[]'::jsonb) INTO v_updates
  FROM projectflow_import."TaskProgressUpdates" u
  CROSS JOIN LATERAL (SELECT public.projectflow_task_progress_state(u."id") AS value) st
  LEFT JOIN LATERAL (
    SELECT jsonb_agg(to_jsonb(e) ORDER BY e."createdAt",e."id") AS files FROM projectflow_import."TaskProgressEvidence" e WHERE e."updateId"=u."id"
  ) ev ON true
  WHERE u."taskId"=p_task_id AND (
    (u."targetType"='task' AND (v_can_see_task_updates OR lower(v_task."assignedTo")=lower(v_user.username))) OR
    (u."targetType"='subtask' AND public.projectflow_subtask_visible_to_user(v_user,u."targetId"))
  );
  RETURN jsonb_build_object('taskId',p_task_id,'canReview',v_can_review,'updates',v_updates);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_progress_evidence(p_task_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_file record; v_update record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  SELECT e.*,u."targetType",u."targetId" INTO v_file FROM projectflow_import."TaskProgressEvidence" e
  JOIN projectflow_import."TaskProgressUpdates" u ON u."id"=e."updateId"
  WHERE u."taskId"=p_task_id AND e."fileId"=p_file_id;
  IF NOT FOUND OR (v_file."targetType"='subtask' AND NOT public.projectflow_subtask_visible_to_user(v_user,v_file."targetId")) THEN RAISE EXCEPTION 'Bukti tidak terhubung ke pekerjaan yang dapat Anda lihat.' USING ERRCODE='42501'; END IF;
  RETURN to_jsonb(v_file);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_upload_task_progress_evidence(p_task_id text,p_target_key text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u
    JOIN projectflow_import."Tasks" t ON t."id"=p_task_id
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND (public.projectflow_user_menu_enabled(u.role,u.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(u.role,u.additional_roles,'projects'))
      AND lower(coalesce(t."status",''))<>'done'
      AND ((p_target_key='task-'||t."id" AND lower(t."assignedTo")=lower(u.username)) OR
        (p_target_key LIKE 'subtask-%' AND EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."id"=substr(p_target_key,9) AND s."taskId"=t."id" AND lower(s."assignedTo")=lower(u.username))))
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_task_progress_evidence(p_file_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u
    JOIN projectflow_import."TaskProgressEvidence" e ON p_file_id=e."fileId"
    JOIN projectflow_import."TaskProgressUpdates" pu ON pu."id"=e."updateId"
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND (public.projectflow_user_menu_enabled(u.role,u.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(u.role,u.additional_roles,'projects'))
      AND ((pu."targetType"='task' AND public.projectflow_task_visible_to_user(u,pu."targetId")) OR
        (pu."targetType"='subtask' AND public.projectflow_subtask_visible_to_user(u,pu."targetId")))
  )
$$;

REVOKE ALL ON FUNCTION public.projectflow_task_visible_to_user(public.projectflow_app_users,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_subtask_visible_to_user(public.projectflow_app_users,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_task_progress_stages(text,text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_task_progress_state(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_can_upload_task_progress_evidence(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_task_progress_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_submit_task_progress(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_review_task_progress(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_progress_workflow(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_can_upload_task_progress_evidence(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_task_progress_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_submit_task_progress(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_review_task_progress(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_progress_workflow(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) TO authenticated;

DROP POLICY IF EXISTS projectflow_task_progress_evidence_insert ON storage.objects;
CREATE POLICY projectflow_task_progress_evidence_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_task_progress_evidence(split_part(name,'/',1),split_part(name,'/',2)));
DROP POLICY IF EXISTS projectflow_task_progress_evidence_select ON storage.objects;
CREATE POLICY projectflow_task_progress_evidence_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_task_progress_evidence('storage:'||name));
DROP POLICY IF EXISTS projectflow_task_progress_evidence_delete ON storage.objects;
CREATE POLICY projectflow_task_progress_evidence_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_task_progress_evidence(split_part(name,'/',1),split_part(name,'/',2)));

NOTIFY pgrst, 'reload schema';
COMMIT;
