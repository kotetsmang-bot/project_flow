-- 35_fix_submit_task_progress_record.sql
-- Fix: ERROR record "v_subtask" is not assigned yet (SQLSTATE 55000)
-- When a non-manager PIC submits progress on a Task (targetType = 'task'),
-- PostgreSQL binds v_subtask."progress" inside the SQL CASE WHEN expression
-- even though the 'task' branch is taken. Split into PL/pgSQL IF branches
-- and guard numeric parsing safely.

CREATE OR REPLACE FUNCTION public.projectflow_submit_task_progress(p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,v_target_id) OR lower(coalesce(v_task."status",''))='done' OR NOT public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo") THEN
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
      OR NOT public.projectflow_user_is_assignee(v_user.username,v_subtask."assignedUsernames",v_subtask."assignedTo") THEN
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
  IF v_route='manager_self' THEN
    IF v_target_type='task' THEN
      v_effective:=v_progress;
    ELSE
      SELECT CASE WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN s."progress"::numeric ELSE 0 END
        INTO v_effective
      FROM projectflow_import."Subtasks" s WHERE s."id"=v_target_id;
      v_effective:=coalesce(v_effective,0);
    END IF;
  ELSE
    IF v_target_type='task' THEN
      v_effective:=CASE WHEN coalesce(v_task."progress",'') ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN v_task."progress"::numeric ELSE 0 END;
    ELSE
      v_effective:=CASE WHEN coalesce(v_subtask."progress",'') ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN v_subtask."progress"::numeric ELSE 0 END;
    END IF;
  END IF;
  RETURN jsonb_build_object('success',true,'message',CASE WHEN v_route='manager_self' THEN 'Bukti terkirim. Progres Manager langsung disetujui.' WHEN v_route='supervisor_manager' THEN 'Bukti terkirim dan menunggu persetujuan Manager proyek.' ELSE 'Pengajuan progres dan bukti terkirim untuk konfirmasi Penanggung Jawab/Supervisor.' END,
    'update',jsonb_build_object('id',v_update_id,'taskId',v_task."id",'targetType',v_target_type,'targetId',v_target_id,'targetTitle',v_target_title,'progress',v_progress,'note',v_note,'workDate',v_work_date,'resultSummary',v_result,'issuesAndResolution',v_issues,'nextPlan',v_next,'submittedBy',v_user.legacy_user_id,'submittedByUsername',v_user.username,'coordinatorUsername',v_coordinator,'supervisorUsername',v_supervisor,'supersedesUpdateId',v_supersedes,'createdAt',v_now,'state',CASE WHEN v_route='manager_self' THEN 'approved' ELSE 'pending' END,'evidence',v_evidence),
    'effectiveProgress',v_effective,'task',to_jsonb(v_task),'projectId',v_task."projectId",'projectProgress',coalesce(v_project_progress,0));
END;
$function$;
