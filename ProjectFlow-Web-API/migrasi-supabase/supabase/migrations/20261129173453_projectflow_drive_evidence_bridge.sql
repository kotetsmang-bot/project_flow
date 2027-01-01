-- Keep evidence binaries in the private Google Drive bridge while retaining
-- the existing Supabase metadata and legacy Storage-file compatibility.
BEGIN;

CREATE TABLE IF NOT EXISTS public.projectflow_drive_evidence_staging (
  drive_file_id text PRIMARY KEY,
  auth_user_id uuid NOT NULL,
  scope text NOT NULL CHECK (scope IN ('task-progress','job-order','field-form','project-document')),
  target_id text NOT NULL,
  file_name text NOT NULL,
  mime_type text NOT NULL,
  size_bytes bigint NOT NULL CHECK (size_bytes > 0 AND size_bytes <= 10485760),
  expires_at timestamptz NOT NULL
);
ALTER TABLE public.projectflow_drive_evidence_staging ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.projectflow_drive_evidence_staging FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON TABLE public.projectflow_drive_evidence_staging TO service_role;
CREATE INDEX IF NOT EXISTS projectflow_drive_evidence_staging_expiry_idx
  ON public.projectflow_drive_evidence_staging (expires_at);

CREATE OR REPLACE FUNCTION public.projectflow_consume_drive_evidence(
  p_file_id text,p_scope text,p_target_id text,p_file_name text,p_mime_type text
) RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_size bigint;
BEGIN
  DELETE FROM public.projectflow_drive_evidence_staging s
  WHERE s.drive_file_id=p_file_id AND s.auth_user_id=auth.uid()
    AND s.scope=p_scope AND s.target_id=p_target_id
    AND s.file_name=p_file_name AND lower(s.mime_type)=lower(p_mime_type)
    AND s.expires_at>now()
  RETURNING s.size_bytes INTO v_size;
  RETURN v_size;
END;
$$;
REVOKE ALL ON FUNCTION public.projectflow_consume_drive_evidence(text,text,text,text,text) FROM PUBLIC,anon;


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

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order_progress(p_id text,p_progress integer,p_note text,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_item record; v_status text; v_now text; v_file jsonb; v_file_id text; v_stage_size bigint;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND OR lower(trim(v_item."assignedTo"))<>lower(v_user.username) THEN RAISE EXCEPTION 'Hanya PIC penerima Job Order yang dapat memperbarui progres.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status") IN ('done','awaiting-job-approval') THEN RAISE EXCEPTION 'Job Order menunggu persetujuan atau sudah selesai.'; END IF;
  IF p_progress IS NULL OR p_progress NOT BETWEEN 0 AND 100 THEN RAISE EXCEPTION 'Progres harus berupa angka 0 sampai 100.'; END IF;
  IF length(coalesce(p_note,''))>2000 THEN RAISE EXCEPTION 'Catatan progres maksimal 2.000 karakter.'; END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar bukti pekerjaan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)<1 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 file bukti.'; END IF;
  v_status:=CASE WHEN p_progress=100 THEN 'awaiting-job-approval' ELSE 'in-progress' END; v_now:=now()::text;
  UPDATE projectflow_import."JobOrders" SET "progress"=p_progress::text,"progressNote"=coalesce(p_note,''),"status"=v_status,"approvalNote"='',"updatedAt"=v_now WHERE "id"=p_id;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId','');
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'job-order',p_id,
        left(v_file->>'fileName',255),lower(coalesce(v_file->>'mimeType','')));
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Bukti Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    ELSIF v_file_id NOT LIKE 'storage:'||p_id||'/%' OR v_file_id LIKE '%..%' THEN
      RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.';
    END IF;
    IF coalesce(v_file->>'fileName','')='' OR length(coalesce(v_file->>'fileName',''))>255 OR length(coalesce(v_file->>'caption',''))>500 THEN RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.'; END IF;
    INSERT INTO projectflow_import."JobOrderEvidence" ("id","jobOrderId","fileId","fileName","mimeType","fileUrl","previewUrl","uploadedBy","createdAt","caption")
    VALUES (gen_random_uuid()::text,p_id,v_file_id,v_file->>'fileName',coalesce(v_file->>'mimeType','application/octet-stream'),coalesce(v_file->>'fileUrl',''),coalesce(v_file->>'previewUrl',''),v_user.legacy_user_id,v_now,coalesce(v_file->>'caption',''));
  END LOOP;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,CASE WHEN p_progress=100 THEN 'submitted-for-approval' ELSE 'progress-updated' END,p_progress::text,coalesce(p_note,'')||' · '||jsonb_array_length(p_evidence)||' bukti dilampirkan.',v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'status',v_status,'message',CASE WHEN p_progress=100 THEN 'Hasil pekerjaan dikirim untuk persetujuan.' ELSE 'Progres Job Order berhasil diperbarui.' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_job_order_evidence(p_job_order_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_job record; v_file record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT * INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=p_job_order_id;
  IF NOT FOUND OR NOT public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,v_job."issuedBy",v_job."assignedTo",v_job."approverUsername") THEN RAISE EXCEPTION 'Job Order tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_file FROM projectflow_import."JobOrderEvidence" e WHERE e."jobOrderId"=p_job_order_id AND e."fileId"=p_file_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Berkas tidak tercatat sebagai bukti Job Order.'; END IF;
  RETURN to_jsonb(v_file);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_field_form(p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_id text:=gen_random_uuid()::text;
  v_now text:=now()::text;
  v_date date;
  v_prefix text;
  v_form_no text;
  v_title text;
  v_site text;
  v_unit text;
  v_equipment text;
  v_project_id text;
  v_project_name text:='';
  v_work_types jsonb;
  v_activities jsonb;
  v_materials jsonb;
  v_inspections jsonb;
  v_status text;
  v_file jsonb;
  v_path text;
  v_file_id text;
  v_mime text;
  v_stage_size bigint;
  v_count integer;
  v_evidence_count integer;
  v_total_bytes numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() THEN RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501'; END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data BAPP tidak valid.'; END IF;
  v_title:=left(trim(coalesce(p_data->>'title','')),200);
  v_site:=trim(coalesce(p_data->>'siteName',''));
  v_unit:=trim(coalesce(p_data->>'unitName',''));
  v_equipment:=trim(coalesce(p_data->>'equipmentName',''));
  IF coalesce(p_data->>'workDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END IF;
  BEGIN v_date:=(p_data->>'workDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END;
  IF v_site='' OR length(v_site)>200 OR length(v_unit)>160 OR length(v_equipment)>200 THEN RAISE EXCEPTION 'Periksa nama lokasi, unit, dan perangkat.'; END IF;
  IF length(coalesce(p_data->>'formNo',''))>100 THEN RAISE EXCEPTION 'Nomor BAPP maksimal 100 karakter.'; END IF;
  v_work_types:=coalesce(p_data->'workTypes','[]'::jsonb);
  IF jsonb_typeof(v_work_types) IS DISTINCT FROM 'array' OR jsonb_array_length(v_work_types)=0 OR EXISTS (
    SELECT 1 FROM jsonb_array_elements_text(v_work_types) x(value)
    WHERE value NOT IN ('instalasi-baru','maintenance','preventive-maintenance','corrective-maintenance','replace-perangkat','relokasi-perangkat','upgrade','lainnya')
  ) THEN RAISE EXCEPTION 'Pilih setidaknya satu jenis pekerjaan yang valid.'; END IF;
  IF v_title='' THEN
    SELECT string_agg(CASE value WHEN 'instalasi-baru' THEN 'Instalasi Baru' WHEN 'maintenance' THEN 'Maintenance' WHEN 'preventive-maintenance' THEN 'Preventive Maintenance' WHEN 'corrective-maintenance' THEN 'Corrective Maintenance' WHEN 'replace-perangkat' THEN 'Replace Perangkat' WHEN 'relokasi-perangkat' THEN 'Relokasi Perangkat' WHEN 'upgrade' THEN 'Upgrade' ELSE 'Lainnya' END,', ')
    INTO v_title FROM jsonb_array_elements_text(v_work_types) x(value);
  END IF;
  IF length(coalesce(p_data->>'initialCondition','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(p_data->>'conclusion','')) NOT BETWEEN 1 AND 4000 THEN RAISE EXCEPTION 'Kondisi awal dan kesimpulan wajib diisi (maksimal 4.000 karakter).'; END IF;
  v_status:=coalesce(p_data->>'workStatus','completed');
  IF v_status NOT IN ('completed','partial','follow-up') THEN RAISE EXCEPTION 'Status pekerjaan tidak valid.'; END IF;
  v_activities:=coalesce(p_data->'activities','[]'::jsonb);
  IF jsonb_typeof(v_activities) IS DISTINCT FROM 'array' OR jsonb_array_length(v_activities)=0 OR length(coalesce(v_activities->0->>'activity',''))=0 THEN RAISE EXCEPTION 'Isi setidaknya satu uraian aktivitas pekerjaan.'; END IF;
  IF jsonb_array_length(v_activities)>30 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_activities) x(value) WHERE greatest(length(coalesce(value->>'activity','')),length(coalesce(value->>'result','')),length(coalesce(value->>'note','')))>1000) THEN RAISE EXCEPTION 'Periksa uraian aktivitas, hasil, atau catatan (maksimal 1.000 karakter).'; END IF;
  v_materials:=coalesce(p_data->'materials','[]'::jsonb);
  IF jsonb_typeof(v_materials) IS DISTINCT FROM 'array' OR jsonb_array_length(v_materials)>50 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_materials) x(value) WHERE length(coalesce(value->>'item',''))>300 OR length(coalesce(value->>'quantity',''))>100 OR length(coalesce(value->>'note',''))>500) THEN RAISE EXCEPTION 'Periksa daftar material dan catatannya.'; END IF;
  v_inspections:=coalesce(p_data->'inspections','[]'::jsonb);
  IF jsonb_typeof(v_inspections) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data pemeriksaan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)<1 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 foto dokumentasi pekerjaan.'; END IF;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id; IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF; END IF;
  v_prefix:='BAPP-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  v_form_no:=trim(coalesce(p_data->>'formNo',''));
  IF v_form_no='' THEN SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor BAPP sudah digunakan.'; END IF;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR length(coalesce(v_file->>'fileName',''))=0 THEN RAISE EXCEPTION 'Lampiran foto BAPP tidak valid.'; END IF;
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),left(v_file->>'fileName',200),v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_stage_size;
    ELSE
      v_path:=replace(v_file_id,'storage:','');
      IF v_path !~ '^field-forms/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]{1,140}$' OR v_path ~ '\.\.' THEN RAISE EXCEPTION 'Lampiran foto BAPP tidak valid.'; END IF;
      IF NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path) THEN RAISE EXCEPTION 'Unggahan foto belum selesai.'; END IF;
      v_total_bytes:=v_total_bytes+coalesce((SELECT (o.metadata->>'size')::numeric FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path),0);
    END IF;
  END LOOP;
  IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto maksimal 25 MB.'; END IF;
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'bapp',v_title,v_project_id,v_project_name,v_site,v_unit,v_equipment,v_date::text,v_work_types::text,trim(p_data->>'initialCondition'),v_activities::text,v_materials::text,v_inspections::text,trim(p_data->>'conclusion'),v_status,left(coalesce(p_data->>'statusNote',''),2000),v_user.legacy_user_id,v_user.username,v_user.full_name,left(coalesce(p_data->>'approverName',''),160),v_now,v_now,'');
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',coalesce(nullif(v_file->>'photoDate',''),v_date::text),left(coalesce(v_file->>'caption',''),500),v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat BAPP '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','BAPP berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_work_permit_form(p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_data jsonb; v_schedules jsonb; v_team jsonb; v_file jsonb;
  v_id text:=gen_random_uuid()::text; v_now text:=now()::text; v_date date; v_prefix text; v_form_no text;
  v_title text; v_project_id text; v_project_name text:=''; v_site text; v_index integer; v_path text; v_file_id text; v_mime text; v_stage_size bigint;
  v_count integer; v_evidence_count integer; v_total_bytes numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() THEN RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501'; END IF;
  v_data:=coalesce(p_data->'formData','{}'::jsonb); v_title:=trim(coalesce(p_data->>'title',''));
  IF v_title='' OR length(v_title)>300 OR coalesce(p_data->>'letterDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Perihal dan tanggal surat wajib diisi.'; END IF;
  BEGIN v_date:=(p_data->>'letterDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal surat tidak valid.'; END;
  IF length(coalesce(p_data->>'formNo',''))>100 OR length(coalesce(v_data->>'recipient','')) NOT BETWEEN 1 AND 300 OR length(coalesce(v_data->>'openingText','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(v_data->>'closingText','')) NOT BETWEEN 1 AND 3000 OR length(coalesce(v_data->>'signerName','')) NOT BETWEEN 1 AND 160 OR length(coalesce(v_data->>'signerTitle','')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Lengkapi penerima, redaksi pembuka/penutup, serta penandatangan.'; END IF;
  IF length(coalesce(v_data->>'referenceNo',''))>120 OR length(coalesce(v_data->>'referenceSubject',''))>300 OR (coalesce(v_data->>'referenceDate','')<>'' AND coalesce(v_data->>'referenceDate','') !~ '^\d{4}-\d{2}-\d{2}$') THEN RAISE EXCEPTION 'Data surat rujukan tidak valid.'; END IF;
  v_schedules:=coalesce(v_data->'schedules','[]'::jsonb); v_team:=coalesce(v_data->'team','[]'::jsonb);
  IF jsonb_typeof(v_schedules) IS DISTINCT FROM 'array' OR jsonb_array_length(v_schedules)<1 OR jsonb_array_length(v_schedules)>20 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 20 jadwal lokasi pekerjaan.'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_schedules) x(value) WHERE length(coalesce(value->>'location','')) NOT BETWEEN 1 AND 160 OR length(coalesce(value->>'region','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'province','')) NOT BETWEEN 1 AND 100 OR length(coalesce(value->>'tankNo','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'activity','')) NOT BETWEEN 1 AND 300 OR coalesce(value->>'startDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR coalesce(value->>'endDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR (value->>'startDate')>(value->>'endDate')) THEN RAISE EXCEPTION 'Lengkapi detail lokasi, tangki, aktivitas dan rentang tanggal setiap jadwal.'; END IF;
  IF jsonb_typeof(v_team) IS DISTINCT FROM 'array' OR jsonb_array_length(v_team)<2 OR jsonb_array_length(v_team)>10 THEN RAISE EXCEPTION 'Surat harus mencantumkan koordinator dan 1 sampai 9 anggota.'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_team) WITH ORDINALITY x(value,ord) WHERE length(coalesce(value->>'name','')) NOT BETWEEN 1 AND 160 OR coalesce(value->>'nik','') !~ '^\d{16}$' OR length(coalesce(value->>'phone','')) NOT BETWEEN 1 AND 30 OR length(coalesce(value->>'role','')) NOT BETWEEN 1 AND 120 OR (ord=1 AND position('koordinator' IN lower(value->>'role'))=0)) THEN RAISE EXCEPTION 'Lengkapi nama, NIK 16 digit, telepon dan fungsi; anggota pertama harus koordinator.'; END IF;
  IF jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' OR jsonb_array_length(p_evidence)<>jsonb_array_length(v_team) THEN RAISE EXCEPTION 'Foto identitas wajib dilampirkan untuk setiap anggota.'; END IF;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id; IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF; END IF;
  v_prefix:='SIK-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  v_form_no:=trim(coalesce(p_data->>'formNo',''));
  IF v_form_no='' THEN SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor surat sudah digunakan.'; END IF;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    BEGIN v_index:=(v_file->>'memberIndex')::integer; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Urutan identitas tim tidak valid.'; END;
    IF v_index<0 OR v_index>=jsonb_array_length(v_team) OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_evidence) x(value) WHERE (x.value->>'memberIndex')::integer=v_index AND x.value<>v_file) THEN RAISE EXCEPTION 'Lampiran identitas tim tidak cocok.'; END IF;
    v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR length(coalesce(v_file->>'fileName',''))=0 THEN RAISE EXCEPTION 'Lampiran identitas tidak valid.'; END IF;
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),left(v_file->>'fileName',200),v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto identitas Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_stage_size;
    ELSE
      v_path:=replace(v_file_id,'storage:','');
      IF v_path !~ '^field-forms/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]{1,140}$' OR v_path ~ '\.\.' THEN RAISE EXCEPTION 'Lampiran identitas tidak valid.'; END IF;
      IF NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path) THEN RAISE EXCEPTION 'Unggahan foto identitas belum selesai.'; END IF;
      v_total_bytes:=v_total_bytes+coalesce((SELECT (o.metadata->>'size')::numeric FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path),0);
    END IF;
  END LOOP;
  SELECT count(DISTINCT (value->>'memberIndex')::integer)::integer INTO v_evidence_count FROM jsonb_array_elements(p_evidence);
  IF v_evidence_count<>jsonb_array_length(v_team) OR v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Pastikan foto identitas setiap anggota tersedia; total berkas maksimal 25 MB.'; END IF;
  v_site:=left((SELECT string_agg(value->>'location',', ') FROM jsonb_array_elements(v_schedules)),200);
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'work-permit',v_title,v_project_id,v_project_name,v_site,'','INTANK',v_date::text,'[]',trim(v_data->>'openingText'),v_schedules::text,'[]','[]',trim(v_data->>'closingText'),'submitted',CASE WHEN coalesce(v_data->>'referenceNo','')<>'' THEN 'Rujukan: '||v_data->>'referenceNo' ELSE '' END,v_user.legacy_user_id,v_user.username,v_user.full_name,trim(v_data->>'signerName'),v_now,v_now,jsonb_build_object('recipient',v_data->>'recipient','referenceNo',coalesce(v_data->>'referenceNo',''),'referenceDate',coalesce(v_data->>'referenceDate',''),'referenceSubject',coalesce(v_data->>'referenceSubject',''),'openingText',v_data->>'openingText','closingText',v_data->>'closingText','signerName',v_data->>'signerName','signerTitle',v_data->>'signerTitle','schedules',v_schedules,'team',v_team)::text);
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_index:=(v_file->>'memberIndex')::integer;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',v_date::text,'IDENTITY:'||v_index,v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Izin Kerja '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Izin Kerja berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_workflow_document(p_id text,p_data jsonb,p_file jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project projectflow_import."Projects"%ROWTYPE;
  v_existing projectflow_import."Documents"%ROWTYPE; v_owner public.projectflow_app_users%ROWTYPE;
  v_id text:=coalesce(nullif(p_id,''),gen_random_uuid()::text); v_now text:=now()::text;
  v_category text:=coalesce(nullif(p_data->>'category',''),'technical'); v_status text:=coalesce(nullif(p_data->>'status',''),'draft');
  v_title text:=left(trim(coalesce(p_data->>'title','')),200); v_revision text:=left(trim(coalesce(p_data->>'revision','')),80);
  v_file_id text; v_file_name text; v_mime text; v_path text; v_size numeric; v_stage_size bigint;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengelola dokumen.' USING ERRCODE='42501'; END IF;
  IF v_title='' OR v_revision='' THEN RAISE EXCEPTION 'Nama dokumen dan revisi wajib diisi.'; END IF;
  IF v_category NOT IN ('contract','technical','testing','handover','sop') THEN RAISE EXCEPTION 'Kategori dokumen tidak valid.'; END IF;
  IF v_status NOT IN ('draft','review','approved','obsolete') THEN RAISE EXCEPTION 'Status dokumen tidak valid.'; END IF;
  SELECT * INTO v_owner FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'owner',''))) AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Pemilik dokumen harus pengguna aktif.'; END IF;

  IF coalesce(p_id,'')<>'' THEN
    SELECT * INTO v_existing FROM projectflow_import."Documents" WHERE "id"=p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Dokumen tidak ditemukan.'; END IF;
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_existing."projectId";
    IF NOT FOUND OR NOT public.projectflow_can_manage_project_document('project-documents/'||v_existing."projectId"||'/placeholder') THEN RAISE EXCEPTION 'Proyek dokumen tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    IF coalesce(p_data->>'projectId',v_existing."projectId")<>v_existing."projectId" THEN RAISE EXCEPTION 'Proyek dokumen tidak dapat dipindahkan.'; END IF;
  ELSE
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_data->>'projectId';
    IF NOT FOUND OR NOT public.projectflow_can_manage_project_document('project-documents/'||coalesce(v_project."id",'')||'/placeholder') THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    IF p_file IS NULL THEN RAISE EXCEPTION 'Unggah file atau ambil foto untuk membuat dokumen.'; END IF;
  END IF;

  IF p_file IS NOT NULL THEN
    v_file_id:=coalesce(p_file->>'fileId',''); v_file_name:=left(coalesce(p_file->>'fileName',p_file->>'name',''),180);
    v_mime:=lower(split_part(coalesce(p_file->>'mimeType','application/octet-stream'),';',1));
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'project-document',v_project."id",v_file_name,v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'File dokumen Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    ELSE
      IF v_file_id !~ '^storage:project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR v_file_id ~ '\.\.' THEN RAISE EXCEPTION 'File dokumen tidak valid.'; END IF;
      v_path:=substr(v_file_id,9);
      IF split_part(v_path,'/',2)<>v_project."id" OR NOT public.projectflow_can_manage_project_document(v_path) THEN RAISE EXCEPTION 'Akses unggah dokumen ditolak.' USING ERRCODE='42501'; END IF;
      SELECT CASE WHEN o.metadata->>'size' ~ '^[0-9]+$' THEN (o.metadata->>'size')::numeric ELSE 0 END INTO v_size FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path;
      IF NOT FOUND OR coalesce(v_size,0)<=0 OR v_size>10485760 THEN RAISE EXCEPTION 'File belum terunggah atau ukuran melebihi 10 MB.'; END IF;
    END IF;
    IF v_mime NOT IN ('application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation','text/plain','text/csv') AND v_mime NOT LIKE 'image/%' THEN RAISE EXCEPTION 'Format file tidak didukung.'; END IF;
  END IF;

  IF coalesce(p_id,'')<>'' THEN
    UPDATE projectflow_import."Documents" SET "category"=v_category,"title"=v_title,"revision"=v_revision,"owner"=v_owner.username,"status"=v_status,"updatedBy"=v_user.legacy_user_id,"updatedAt"=v_now,
      "fileId"=CASE WHEN p_file IS NULL THEN "fileId" ELSE v_file_id END,
      "fileName"=CASE WHEN p_file IS NULL THEN "fileName" ELSE v_file_name END,
      "mimeType"=CASE WHEN p_file IS NULL THEN "mimeType" ELSE v_mime END,
      "fileUrl"=CASE WHEN p_file IS NULL THEN "fileUrl" ELSE '' END
    WHERE "id"=p_id;
  ELSE
    INSERT INTO projectflow_import."Documents" ("id","projectId","category","title","revision","fileId","fileName","mimeType","fileUrl","owner","status","createdBy","updatedBy","updatedAt","createdAt")
    VALUES(v_id,v_project."id",v_category,v_title,v_revision,v_file_id,v_file_name,v_mime,'',v_owner.username,v_status,v_user.legacy_user_id,v_user.legacy_user_id,v_now,v_now);
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN coalesce(p_id,'')='' THEN 'create' ELSE 'update' END,'documents',v_id,CASE WHEN coalesce(p_id,'')='' THEN 'Mengunggah dokumen proyek' ELSE 'Memperbarui dokumen proyek' END,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Dokumen berhasil disimpan.');
END;
$$;

COMMIT;
