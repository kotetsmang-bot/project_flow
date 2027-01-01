-- ProjectFlow backend release bundle.
-- Run only after the imported projectflow_import snapshot has completed.
-- This file does not delete or re-import business data.
-- Recovery bundle after SQL 03, 02, and 04-12 succeeded.
-- Run only when the previous bundle stopped inside 13_weekly_reports_api.sql.
-- Order: API 13-19.


-- ===== BEGIN SOURCE: 13_weekly_reports_api.sql =====
-- Laporan mingguan: snapshot pekerjaan, akses per proyek, dan simpan draft/kirim.
-- Jalankan setelah 12_material_actions_api.sql.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_weekly_reports_owner_period_idx
  ON projectflow_import."WeeklyReports" ("reporterId", "projectId", "reportWeekStart" DESC);
CREATE INDEX IF NOT EXISTS projectflow_weekly_reports_project_period_idx
  ON projectflow_import."WeeklyReports" ("projectId", "reportWeekStart" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_weekly_work_items(
  p_project_id text,p_user public.projectflow_app_users,p_can_review boolean,p_can_view_manager_assignments boolean
) RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  WITH work_items AS (
    SELECT
      jsonb_build_object('targetType','task','id',t."id",'title',coalesce(nullif(t."title",''),'Task'),'parentTitle','',
        'assignee',coalesce(u.full_name,''),'startDate',coalesce(t."startDate",''),'dueDate',coalesce(t."dueDate",''),
        'status',coalesce(nullif(t."status",''),'todo'),'progress',CASE WHEN lower(t."status")='done' THEN 100
          WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t."progress"::numeric) ELSE 0 END) AS item,
      CASE WHEN lower(t."status")='done' THEN 1 ELSE 0 END AS done_rank,coalesce(nullif(t."dueDate",''),'9999-12-31') AS due_sort
    FROM projectflow_import."Tasks" t
    LEFT JOIN public.projectflow_app_users u ON lower(u.username)=lower(t."assignedTo")
    WHERE t."projectId"=p_project_id
      AND (p_can_review OR lower(t."assignedTo")=lower((p_user).username))
      AND (p_can_view_manager_assignments OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user WHERE lower(manager_user.username)=lower(t."assignedTo")
          AND 'project_manager'=ANY(public.projectflow_role_list(manager_user.role,manager_user.additional_roles))))
    UNION ALL
    SELECT
      jsonb_build_object('targetType','subtask','id',s."id",'title',coalesce(nullif(s."text",''),'Subtask'),'parentTitle',coalesce(t."title",'Task'),
        'assignee',coalesce(u.full_name,''),'startDate',coalesce(s."startDate",''),'dueDate',coalesce(s."dueDate",''),
        'weight',CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END,
        'status',CASE WHEN lower(s."isCompleted")='true' THEN 'done' WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' AND s."progress"::numeric>0 THEN 'in-progress' ELSE 'todo' END,
        'progress',CASE WHEN lower(s."isCompleted")='true' THEN 100 WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,s."progress"::numeric) ELSE 0 END) AS item,
      CASE WHEN lower(s."isCompleted")='true' THEN 1 ELSE 0 END AS done_rank,coalesce(nullif(s."dueDate",''),'9999-12-31') AS due_sort
    FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" AND t."projectId"=p_project_id
    LEFT JOIN public.projectflow_app_users u ON lower(u.username)=lower(s."assignedTo")
    WHERE (p_can_review OR lower(s."assignedTo")=lower((p_user).username))
      AND (p_can_view_manager_assignments OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user WHERE lower(manager_user.username)=lower(s."assignedTo")
          AND 'project_manager'=ANY(public.projectflow_role_list(manager_user.role,manager_user.additional_roles))))
      AND (p_can_view_manager_assignments OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user WHERE lower(manager_user.username)=lower(t."assignedTo")
          AND 'project_manager'=ANY(public.projectflow_role_list(manager_user.role,manager_user.additional_roles))))
  )
  SELECT coalesce(jsonb_agg(item ORDER BY done_rank,due_sort),'[]'::jsonb) FROM work_items
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_weekly_report_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_can_review boolean; v_can_view_manager_assignments boolean;
  v_projects jsonb:='[]'::jsonb; v_reports jsonb:='[]'::jsonb; v_project record; v_report record; v_items jsonb; v_snapshot jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Menu laporan belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_can_review:=v_roles && ARRAY['admin','director','project_manager','supervisor','coordinator'];
  v_can_view_manager_assignments:=v_roles && ARRAY['admin','director','project_manager'];
  FOR v_project IN SELECT p.* FROM projectflow_import."Projects" p
    WHERE public.projectflow_material_can_access_project(v_user,p."id") OR v_roles && ARRAY['supervisor','warehouse'] ORDER BY p."name" LOOP
    v_items:=public.projectflow_weekly_work_items(v_project."id",v_user,v_can_review,v_can_view_manager_assignments);
    v_projects:=v_projects||jsonb_build_array(jsonb_build_object('id',v_project."id",'name',coalesce(nullif(v_project."name",''),'Project'),
      'status',coalesce(v_project."status",''),'startDate',coalesce(v_project."startDate",''),'endDate',coalesce(v_project."endDate",''),
      'progress',CASE WHEN v_project."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_project."progress"::numeric) ELSE 0 END,
      'manager',coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."manager") LIMIT 1),''),
      'supervisor',coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."supervisor") LIMIT 1),''),'workItems',v_items));
  END LOOP;
  FOR v_report IN
    SELECT r.* FROM projectflow_import."WeeklyReports" r
    WHERE r."reporterId"=v_user.legacy_user_id OR (v_can_review AND public.projectflow_material_can_access_project(v_user,r."projectId")
      AND (v_can_view_manager_assignments OR NOT EXISTS (SELECT 1 FROM public.projectflow_app_users manager_user
        WHERE lower(manager_user.username)=lower(r."reporterUsername") AND 'project_manager'=ANY(public.projectflow_role_list(manager_user.role,manager_user.additional_roles)))))
    ORDER BY r."reportWeekStart" DESC,r."updatedAt" DESC
  LOOP
    BEGIN v_snapshot:=coalesce(nullif(v_report."workItemsSnapshot",'')::jsonb,'[]'::jsonb); EXCEPTION WHEN OTHERS THEN v_snapshot:='[]'::jsonb; END;
    v_reports:=v_reports||jsonb_build_array(jsonb_build_object('id',v_report."id",'reportWeekStart',v_report."reportWeekStart",'reportWeekEnd',v_report."reportWeekEnd",
      'projectId',v_report."projectId",'projectName',v_report."projectName",'projectManagerSnapshot',v_report."projectManagerSnapshot",
      'projectSupervisorSnapshot',v_report."projectSupervisorSnapshot",'projectStatusSnapshot',v_report."projectStatusSnapshot",
      'projectProgressSnapshot',coalesce(nullif(v_report."projectProgressSnapshot",'')::numeric,0),'projectStartDateSnapshot',v_report."projectStartDateSnapshot",
      'projectEndDateSnapshot',v_report."projectEndDateSnapshot",'reporterName',v_report."reporterName",'completedThisWeek',v_report."completedThisWeek",
      'blockers',v_report."blockers",'evaluationNeeds',v_report."evaluationNeeds",'changesAndTroubleshooting',v_report."changesAndTroubleshooting",
      'nextWeekPlan',v_report."nextWeekPlan",'status',v_report."status",'submittedAt',v_report."submittedAt",'updatedAt',v_report."updatedAt",
      'canEdit',v_report."reporterId"=v_user.legacy_user_id,'workItems',v_snapshot));
  END LOOP;
  RETURN jsonb_build_object('actor',jsonb_build_object('id',v_user.legacy_user_id,'username',v_user.username,'fullName',v_user.full_name),
    'canReview',v_can_review,'projects',v_projects,'reports',v_reports);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_weekly_report(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_existing record; v_previous record;
  v_week_start text; v_week_end text; v_prior_start text; v_status text; v_now text; v_can_review boolean; v_can_view_manager_assignments boolean;
  v_items jsonb; v_previous_items jsonb; v_item jsonb; v_prior_item jsonb; v_report_id text; v_values text[];
  v_completed text; v_blockers text; v_evaluation text; v_changes text; v_next text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Menu laporan belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_can_review:=v_roles && ARRAY['admin','director','project_manager','supervisor','coordinator'];
  v_can_view_manager_assignments:=v_roles && ARRAY['admin','director','project_manager'];
  v_week_start:=coalesce(p_data->>'reportWeekStart','');
  IF v_week_start !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Pilih tanggal Senin untuk awal periode laporan.'; END IF;
  BEGIN v_week_end:=(v_week_start::date+4)::text; v_prior_start:=(v_week_start::date-7)::text;
  EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Tanggal awal periode laporan tidak valid.'; END;
  IF extract(isodow FROM v_week_start::date)<>1 THEN RAISE EXCEPTION 'Periode laporan harus dimulai pada hari Senin.'; END IF;
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=coalesce(p_data->>'projectId','')
    AND (public.projectflow_material_can_access_project(v_user,p."id") OR v_roles && ARRAY['supervisor','warehouse']);
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses untuk membuat laporan.' USING ERRCODE='42501'; END IF;
  v_completed:=trim(coalesce(p_data->>'completedThisWeek','')); v_blockers:=trim(coalesce(p_data->>'blockers',''));
  v_evaluation:=trim(coalesce(p_data->>'evaluationNeeds','')); v_changes:=trim(coalesce(p_data->>'changesAndTroubleshooting','')); v_next:=trim(coalesce(p_data->>'nextWeekPlan',''));
  IF length(v_completed)>8000 OR length(v_blockers)>8000 OR length(v_evaluation)>8000 OR length(v_changes)>8000 OR length(v_next)>8000 THEN RAISE EXCEPTION 'Setiap bagian laporan maksimal 8.000 karakter.'; END IF;
  v_status:=CASE WHEN p_data->>'status'='draft' THEN 'draft' ELSE 'submitted' END;
  IF v_status='submitted' AND (v_completed='' OR v_next='') THEN RAISE EXCEPTION 'Isi pekerjaan yang sudah dilakukan dan rencana minggu depan sebelum mengirim laporan.'; END IF;
  v_items:=public.projectflow_weekly_work_items(v_project."id",v_user,v_can_review,v_can_view_manager_assignments);
  SELECT r.* INTO v_previous FROM projectflow_import."WeeklyReports" r WHERE r."reporterId"=v_user.legacy_user_id AND r."projectId"=v_project."id" AND r."reportWeekStart"=v_prior_start LIMIT 1;
  IF FOUND THEN BEGIN v_previous_items:=coalesce(nullif(v_previous."workItemsSnapshot",'')::jsonb,'[]'::jsonb); EXCEPTION WHEN OTHERS THEN v_previous_items:='[]'::jsonb; END;
  ELSE v_previous_items:='[]'::jsonb; END IF;
  v_values:=ARRAY[]::text[];
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) LOOP
    SELECT value INTO v_prior_item FROM jsonb_array_elements(v_previous_items) AS old(value) WHERE old.value->>'id'=v_item->>'id' LIMIT 1;
    IF FOUND THEN
      v_item:=v_item||jsonb_build_object('previousProgress',coalesce(nullif(v_prior_item->>'progress','')::numeric,0),
        'weeklyProgressDelta',coalesce(nullif(v_item->>'progress','')::numeric,0)-coalesce(nullif(v_prior_item->>'progress','')::numeric,0));
    END IF;
    v_values:=array_append(v_values,v_item::text);
  END LOOP;
  SELECT coalesce(jsonb_agg(value::jsonb ORDER BY ord),'[]'::jsonb) INTO v_items FROM unnest(v_values) WITH ORDINALITY AS items(value,ord);
  PERFORM pg_advisory_xact_lock(hashtext(v_user.legacy_user_id),hashtext(v_project."id"||'|'||v_week_start));
  SELECT r.* INTO v_existing FROM projectflow_import."WeeklyReports" r WHERE r."reporterId"=v_user.legacy_user_id AND r."projectId"=v_project."id" AND r."reportWeekStart"=v_week_start FOR UPDATE;
  v_now:=now()::text; v_report_id:=coalesce(v_existing."id",gen_random_uuid()::text);
  IF v_status='submitted' THEN
    INSERT INTO projectflow_import."WeeklyReports" ("id","reportWeekStart","reportWeekEnd","projectId","projectName","projectManagerSnapshot","projectSupervisorSnapshot",
      "projectStatusSnapshot","projectProgressSnapshot","projectStartDateSnapshot","projectEndDateSnapshot","reporterId","reporterUsername","reporterName","reporterRole",
      "workItemsSnapshot","completedThisWeek","blockers","evaluationNeeds","changesAndTroubleshooting","nextWeekPlan","status","submittedAt","updatedAt")
    VALUES (v_report_id,v_week_start,v_week_end,v_project."id",coalesce(v_project."name",''),
      coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."manager") LIMIT 1),''),
      coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."supervisor") LIMIT 1),''),v_project."status",
      CASE WHEN v_project."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_project."progress"::numeric)::text ELSE '0' END,v_project."startDate",v_project."endDate",v_user.legacy_user_id,v_user.username,v_user.full_name,v_user.role,
      v_items::text,v_completed,v_blockers,v_evaluation,v_changes,v_next,v_status,coalesce(v_existing."submittedAt",v_now),v_now)
    ON CONFLICT ("id") DO UPDATE SET "reportWeekEnd"=EXCLUDED."reportWeekEnd","projectName"=EXCLUDED."projectName",
      "projectManagerSnapshot"=EXCLUDED."projectManagerSnapshot","projectSupervisorSnapshot"=EXCLUDED."projectSupervisorSnapshot",
      "projectStatusSnapshot"=EXCLUDED."projectStatusSnapshot","projectProgressSnapshot"=EXCLUDED."projectProgressSnapshot",
      "projectStartDateSnapshot"=EXCLUDED."projectStartDateSnapshot","projectEndDateSnapshot"=EXCLUDED."projectEndDateSnapshot",
      "workItemsSnapshot"=EXCLUDED."workItemsSnapshot","completedThisWeek"=EXCLUDED."completedThisWeek","blockers"=EXCLUDED."blockers",
      "evaluationNeeds"=EXCLUDED."evaluationNeeds","changesAndTroubleshooting"=EXCLUDED."changesAndTroubleshooting","nextWeekPlan"=EXCLUDED."nextWeekPlan",
      "status"=EXCLUDED."status","submittedAt"=coalesce(nullif(v_existing."submittedAt",''),EXCLUDED."submittedAt"),"updatedAt"=EXCLUDED."updatedAt";
  ELSE
    INSERT INTO projectflow_import."WeeklyReports" ("id","reportWeekStart","reportWeekEnd","projectId","projectName","projectManagerSnapshot","projectSupervisorSnapshot",
      "projectStatusSnapshot","projectProgressSnapshot","projectStartDateSnapshot","projectEndDateSnapshot","reporterId","reporterUsername","reporterName","reporterRole",
      "workItemsSnapshot","completedThisWeek","blockers","evaluationNeeds","changesAndTroubleshooting","nextWeekPlan","status","submittedAt","updatedAt")
    VALUES (v_report_id,v_week_start,v_week_end,v_project."id",coalesce(v_project."name",''),
      coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."manager") LIMIT 1),''),
      coalesce((SELECT full_name FROM public.projectflow_app_users WHERE lower(username)=lower(v_project."supervisor") LIMIT 1),''),v_project."status",
      CASE WHEN v_project."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_project."progress"::numeric)::text ELSE '0' END,v_project."startDate",v_project."endDate",v_user.legacy_user_id,v_user.username,v_user.full_name,v_user.role,
      v_items::text,v_completed,v_blockers,v_evaluation,v_changes,v_next,v_status,coalesce(v_existing."submittedAt",''),v_now)
    ON CONFLICT ("id") DO UPDATE SET "reportWeekEnd"=EXCLUDED."reportWeekEnd","projectName"=EXCLUDED."projectName",
      "projectManagerSnapshot"=EXCLUDED."projectManagerSnapshot","projectSupervisorSnapshot"=EXCLUDED."projectSupervisorSnapshot",
      "projectStatusSnapshot"=EXCLUDED."projectStatusSnapshot","projectProgressSnapshot"=EXCLUDED."projectProgressSnapshot",
      "projectStartDateSnapshot"=EXCLUDED."projectStartDateSnapshot","projectEndDateSnapshot"=EXCLUDED."projectEndDateSnapshot",
      "workItemsSnapshot"=EXCLUDED."workItemsSnapshot","completedThisWeek"=EXCLUDED."completedThisWeek","blockers"=EXCLUDED."blockers",
      "evaluationNeeds"=EXCLUDED."evaluationNeeds","changesAndTroubleshooting"=EXCLUDED."changesAndTroubleshooting","nextWeekPlan"=EXCLUDED."nextWeekPlan",
      "status"=EXCLUDED."status","updatedAt"=EXCLUDED."updatedAt";
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN v_existing."id" IS NULL THEN 'create' ELSE 'update' END,'weekly_report',v_report_id,
    'Menyimpan laporan mingguan untuk '||coalesce(v_project."name",'Project')||' ('||v_week_start||').',v_now);
  RETURN jsonb_build_object('success',true,'id',v_report_id,'status',v_status,'message',CASE WHEN v_status='draft' THEN 'Draft laporan mingguan tersimpan.' ELSE 'Laporan mingguan berhasil dikirim.' END);
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_weekly_work_items(text,public.projectflow_app_users,boolean,boolean) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_weekly_report_data(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_weekly_report(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_weekly_report_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_weekly_report(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 13_weekly_reports_api.sql =====


-- ===== BEGIN SOURCE: 14_task_work_reports_api.sql =====
-- API laporan pekerjaan, kop, template, dan logo.
-- Jalankan setelah 13_weekly_reports_api.sql.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_work_reports_task_created_idx
  ON projectflow_import."TaskWorkReports" ("taskId", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_work_reports_reporter_date_idx
  ON projectflow_import."TaskWorkReports" ("reporterId", "reportDate" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_work_report_safe_jsonb(p_value text,p_fallback jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
BEGIN
  IF coalesce(trim(p_value),'')='' THEN RETURN p_fallback; END IF;
  RETURN p_value::jsonb;
EXCEPTION WHEN others THEN RETURN p_fallback;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_work_report_template_snapshot(p_template jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_template jsonb:=coalesce(p_template,'{}'::jsonb); v_color text;
BEGIN
  v_color:=coalesce(nullif(v_template->>'accentColor',''),'#0891b2');
  IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN v_color:='#0891b2'; END IF;
  RETURN jsonb_build_object(
    'id',coalesce(nullif(v_template->>'id',''),'default-standard'),
    'name',coalesce(nullif(v_template->>'name',''),'Standar Laporan Pekerjaan'),
    'headerLayout',CASE WHEN v_template->>'headerLayout' IN ('left','center','right') THEN v_template->>'headerLayout' ELSE 'left' END,
    'pageOrientation',CASE WHEN v_template->>'pageOrientation'='landscape' THEN 'landscape' ELSE 'portrait' END,
    'accentColor',v_color,
    'introHeading',coalesce(nullif(v_template->>'introHeading',''),'PENDAHULUAN'),
    'workHeading',coalesce(nullif(v_template->>'workHeading',''),'URAIAN PEKERJAAN DAN BUKTI'),
    'closingHeading',coalesce(nullif(v_template->>'closingHeading',''),'PENUTUP'),
    'picSignatureLabel',coalesce(nullif(v_template->>'picSignatureLabel',''),'PIC'),
    'responsibleSignatureLabel',coalesce(nullif(v_template->>'responsibleSignatureLabel',''),'Penanggung Jawab')
  );
END;
$$;

-- Mengembalikan hanya bukti completion terbaru yang sudah disetujui. Data Drive
-- legacy tetap disertakan sebagai metadata; file lama perlu dipindah ke Storage.
CREATE OR REPLACE FUNCTION public.projectflow_work_report_completion_evidence(
  p_task_id text,p_target_type text,p_target_id text
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_update record; v_files jsonb; v_legacy record; v_found boolean:=false;
BEGIN
  SELECT u.* INTO v_update FROM projectflow_import."TaskProgressUpdates" u
  WHERE u."taskId"=p_task_id AND u."targetType"=p_target_type AND u."targetId"=p_target_id
  ORDER BY u."createdAt" DESC,u."id" DESC LIMIT 1;
  v_found:=FOUND;
  IF v_found THEN
    IF (CASE WHEN v_update."requestedProgress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_update."requestedProgress"::numeric) ELSE 0 END)<100
       OR public.projectflow_task_progress_state(v_update."id")->>'state'<>'approved' THEN RETURN NULL; END IF;
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'fileId',coalesce(e."fileId",''),'fileName',coalesce(nullif(e."fileName",''),'Bukti pekerjaan'),
      'mimeType',coalesce(e."mimeType",''),'fileUrl',coalesce(e."fileUrl",''),
      'previewUrl',coalesce(e."previewUrl",''),'caption',coalesce(e."caption",'')
    ) ORDER BY e."createdAt",e."id"),'[]'::jsonb) INTO v_files
    FROM projectflow_import."TaskProgressEvidence" e WHERE e."updateId"=v_update."id";
    IF jsonb_array_length(v_files)=0 THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate',coalesce(v_update."workDate",''),
      'workDescription',coalesce(nullif(v_update."resultSummary",''),nullif(v_update."note",''),''),
      'issuesAndResolution',coalesce(v_update."issuesAndResolution",''),'evidence',v_files);
  END IF;

  IF p_target_type='task' THEN
    SELECT t.* INTO v_legacy FROM projectflow_import."Tasks" t WHERE t."id"=p_target_id AND t."id"=p_task_id;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF coalesce(v_legacy."evidenceFileId",'')='' AND coalesce(v_legacy."evidenceUrl",'')=''
       AND coalesce(v_legacy."evidenceFileUrl",'')='' AND coalesce(v_legacy."approvalEvidenceFileId",'')=''
       AND coalesce(v_legacy."approvalEvidenceUrl",'')='' AND coalesce(v_legacy."approvalEvidenceFileUrl",'')='' THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate','','workDescription',coalesce(v_legacy."completionNote",''),'issuesAndResolution','',
      'evidence',jsonb_build_array(jsonb_build_object(
        'fileId',coalesce(nullif(v_legacy."evidenceFileId",''),v_legacy."approvalEvidenceFileId",''),
        'fileName',coalesce(nullif(v_legacy."evidenceFileName",''),nullif(v_legacy."approvalEvidenceFileName",''),'Bukti pekerjaan'),
        'mimeType',coalesce(nullif(v_legacy."evidenceMimeType",''),v_legacy."approvalEvidenceMimeType",''),
        'fileUrl',coalesce(nullif(v_legacy."evidenceFileUrl",''),nullif(v_legacy."evidenceUrl",''),nullif(v_legacy."approvalEvidenceFileUrl",''),v_legacy."approvalEvidenceUrl",''),
        'previewUrl',coalesce(nullif(v_legacy."evidencePreviewUrl",''),v_legacy."approvalEvidencePreviewUrl",''),'caption','')));
  ELSIF p_target_type='subtask' THEN
    SELECT s.* INTO v_legacy FROM projectflow_import."Subtasks" s WHERE s."id"=p_target_id AND s."taskId"=p_task_id;
    IF NOT FOUND OR (coalesce(v_legacy."evidenceFileId",'')='' AND coalesce(v_legacy."evidenceUrl",'')=''
       AND coalesce(v_legacy."evidencePreviewUrl",'')='') THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate','','workDescription','','issuesAndResolution','',
      'evidence',jsonb_build_array(jsonb_build_object('fileId',coalesce(v_legacy."evidenceFileId",''),
        'fileName',coalesce(nullif(v_legacy."evidenceFileName",''),'Bukti pekerjaan'),'mimeType',coalesce(v_legacy."evidenceMimeType",''),
        'fileUrl',coalesce(v_legacy."evidenceUrl",''),'previewUrl',coalesce(v_legacy."evidencePreviewUrl",''),'caption','')));
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_snapshot(p_task_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_task record; v_project record; v_completion jsonb;
  v_items jsonb:='[]'::jsonb; v_subtask record; v_depth integer; v_responsible text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RETURN NULL; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t
  WHERE t."id"=p_task_id AND lower(trim(t."assignedTo"))=lower(v_user.username) AND lower(trim(t."status"))='done';
  IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN RETURN NULL; END IF;
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT FOUND OR NOT public.projectflow_material_can_access_project(v_user,v_project."id") THEN RETURN NULL; END IF;
  v_completion:=public.projectflow_work_report_completion_evidence(p_task_id,'task',p_task_id);
  IF v_completion IS NULL THEN RETURN NULL; END IF;
  SELECT nullif(u.full_name,'') INTO v_responsible
  FROM public.projectflow_app_users u WHERE lower(u.username)=lower(coalesce(v_task."coordinator",'')) LIMIT 1;
  IF coalesce(v_responsible,'')='' THEN
    SELECT nullif(u.full_name,'') INTO v_responsible FROM public.projectflow_app_users u
    WHERE lower(u.username)=lower(coalesce(v_project."manager",'')) LIMIT 1;
  END IF;
  IF coalesce(v_responsible,'')='' THEN
    SELECT nullif(u.full_name,'') INTO v_responsible FROM public.projectflow_app_users u
    WHERE lower(u.username)=lower(coalesce(v_project."supervisor",'')) LIMIT 1;
  END IF;
  v_items:=v_items||jsonb_build_array(jsonb_build_object(
    'id',v_task."id",'type','task','title',coalesce(nullif(v_task."title",''),'Task'),'parentTitle','',
    'assignedTo',coalesce(v_task."assignedTo",''),'assignedName',coalesce(nullif((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username)=lower(v_task."assignedTo") LIMIT 1),''),v_task."assignedTo",'—'),
    'startDate',coalesce(v_task."startDate",''),'dueDate',coalesce(v_task."dueDate",''),'workDate',coalesce(v_completion->>'workDate',''),
    'workDescription',coalesce(v_completion->>'workDescription',''),'issuesAndResolution',coalesce(v_completion->>'issuesAndResolution',''),
    'progress',100,'evidence',coalesce(v_completion->'evidence','[]'::jsonb)));

  FOR v_subtask IN
    WITH RECURSIVE tree(root_id,node_id,path) AS (
      SELECT s."id",s."id",ARRAY[s."id"]::text[] FROM projectflow_import."Subtasks" s WHERE s."taskId"=p_task_id
      UNION ALL
      SELECT tree.root_id,child."id",tree.path||child."id"
      FROM tree JOIN projectflow_import."Subtasks" child ON child."taskId"=p_task_id AND child."parentSubtaskId"=tree.node_id
      WHERE NOT child."id"=ANY(tree.path) AND cardinality(tree.path)<50
    ), complete_nodes AS (
      SELECT tree.root_id,bool_and(lower(coalesce(node."isCompleted",'false'))='true' AND
        CASE WHEN node."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,node."progress"::numeric) ELSE 0 END>=100) AS complete
      FROM tree JOIN projectflow_import."Subtasks" node ON node."id"=tree.node_id GROUP BY tree.root_id
    )
    SELECT s.*,
      coalesce(parent."text",v_task."title",'') AS report_parent_title,
      coalesce(nullif(pic.full_name,''),s."assignedTo",'Belum ditentukan') AS pic_name,
      coalesce(depths.depth,0) AS depth
    FROM projectflow_import."Subtasks" s JOIN complete_nodes ON complete_nodes.root_id=s."id" AND complete_nodes.complete
    LEFT JOIN projectflow_import."Subtasks" parent ON parent."id"=s."parentSubtaskId" AND parent."taskId"=p_task_id
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(s."assignedTo")
    LEFT JOIN LATERAL (
      WITH RECURSIVE ancestors(node_id,parent_id,depth,path) AS (
        SELECT s."id",s."parentSubtaskId",0,ARRAY[s."id"]::text[]
        UNION ALL
        SELECT parent_node."id",parent_node."parentSubtaskId",ancestors.depth+1,ancestors.path||parent_node."id"
        FROM ancestors JOIN projectflow_import."Subtasks" parent_node ON parent_node."id"=ancestors.parent_id AND parent_node."taskId"=p_task_id
        WHERE NOT parent_node."id"=ANY(ancestors.path) AND ancestors.depth<50
      ) SELECT max(depth) AS depth FROM ancestors
    ) depths ON true
    WHERE s."taskId"=p_task_id AND public.projectflow_subtask_visible_to_user(v_user,s."id")
    ORDER BY s."createdAt",s."id"
  LOOP
    v_completion:=public.projectflow_work_report_completion_evidence(p_task_id,'subtask',v_subtask."id");
    IF v_completion IS NULL THEN CONTINUE; END IF;
    v_items:=v_items||jsonb_build_array(jsonb_build_object(
      'id',v_subtask."id",'type','subtask','title',coalesce(nullif(v_subtask."text",''),'Subtask'),
      'parentTitle',v_subtask.report_parent_title,'assignedTo',coalesce(v_subtask."assignedTo",''),'assignedName',v_subtask.pic_name,
      'startDate',coalesce(v_subtask."startDate",''),'dueDate',coalesce(v_subtask."dueDate",''),'workDate',coalesce(v_completion->>'workDate',''),
      'workDescription',coalesce(v_completion->>'workDescription',''),'issuesAndResolution',coalesce(v_completion->>'issuesAndResolution',''),
      'progress',100,'depth',v_subtask.depth,'weight',CASE WHEN v_subtask."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN v_subtask."weight"::numeric ELSE 1 END,
      'evidence',coalesce(v_completion->'evidence','[]'::jsonb)));
  END LOOP;
  RETURN jsonb_build_object('projectId',v_project."id",'projectName',coalesce(v_project."name",'Project'),
    'taskId',v_task."id",'taskTitle',coalesce(v_task."title",'Task'),'startDate',coalesce(v_task."startDate",''),
    'dueDate',coalesce(v_task."dueDate",''),'progress',100,'responsibleName',coalesce(v_responsible,''),'items',v_items);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_can_manage boolean;
  v_options jsonb:='[]'::jsonb; v_reports jsonb:='[]'::jsonb; v_letterheads jsonb:='[]'::jsonb; v_templates jsonb:='[]'::jsonb;
  v_task record; v_report record; v_letterhead record; v_template record; v_snapshot jsonb; v_option jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN
    RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501';
  END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_can_manage:=v_roles && ARRAY['admin','project_manager'];
  FOR v_task IN SELECT t."id" FROM projectflow_import."Tasks" t
    WHERE lower(trim(t."assignedTo"))=lower(v_user.username) AND lower(trim(t."status"))='done'
    ORDER BY t."dueDate" DESC,t."title" LOOP
    v_option:=public.projectflow_get_task_work_report_snapshot(v_task."id");
    IF v_option IS NOT NULL THEN v_options:=v_options||jsonb_build_array(v_option); END IF;
  END LOOP;
  FOR v_report IN SELECT r.* FROM projectflow_import."TaskWorkReports" r
    LEFT JOIN projectflow_import."Tasks" t ON t."id"=r."taskId"
    WHERE r."reporterId"=v_user.legacy_user_id OR
      (t."id" IS NOT NULL AND public.projectflow_task_visible_to_user(v_user,t."id"))
    ORDER BY r."reportDate" DESC,r."createdAt" DESC LOOP
    v_reports:=v_reports||jsonb_build_array(jsonb_build_object(
      'id',v_report."id",'title',v_report."title",'reportDate',v_report."reportDate",'projectId',v_report."projectId",
      'projectName',v_report."projectName",'taskId',v_report."taskId",'taskTitle',v_report."taskTitle",
      'reporterName',v_report."reporterName",'responsibleName',v_report."responsibleName",'openingText',v_report."openingText",
      'closingText',v_report."closingText",'items',public.projectflow_work_report_safe_jsonb(v_report."itemsSnapshot",'[]'::jsonb),
      'letterheadSnapshot',public.projectflow_work_report_safe_jsonb(v_report."letterheadSnapshot",'null'::jsonb),
      'templateSnapshot',public.projectflow_work_report_template_snapshot(public.projectflow_work_report_safe_jsonb(v_report."templateSnapshot",'{}'::jsonb)),
      'createdAt',v_report."createdAt"));
  END LOOP;
  FOR v_letterhead IN SELECT l.* FROM projectflow_import."TaskWorkReportLetterheads" l ORDER BY l."name" LOOP
    v_letterheads:=v_letterheads||jsonb_build_array(to_jsonb(v_letterhead));
  END LOOP;
  FOR v_template IN SELECT t.* FROM projectflow_import."TaskWorkReportTemplates" t ORDER BY t."name" LOOP
    v_templates:=v_templates||jsonb_build_array(public.projectflow_work_report_template_snapshot(to_jsonb(v_template))||jsonb_build_object('createdBy',v_template."createdBy",'updatedAt',v_template."updatedAt"));
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"='default-standard') THEN
    v_templates:=jsonb_build_array(public.projectflow_work_report_template_snapshot(NULL))||v_templates;
  END IF;
  RETURN jsonb_build_object('actor',jsonb_build_object('id',v_user.legacy_user_id,'username',v_user.username,'fullName',coalesce(v_user.full_name,v_user.username)),
    'canManageTemplates',v_can_manage,'taskOptions',v_options,'reports',v_reports,'letterheads',v_letterheads,'templates',v_templates);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_snapshot jsonb; v_template jsonb; v_letterhead jsonb;
  v_template_row record; v_letterhead_row record; v_title text; v_report_date text; v_opening text; v_closing text; v_responsible text; v_id text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_report_date:=coalesce(p_data->>'reportDate','');
  v_opening:=trim(coalesce(p_data->>'openingText','')); v_closing:=trim(coalesce(p_data->>'closingText','')); v_responsible:=trim(coalesce(p_data->>'responsibleName',''));
  IF v_title='' OR length(v_title)>200 THEN RAISE EXCEPTION 'Judul laporan wajib diisi (maksimal 200 karakter).'; END IF;
  IF v_report_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal laporan tidak valid.'; END IF;
  BEGIN PERFORM v_report_date::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal laporan tidak valid.'; END;
  IF length(v_opening)>4000 OR length(v_closing)>4000 OR length(v_responsible)>160 THEN RAISE EXCEPTION 'Redaksi atau nama penanggung jawab terlalu panjang.'; END IF;
  IF v_opening='' OR v_closing='' OR v_responsible='' THEN RAISE EXCEPTION 'Redaksi pembukaan, penutupan, dan nama penanggung jawab wajib diisi.'; END IF;
  v_snapshot:=public.projectflow_get_task_work_report_snapshot(coalesce(p_data->>'taskId',''));
  IF v_snapshot IS NULL THEN RAISE EXCEPTION 'Task belum selesai dan disetujui beserta bukti pekerjaannya, atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  SELECT t.* INTO v_template_row FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"=coalesce(p_data->>'templateId','') LIMIT 1;
  IF coalesce(p_data->>'templateId','') NOT IN ('','default-standard') AND NOT FOUND THEN RAISE EXCEPTION 'Template laporan tidak ditemukan. Muat ulang halaman lalu pilih template yang tersedia.'; END IF;
  IF FOUND THEN v_template:=public.projectflow_work_report_template_snapshot(to_jsonb(v_template_row));
  ELSE v_template:=public.projectflow_work_report_template_snapshot(NULL); END IF;
  IF coalesce(p_data->>'letterheadId','')<>'' THEN
    SELECT l.* INTO v_letterhead_row FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=p_data->>'letterheadId' LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat tidak ditemukan. Muat ulang halaman lalu pilih kop yang tersedia.'; END IF;
    v_letterhead:=jsonb_build_object('id',v_letterhead_row."id",'name',v_letterhead_row."name",'companyName',v_letterhead_row."companyName",
      'subtitle',v_letterhead_row."subtitle",'address',v_letterhead_row."address",'contact',v_letterhead_row."contact",
      'logoFileId',v_letterhead_row."logoFileId",'logoFileName',v_letterhead_row."logoFileName",'logoMimeType',v_letterhead_row."logoMimeType");
  ELSE v_letterhead:='null'::jsonb; END IF;
  v_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."TaskWorkReports" ("id","title","reportDate","projectId","projectName","taskId","taskTitle","reporterId","reporterUsername","reporterName","responsibleName","openingText","closingText","itemsSnapshot","letterheadSnapshot","templateSnapshot","createdAt")
  VALUES (v_id,v_title,v_report_date,v_snapshot->>'projectId',v_snapshot->>'projectName',v_snapshot->>'taskId',v_snapshot->>'taskTitle',v_user.legacy_user_id,v_user.username,coalesce(v_user.full_name,v_user.username),v_responsible,v_opening,v_closing,(v_snapshot->'items')::text,v_letterhead::text,v_template::text,v_now);
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (gen_random_uuid()::text,v_user.legacy_user_id,'create','task_work_report',v_id,'Menyimpan laporan pekerjaan '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Laporan pekerjaan berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report_template(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_existing record; v_template jsonb; v_id text; v_name text; v_now text; v_is_new boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Manager yang dapat mengelola template laporan.' USING ERRCODE='42501'; END IF;
  v_name:=trim(coalesce(p_data->>'name',''));
  IF v_name='' OR length(v_name)>120 THEN RAISE EXCEPTION 'Nama template wajib diisi (maksimal 120 karakter).'; END IF;
  IF coalesce(p_data->>'headerLayout','') NOT IN ('left','center','right') OR coalesce(p_data->>'pageOrientation','') NOT IN ('portrait','landscape') THEN RAISE EXCEPTION 'Posisi kop atau orientasi halaman tidak valid.'; END IF;
  IF coalesce(p_data->>'accentColor','') !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna aksen template tidak valid.'; END IF;
  IF length(coalesce(p_data->>'introHeading',''))>100 OR length(coalesce(p_data->>'workHeading',''))>120 OR length(coalesce(p_data->>'closingHeading',''))>100 OR length(coalesce(p_data->>'picSignatureLabel',''))>80 OR length(coalesce(p_data->>'responsibleSignatureLabel',''))>100 THEN RAISE EXCEPTION 'Label template terlalu panjang.'; END IF;
  v_id:=coalesce(nullif(p_data->>'id',''),'');
  IF v_id='default-standard' THEN v_id:=''; END IF;
  IF v_id<>'' THEN
    SELECT t.* INTO v_existing FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"=v_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Template yang akan diperbarui tidak ditemukan.'; END IF;
  END IF;
  v_now:=now()::text; v_template:=public.projectflow_work_report_template_snapshot(p_data);
  v_is_new:=v_id='';
  IF v_is_new THEN v_id:=gen_random_uuid()::text;
    INSERT INTO projectflow_import."TaskWorkReportTemplates" ("id","name","headerLayout","pageOrientation","accentColor","introHeading","workHeading","closingHeading","picSignatureLabel","responsibleSignatureLabel","createdBy","createdAt","updatedAt")
    VALUES (v_id,v_name,v_template->>'headerLayout',v_template->>'pageOrientation',v_template->>'accentColor',v_template->>'introHeading',v_template->>'workHeading',v_template->>'closingHeading',v_template->>'picSignatureLabel',v_template->>'responsibleSignatureLabel',v_user.legacy_user_id,v_now,v_now);
  ELSE
    UPDATE projectflow_import."TaskWorkReportTemplates" SET "name"=v_name,"headerLayout"=v_template->>'headerLayout',"pageOrientation"=v_template->>'pageOrientation',"accentColor"=v_template->>'accentColor',"introHeading"=v_template->>'introHeading',"workHeading"=v_template->>'workHeading',"closingHeading"=v_template->>'closingHeading',"picSignatureLabel"=v_template->>'picSignatureLabel',"responsibleSignatureLabel"=v_template->>'responsibleSignatureLabel',"updatedAt"=v_now WHERE "id"=v_id;
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES (gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN v_is_new THEN 'create' ELSE 'update' END,'task_work_report_template',v_id,'Mengatur template laporan '||v_name,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Template berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_task_work_report_logo(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status='active'
    AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'reports')
    AND public.projectflow_role_list(u.role,u.additional_roles) && ARRAY['admin','project_manager']
    AND p_path LIKE 'letterheads/%' AND p_path !~ '(^|/)\.\.?(/|$)')
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_task_work_report_logo(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status='active'
    AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'reports') AND p_path LIKE 'letterheads/%')
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report_letterhead(p_data jsonb,p_file jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_existing record; v_id text; v_name text; v_company text; v_logo_id text; v_logo_name text; v_logo_mime text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Manager yang dapat mengelola kop laporan.' USING ERRCODE='42501'; END IF;
  v_name:=trim(coalesce(p_data->>'name','')); v_company:=trim(coalesce(p_data->>'companyName',''));
  IF v_name='' OR v_company='' THEN RAISE EXCEPTION 'Nama kop dan nama perusahaan wajib diisi.'; END IF;
  IF length(v_name)>120 OR length(v_company)>180 OR length(coalesce(p_data->>'subtitle',''))>180 OR length(coalesce(p_data->>'address',''))>500 OR length(coalesce(p_data->>'contact',''))>240 THEN RAISE EXCEPTION 'Informasi kop melebihi batas panjang.'; END IF;
  v_id:=coalesce(nullif(p_data->>'id',''),'');
  IF v_id<>'' THEN SELECT l.* INTO v_existing FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=v_id FOR UPDATE; IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat yang akan diperbarui tidak ditemukan.'; END IF; END IF;
  v_logo_id:=''; v_logo_name:=''; v_logo_mime:='';
  IF v_id<>'' THEN
    v_logo_id:=coalesce(v_existing."logoFileId",''); v_logo_name:=coalesce(v_existing."logoFileName",''); v_logo_mime:=coalesce(v_existing."logoMimeType",'');
  END IF;
  IF coalesce(p_file->>'fileId','')<>'' THEN
    v_logo_id:=p_file->>'fileId'; v_logo_name:=coalesce(p_file->>'fileName',''); v_logo_mime:=lower(coalesce(p_file->>'mimeType',''));
    IF v_logo_id !~ '^storage:letterheads/[A-Za-z0-9._/-]+$' OR v_logo_id ~ '\.\.' OR v_logo_mime NOT IN ('image/png','image/jpeg','image/webp','image/gif') THEN RAISE EXCEPTION 'Berkas logo tidak valid.'; END IF;
    IF NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=substr(v_logo_id,9)) THEN RAISE EXCEPTION 'Logo belum selesai terunggah.'; END IF;
  END IF;
  v_now:=now()::text;
  IF v_id='' THEN v_id:=gen_random_uuid()::text;
    INSERT INTO projectflow_import."TaskWorkReportLetterheads" ("id","name","companyName","subtitle","address","contact","logoFileId","logoFileName","logoMimeType","createdBy","createdAt","updatedAt")
    VALUES (v_id,v_name,v_company,trim(coalesce(p_data->>'subtitle','')),trim(coalesce(p_data->>'address','')),trim(coalesce(p_data->>'contact','')),v_logo_id,v_logo_name,v_logo_mime,v_user.legacy_user_id,v_now,v_now);
  ELSE
    UPDATE projectflow_import."TaskWorkReportLetterheads" SET "name"=v_name,"companyName"=v_company,"subtitle"=trim(coalesce(p_data->>'subtitle','')),"address"=trim(coalesce(p_data->>'address','')),"contact"=trim(coalesce(p_data->>'contact','')),"logoFileId"=v_logo_id,"logoFileName"=v_logo_name,"logoMimeType"=v_logo_mime,"updatedAt"=v_now WHERE "id"=v_id;
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES (gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN p_data->>'id' IS NULL OR p_data->>'id'='' THEN 'create' ELSE 'update' END,'task_work_report_letterhead',v_id,'Mengatur kop laporan '||v_name,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Kop surat berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_logo(p_letterhead_id text,p_report_id text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_report record; v_letterhead record; v_snapshot jsonb; v_file_id text; v_file_name text; v_mime text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  IF coalesce(p_report_id,'')<>'' THEN
    SELECT r.* INTO v_report FROM projectflow_import."TaskWorkReports" r LEFT JOIN projectflow_import."Tasks" t ON t."id"=r."taskId"
    WHERE r."id"=p_report_id AND (r."reporterId"=v_user.legacy_user_id OR (t."id" IS NOT NULL AND public.projectflow_task_visible_to_user(v_user,t."id")));
    IF NOT FOUND THEN RAISE EXCEPTION 'Laporan tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    v_snapshot:=public.projectflow_work_report_safe_jsonb(v_report."letterheadSnapshot",'null'::jsonb);
    IF v_snapshot='null'::jsonb OR v_snapshot->>'id' IS DISTINCT FROM p_letterhead_id THEN RAISE EXCEPTION 'Logo tidak cocok dengan kop laporan ini.' USING ERRCODE='42501'; END IF;
    v_file_id:=coalesce(v_snapshot->>'logoFileId',''); v_file_name:=coalesce(v_snapshot->>'logoFileName',''); v_mime:=coalesce(v_snapshot->>'logoMimeType','');
  ELSE
    SELECT l.* INTO v_letterhead FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=p_letterhead_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat tidak ditemukan.'; END IF;
    v_file_id:=coalesce(v_letterhead."logoFileId",''); v_file_name:=coalesce(v_letterhead."logoFileName",''); v_mime:=coalesce(v_letterhead."logoMimeType",'');
  END IF;
  RETURN jsonb_build_object('letterheadId',p_letterhead_id,'fileId',v_file_id,'fileName',v_file_name,'mimeType',v_mime);
END;
$$;

-- Mempertahankan akses ke bukti lama yang masih menunjuk ke Google Drive,
-- selain bukti baru yang sudah tersimpan di projectflow-evidence.
CREATE OR REPLACE FUNCTION public.projectflow_get_task_progress_evidence(p_task_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_file jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects'))
    OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN
    RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501';
  END IF;
  SELECT to_jsonb(e)||jsonb_build_object('targetType',u."targetType",'targetId',u."targetId") INTO v_file
  FROM projectflow_import."TaskProgressEvidence" e JOIN projectflow_import."TaskProgressUpdates" u ON u."id"=e."updateId"
  WHERE u."taskId"=p_task_id AND e."fileId"=p_file_id AND lower(coalesce(e."mimeType",'')) LIKE 'image/%'
    AND (u."targetType"='task' OR (u."targetType"='subtask' AND public.projectflow_subtask_visible_to_user(v_user,u."targetId")))
  LIMIT 1;
  IF FOUND THEN RETURN v_file; END IF;

  SELECT jsonb_build_object('fileId',p_file_id,'fileName',coalesce(nullif(t."evidenceFileName",''),nullif(t."approvalEvidenceFileName",''),'Bukti pekerjaan'),
    'mimeType',coalesce(nullif(t."evidenceMimeType",''),t."approvalEvidenceMimeType",''),
    'fileUrl',coalesce(nullif(t."evidenceFileUrl",''),nullif(t."evidenceUrl",''),nullif(t."approvalEvidenceFileUrl",''),nullif(t."approvalEvidenceUrl",''),'https://drive.google.com/uc?export=view&id='||p_file_id),
    'previewUrl',coalesce(nullif(t."evidencePreviewUrl",''),t."approvalEvidencePreviewUrl",'')) INTO v_file
  FROM projectflow_import."Tasks" t
  WHERE t."id"=p_task_id AND p_file_id IN (t."evidenceFileId",t."approvalEvidenceFileId")
    AND public.projectflow_task_visible_to_user(v_user,t."id");
  IF FOUND THEN RETURN v_file; END IF;

  SELECT jsonb_build_object('fileId',p_file_id,'fileName',coalesce(nullif(s."evidenceFileName",''),'Bukti pekerjaan'),
    'mimeType',coalesce(s."evidenceMimeType",''),
    'fileUrl',coalesce(nullif(s."evidenceUrl",''),'https://drive.google.com/uc?export=view&id='||p_file_id),
    'previewUrl',coalesce(s."evidencePreviewUrl",'')) INTO v_file
  FROM projectflow_import."Subtasks" s
  WHERE s."taskId"=p_task_id AND p_file_id=s."evidenceFileId"
    AND public.projectflow_subtask_visible_to_user(v_user,s."id");
  IF FOUND THEN RETURN v_file; END IF;
  RAISE EXCEPTION 'Foto tidak terhubung ke pekerjaan yang dapat Anda lihat.' USING ERRCODE='42501';
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_work_report_safe_jsonb(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_work_report_template_snapshot(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_work_report_completion_evidence(text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_snapshot(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_task_work_report_logo(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_task_work_report_logo(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_data(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report_template(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report_letterhead(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_logo(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_task_work_report_logo(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_task_work_report_logo(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_work_report_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report_template(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report_letterhead(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_work_report_logo(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) TO authenticated;

DROP POLICY IF EXISTS projectflow_work_report_logo_insert ON storage.objects;
CREATE POLICY projectflow_work_report_logo_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_task_work_report_logo(name));
DROP POLICY IF EXISTS projectflow_work_report_logo_read ON storage.objects;
CREATE POLICY projectflow_work_report_logo_read ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_task_work_report_logo(name));
DROP POLICY IF EXISTS projectflow_work_report_logo_delete ON storage.objects;
CREATE POLICY projectflow_work_report_logo_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_task_work_report_logo(name));

NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 14_task_work_reports_api.sql =====


-- ===== BEGIN SOURCE: 15_field_forms_api.sql =====
-- API BAPP dan Surat Izin Kerja, termasuk foto dokumentasi/identitas di Drive privat.
-- Jalankan setelah 06_job_order_api.sql dan impor tabel FieldForms/FieldFormEvidence.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_field_forms_created_idx
  ON projectflow_import."FieldForms" ("createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_field_forms_number_ci
  ON projectflow_import."FieldForms" (lower("formNo"));
CREATE INDEX IF NOT EXISTS projectflow_field_form_evidence_parent_idx
  ON projectflow_import."FieldFormEvidence" ("fieldFormId","createdAt");

CREATE OR REPLACE FUNCTION public.projectflow_field_form_actor_can_create()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'field-forms')
      AND public.projectflow_role_list(u.role,u.additional_roles)
        && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd','warehouse']
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_upload_field_form_evidence(p_name text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.projectflow_field_form_actor_can_create()
    AND coalesce(p_name,'') ~ '^field-forms/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]{1,140}$'
    AND p_name !~ '\.\.'
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_field_form_evidence(p_file_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."FieldFormEvidence" e ON e."fileId"=p_file_id
    JOIN projectflow_import."FieldForms" f ON f."id"=e."fieldFormId"
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'field-forms')
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_field_forms(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_query text;
  v_page integer;
  v_total integer;
  v_pages integer;
  v_forms jsonb;
  v_projects jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN
    RAISE EXCEPTION 'Menu Form Lapangan belum diaktifkan untuk role Anda.' USING ERRCODE='42501';
  END IF;
  v_query:=lower(trim(coalesce(p_options->'fieldFormFilters'->>'query','')));
  v_page:=greatest(1,coalesce(nullif(p_options->'fieldFormFilters'->>'page','')::integer,1));
  SELECT count(*)::integer INTO v_total
  FROM projectflow_import."FieldForms" f
  WHERE v_query='' OR lower(concat_ws(' ',f."formNo",f."title",f."projectName",f."siteName",f."unitName",f."equipmentName",f."technicianName")) LIKE '%'||v_query||'%';
  v_pages:=greatest(1,ceil(v_total::numeric/20)::integer);
  v_page:=least(v_page,v_pages);
  SELECT coalesce(jsonb_agg(
    jsonb_set(to_jsonb(page_form),'{evidence}',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'id',e."id",'fieldFormId',e."fieldFormId",'fileId',e."fileId",
        'fileName',e."fileName",'mimeType',e."mimeType",'photoDate',coalesce(e."photoDate",''),
        'caption',coalesce(e."caption",''),'fileUrl',coalesce(e."fileUrl",''),'previewUrl',coalesce(e."previewUrl",''),
        'uploadedBy',coalesce(e."uploadedBy",''),'createdAt',coalesce(e."createdAt",''))
        ORDER BY e."createdAt",e."id")
      FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=page_form."id"
    ),'[]'::jsonb)) ORDER BY page_form."createdAt" DESC,page_form."id" DESC),'[]'::jsonb)
  INTO v_forms
  FROM (
    SELECT f.* FROM projectflow_import."FieldForms" f
    WHERE v_query='' OR lower(concat_ws(' ',f."formNo",f."title",f."projectName",f."siteName",f."unitName",f."equipmentName",f."technicianName")) LIKE '%'||v_query||'%'
    ORDER BY f."createdAt" DESC,f."id" DESC
    OFFSET (v_page-1)*20 LIMIT 20
  ) page_form;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',p."id",'name',coalesce(nullif(p."name",''),'Proyek')) ORDER BY p."name"),'[]'::jsonb)
    INTO v_projects FROM projectflow_import."Projects" p;
  RETURN jsonb_build_object(
    'fieldForms',v_forms,'fieldFormProjects',v_projects,
    'fieldFormFilter',jsonb_build_object('query',coalesce(p_options->'fieldFormFilters'->>'query',''),'page',v_page,'pageSize',20),
    'fieldFormTotal',v_total,'fieldFormTotalPages',v_pages,'fieldFormLogos','[]'::jsonb
  );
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
  v_user public.projectflow_app_users%ROWTYPE; v_data jsonb; v_schedules jsonb; v_file jsonb;
  v_id text:=gen_random_uuid()::text; v_now text:=now()::text; v_date date; v_prefix text; v_form_no text;
  v_title text; v_project_id text; v_project_name text:=''; v_site text; v_index integer; v_file_id text; v_mime text; v_stage_size bigint; v_identity_file_id text;
  v_count integer; v_evidence_count integer; v_total_bytes numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() THEN RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501'; END IF;
  v_data:=coalesce(p_data->'formData','{}'::jsonb); v_title:=trim(coalesce(p_data->>'title',''));
  IF v_title='' OR length(v_title)>300 OR coalesce(p_data->>'letterDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Perihal dan tanggal surat wajib diisi.'; END IF;
  BEGIN v_date:=(p_data->>'letterDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal surat tidak valid.'; END;
  IF length(coalesce(p_data->>'formNo',''))>100 OR length(coalesce(v_data->>'recipient','')) NOT BETWEEN 1 AND 300 OR length(coalesce(v_data->>'openingText','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(v_data->>'closingText','')) NOT BETWEEN 1 AND 3000 OR length(coalesce(v_data->>'signerName','')) NOT BETWEEN 1 AND 160 OR length(coalesce(v_data->>'signerTitle','')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Lengkapi penerima, redaksi pembuka/penutup, serta penandatangan.'; END IF;
  IF length(coalesce(v_data->>'referenceNo',''))>120 OR length(coalesce(v_data->>'referenceSubject',''))>300 OR (coalesce(v_data->>'referenceDate','')<>'' AND coalesce(v_data->>'referenceDate','') !~ '^\d{4}-\d{2}-\d{2}$') THEN RAISE EXCEPTION 'Data surat rujukan tidak valid.'; END IF;
  v_schedules:=coalesce(v_data->'schedules','[]'::jsonb); v_identity_file_id:=coalesce(v_data->>'identityDataFileId','');
  IF jsonb_typeof(v_schedules) IS DISTINCT FROM 'array' OR jsonb_array_length(v_schedules)<1 OR jsonb_array_length(v_schedules)>20 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 20 jadwal lokasi pekerjaan.'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_schedules) x(value) WHERE length(coalesce(value->>'location','')) NOT BETWEEN 1 AND 160 OR length(coalesce(value->>'region','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'province','')) NOT BETWEEN 1 AND 100 OR length(coalesce(value->>'tankNo','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'activity','')) NOT BETWEEN 1 AND 300 OR coalesce(value->>'startDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR coalesce(value->>'endDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR (value->>'startDate')>(value->>'endDate')) THEN RAISE EXCEPTION 'Lengkapi detail lokasi, tangki, aktivitas dan rentang tanggal setiap jadwal.'; END IF;
  IF jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' OR jsonb_array_length(p_evidence)<2 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Foto identitas wajib dilampirkan untuk koordinator dan 1 sampai 9 anggota.'; END IF;
  IF v_identity_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Data identitas tim harus tersimpan di Google Drive.'; END IF;
  v_stage_size:=public.projectflow_consume_drive_evidence(v_identity_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),'sik-team.json','application/json');
  IF v_stage_size IS NULL OR v_stage_size>256*1024 THEN RAISE EXCEPTION 'Data identitas tim Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
  v_total_bytes:=v_stage_size;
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
    IF v_index<0 OR v_index>=jsonb_array_length(p_evidence) OR (SELECT count(*) FROM jsonb_array_elements(p_evidence) x(value) WHERE (x.value->>'memberIndex')::integer=v_index)<>1 THEN RAISE EXCEPTION 'Lampiran identitas tim tidak cocok.'; END IF;
    v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR length(coalesce(v_file->>'fileName',''))=0 THEN RAISE EXCEPTION 'Lampiran identitas tidak valid.'; END IF;
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),left(v_file->>'fileName',200),v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto identitas Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_stage_size;
    ELSE RAISE EXCEPTION 'Foto identitas harus disimpan ke Google Drive.';
    END IF;
  END LOOP;
  SELECT count(DISTINCT (value->>'memberIndex')::integer)::integer INTO v_evidence_count FROM jsonb_array_elements(p_evidence);
  IF v_evidence_count<>jsonb_array_length(p_evidence) OR v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Pastikan foto identitas setiap anggota tersedia; total berkas maksimal 25 MB.'; END IF;
  v_site:=left((SELECT string_agg(value->>'location',', ') FROM jsonb_array_elements(v_schedules)),200);
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'work-permit',v_title,v_project_id,v_project_name,v_site,'','INTANK',v_date::text,'[]',trim(v_data->>'openingText'),v_schedules::text,'[]','[]',trim(v_data->>'closingText'),'submitted',CASE WHEN coalesce(v_data->>'referenceNo','')<>'' THEN 'Rujukan: '||(v_data->>'referenceNo') ELSE '' END,v_user.legacy_user_id,v_user.username,v_user.full_name,trim(v_data->>'signerName'),v_now,v_now,jsonb_build_object('recipient',v_data->>'recipient','referenceNo',coalesce(v_data->>'referenceNo',''),'referenceDate',coalesce(v_data->>'referenceDate',''),'referenceSubject',coalesce(v_data->>'referenceSubject',''),'openingText',v_data->>'openingText','closingText',v_data->>'closingText','signerName',v_data->>'signerName','signerTitle',v_data->>'signerTitle','schedules',v_schedules,'identityDataFileId',v_identity_file_id)::text);
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_index:=(v_file->>'memberIndex')::integer;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',v_date::text,'IDENTITY:'||v_index,v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Izin Kerja '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Izin Kerja berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_field_form_evidence(p_form_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_file record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke Form Lapangan.' USING ERRCODE='42501'; END IF;
  SELECT e.* INTO v_file FROM projectflow_import."FieldFormEvidence" e JOIN projectflow_import."FieldForms" f ON f."id"=e."fieldFormId"
  WHERE f."id"=p_form_id AND e."fileId"=p_file_id AND lower(coalesce(e."mimeType",'')) LIKE 'image/%';
  IF NOT FOUND THEN RAISE EXCEPTION 'Foto tidak tercatat pada Form Lapangan ini.' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('fileId',v_file."fileId",'mimeType',v_file."mimeType",'fileUrl',coalesce(v_file."fileUrl",''),'previewUrl',coalesce(v_file."previewUrl",''));
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_field_form_actor_can_create() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_upload_field_form_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_field_form_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_field_forms(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_field_form(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_work_permit_form(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_field_form_evidence(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_field_form_actor_can_create() TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_upload_field_form_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_field_form_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_field_forms(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_field_form(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_work_permit_form(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_field_form_evidence(text,text) TO authenticated;

DROP POLICY IF EXISTS projectflow_field_form_evidence_insert ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_field_form_evidence(name));
DROP POLICY IF EXISTS projectflow_field_form_evidence_select ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_field_form_evidence('storage:'||name));
DROP POLICY IF EXISTS projectflow_field_form_evidence_delete ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_field_form_evidence(name));

NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 15_field_forms_api.sql =====


-- ===== BEGIN SOURCE: 16_project_lifecycle_api.sql =====
-- Penghapusan aman dan arsip/pemulihan project pada UI ProjectFlow.
-- Jalankan setelah 05_core_write_api.sql dan tabel workflow hasil impor.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_delete_project(p_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects') THEN RAISE EXCEPTION 'Anda tidak memiliki izin menghapus project.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'message','Project tidak ditemukan.'); END IF;
  IF EXISTS(SELECT 1 FROM projectflow_import."Tasks" WHERE "projectId"=p_id)
     OR EXISTS(SELECT 1 FROM projectflow_import."Approvals" WHERE "projectId"=p_id)
     OR EXISTS(SELECT 1 FROM projectflow_import."Issues" WHERE "projectId"=p_id)
     OR EXISTS(SELECT 1 FROM projectflow_import."Documents" WHERE "projectId"=p_id)
     OR EXISTS(SELECT 1 FROM projectflow_import."Materials" WHERE "projectId"=p_id) THEN
    RETURN jsonb_build_object('success',false,'message','Proyek memiliki task atau catatan operasional. Arsipkan agar riwayat tetap utuh.');
  END IF;
  DELETE FROM projectflow_import."Projects" WHERE "id"=p_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'delete','project',p_id,'Menghapus project '||coalesce(v_project."name",''),now()::text);
  RETURN jsonb_build_object('success',true,'message','Project berhasil dihapus.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_delete_task(p_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record; v_progress numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF 'director'=ANY(v_roles) OR NOT (v_roles && ARRAY['admin','project_manager','supervisor']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin menghapus Task.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM projectflow_import."Tasks" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'message','Task tidak ditemukan.'); END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_task."projectId";
  IF NOT FOUND OR ('admin'<>ALL(v_roles) AND 'project_manager'<>ALL(v_roles) AND NOT ('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username)) THEN
    RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki izin untuk menghapusnya.' USING ERRCODE='42501';
  END IF;
  IF EXISTS(SELECT 1 FROM projectflow_import."TaskProgressUpdates" WHERE "taskId"=p_id) THEN RAISE EXCEPTION 'Task memiliki riwayat progres. Arsipkan task agar bukti dan keputusan persetujuan tetap tersimpan.'; END IF;
  DELETE FROM projectflow_import."Subtasks" WHERE "taskId"=p_id;
  DELETE FROM projectflow_import."Comments" WHERE "taskId"=p_id;
  DELETE FROM projectflow_import."Tasks" WHERE "id"=p_id;
  SELECT CASE WHEN count(*)=0 THEN 0 ELSE round(avg(CASE WHEN lower(coalesce(t."status",''))='done' THEN 100 WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t."progress"::numeric) ELSE 0 END)) END
    INTO v_progress FROM projectflow_import."Tasks" t WHERE t."projectId"=v_task."projectId";
  UPDATE projectflow_import."Projects" SET "progress"=v_progress::text WHERE "id"=v_task."projectId";
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'delete','task',p_id,'Menghapus task '||coalesce(v_task."title",''),now()::text);
  RETURN jsonb_build_object('success',true,'message','Task berhasil dihapus.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_set_project_archive_status(p_id text,p_status text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_status text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects') THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengarsipkan proyek.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'message','Project tidak ditemukan.'); END IF;
  IF p_status='archived' AND v_project."status"<>'closed' THEN RETURN jsonb_build_object('success',false,'message','Proyek hanya dapat diarsipkan setelah statusnya Ditutup.'); END IF;
  IF p_status='restored' AND v_project."status"<>'archived' THEN RETURN jsonb_build_object('success',false,'message','Project ini tidak sedang diarsipkan.'); END IF;
  IF p_status NOT IN ('archived','restored') THEN RETURN jsonb_build_object('success',false,'message','Perubahan tahap proyek harus memakai workflow proyek.'); END IF;
  v_status:=CASE WHEN p_status='archived' THEN 'archived' ELSE coalesce(nullif(v_project."preArchiveStatus",''),'closed') END;
  UPDATE projectflow_import."Projects" SET "status"=v_status,"preArchiveStatus"=CASE WHEN p_status='archived' THEN v_project."status" ELSE '' END WHERE "id"=p_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','project',p_id,CASE WHEN p_status='archived' THEN 'Mengarsipkan project ' ELSE 'Memulihkan project ' END||coalesce(v_project."name",''),now()::text);
  RETURN jsonb_build_object('success',true,'status',v_status,'message','Status arsip project diperbarui.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_delete_project(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_delete_task(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_set_project_archive_status(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_project(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_task(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_set_project_archive_status(text,text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 16_project_lifecycle_api.sql =====


-- ===== BEGIN SOURCE: 17_workflow_admin_actions_api.sql =====
-- Tindakan workflow admin yang belum dicakup API inti.
-- Jalankan setelah 14_task_work_reports_api.sql dan 16_project_lifecycle_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_save_role_menu_permissions(p_role text,p_modules jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_modules text[]; v_module text; v_enabled boolean; v_now text:=now()::text;
  v_all text[]:=ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','users','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings'];
  v_configurable text[]:=ARRAY['project_manager','supervisor','coordinator','technician','rnd','warehouse'];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengatur menu role.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'role-settings') THEN RAISE EXCEPTION 'Menu pengaturan role belum diaktifkan untuk akun ini.' USING ERRCODE='42501'; END IF;
  IF NOT (p_role=ANY(v_configurable)) OR jsonb_typeof(p_modules)<>'array' THEN RAISE EXCEPTION 'Role atau daftar menu tidak valid.'; END IF;
  SELECT coalesce(array_agg(DISTINCT value),ARRAY[]::text[]) INTO v_modules FROM jsonb_array_elements_text(p_modules) x(value);
  IF EXISTS(SELECT 1 FROM unnest(v_modules) m WHERE NOT (m=ANY(v_all)) OR m IN ('users','role-settings')) THEN RAISE EXCEPTION 'Daftar menu tidak valid.'; END IF;
  FOREACH v_module IN ARRAY v_all LOOP
    v_enabled:=v_module IN ('dashboard','projects','reports') OR (p_role='project_manager' AND v_module='role-settings') OR v_module=ANY(v_modules);
    INSERT INTO projectflow_import."RoleMenuPermissions" ("role","module","enabled","updatedBy","updatedAt")
    VALUES(p_role,v_module,v_enabled::text,v_user.legacy_user_id,v_now)
    ON CONFLICT ("role","module") DO UPDATE SET "enabled"=EXCLUDED."enabled","updatedBy"=EXCLUDED."updatedBy","updatedAt"=EXCLUDED."updatedAt";
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','role_permissions',p_role,'Memperbarui menu role '||p_role,v_now);
  RETURN jsonb_build_object('success',true,'message','Akses menu role diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_review_rnd_intake(p_id text,p_decision text,p_comment text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_item record; v_now text:=now()::text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'rnd') THEN RAISE EXCEPTION 'Anda tidak memiliki izin meninjau ide R&D.' USING ERRCODE='42501'; END IF;
  IF p_decision NOT IN ('approved','deferred','rejected') THEN RAISE EXCEPTION 'Keputusan tidak valid.'; END IF;
  SELECT * INTO v_item FROM projectflow_import."RnDIntake" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND OR v_item."status"<>'submitted' THEN RAISE EXCEPTION 'Ide tidak ditemukan atau sudah diputuskan.'; END IF;
  UPDATE projectflow_import."RnDIntake" SET "status"=p_decision,"decision"=p_decision,"decisionBy"=v_user.legacy_user_id,"decisionAt"=v_now,"decisionComment"=left(coalesce(p_comment,''),4000),"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','rnd',p_id,'Meninjau ide R&D: '||p_decision,v_now);
  RETURN jsonb_build_object('success',true,'message','Tinjauan ide R&D disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_transition_project_workflow(p_project_id text,p_next_status text,p_comment text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_current text; v_allowed text[]; v_task record; v_subtask record; v_progress numeric; v_now text:=now()::text; v_task_count integer;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects') THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah tahap proyek.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_project_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (
    lower(coalesce(v_project."manager",''))=lower(v_user.username) OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username)
    OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members"))
    OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p_project_id AND lower(t."assignedTo")=lower(v_user.username))
    OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p_project_id AND lower(s."assignedTo")=lower(v_user.username))
  ) THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  v_current:=coalesce(nullif(v_project."status",''),'proposed');
  v_allowed:=CASE v_current WHEN 'pending-approval' THEN ARRAY['ready'] WHEN 'proposed' THEN ARRAY['ready'] WHEN 'ready' THEN ARRAY['in-progress'] WHEN 'in-progress' THEN ARRAY['blocked','technical-complete'] WHEN 'blocked' THEN ARRAY['in-progress'] WHEN 'technical-complete' THEN ARRAY['closed'] ELSE ARRAY[]::text[] END;
  IF NOT (p_next_status=ANY(v_allowed)) THEN RAISE EXCEPTION 'Perubahan tahap proyek tidak diizinkan dari status %.',v_current; END IF;
  IF p_next_status='technical-complete' THEN
    SELECT count(*)::integer INTO v_task_count FROM projectflow_import."Tasks" WHERE "projectId"=p_project_id;
    IF v_task_count=0 OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" WHERE "projectId"=p_project_id AND lower(coalesce("status",''))<>'done') THEN RAISE EXCEPTION 'Selesaikan seluruh task proyek sebelum menandai selesai teknis.'; END IF;
    FOR v_task IN SELECT * FROM projectflow_import."Tasks" WHERE "projectId"=p_project_id LOOP
      IF public.projectflow_work_report_completion_evidence(v_task."id",'task',v_task."id") IS NULL THEN RAISE EXCEPTION 'Setiap task yang selesai harus memiliki bukti pada progres yang telah disetujui sebelum proyek dinyatakan selesai teknis.'; END IF;
      FOR v_subtask IN SELECT * FROM projectflow_import."Subtasks" WHERE "taskId"=v_task."id" LOOP
        v_progress:=CASE WHEN lower(coalesce(v_subtask."isCompleted",''))='true' THEN 100 WHEN v_subtask."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_subtask."progress"::numeric) ELSE 0 END;
        IF lower(coalesce(v_subtask."isCompleted",''))<>'true' OR v_progress<100 THEN RAISE EXCEPTION 'Selesaikan dan konfirmasikan seluruh task serta subtask sebelum menandai proyek selesai teknis.'; END IF;
        IF public.projectflow_work_report_completion_evidence(v_task."id",'subtask',v_subtask."id") IS NULL THEN RAISE EXCEPTION 'Setiap subtask yang selesai harus memiliki bukti pada progres yang telah disetujui sebelum proyek dinyatakan selesai teknis.'; END IF;
      END LOOP;
    END LOOP;
  END IF;
  IF p_next_status='closed' AND EXISTS(SELECT 1 FROM projectflow_import."Issues" WHERE "projectId"=p_project_id AND lower(coalesce("status",'')) NOT IN ('closed','resolved')) THEN RAISE EXCEPTION 'Tutup seluruh issue yang masih terbuka sebelum menutup proyek.'; END IF;
  UPDATE projectflow_import."Projects" SET "status"=p_next_status,"closedAt"=CASE WHEN p_next_status='closed' THEN v_now ELSE "closedAt" END WHERE "id"=p_project_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','project',p_project_id,'Tahap proyek: '||v_current||' → '||p_next_status||CASE WHEN coalesce(p_comment,'')<>'' THEN ' — '||left(p_comment,2000) ELSE '' END,v_now);
  RETURN jsonb_build_object('success',true,'status',p_next_status,'message','Tahap proyek diperbarui.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_save_role_menu_permissions(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_review_rnd_intake(text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_transition_project_workflow(text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_save_role_menu_permissions(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_review_rnd_intake(text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_transition_project_workflow(text,text,text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 17_workflow_admin_actions_api.sql =====


-- ===== BEGIN SOURCE: 18_supporting_module_api.sql =====
-- API pendukung UI lama ProjectFlow: Activity, Issues, Documents, R&D,
-- pengaturan role, dan payload Project Monitor.
-- Jalankan setelah 17_workflow_admin_actions_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_get_supporting_module_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_module text := coalesce(p_options->>'module','');
  v_bootstrap boolean := coalesce((p_options->>'bootstrap')::boolean,false);
  v_full_load boolean := coalesce(v_module,'')='' AND NOT coalesce((p_options->>'bootstrap')::boolean,false);
  v_portfolio boolean;
  v_payload jsonb := '{}'::jsonb;
  v_rows jsonb;
  v_now_day text := to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYY-MM-DD');
  v_now_time text := to_char(now() AT TIME ZONE 'Asia/Jakarta','HH24:MI');
  v_limit integer;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun tidak aktif atau sesi tidak terhubung.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_portfolio:=v_roles && ARRAY['admin','director','project_manager'];

  IF v_module<>'' AND v_module=ANY(ARRAY['activity','issues','documents','rnd','role-settings','monitoring'])
     AND NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,v_module) THEN
    RAISE EXCEPTION 'Menu ini belum diaktifkan untuk role Anda.' USING ERRCODE='42501';
  END IF;

  -- Audit/activity: role portofolio melihat semua, role lain hanya catatannya sendiri.
  IF (v_module='activity' OR ((v_full_load OR v_bootstrap) AND public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'activity'))) THEN
    v_limit:=CASE WHEN v_bootstrap THEN 10 ELSE 2147483647 END;
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',a."id",'userId',a."userId",'action',a."action",'entity',a."entity",
      'entityId',a."entityId",'details',a."details",'createdAt',a."createdAt",
      'userName',coalesce(u.full_name,'Sistem')
    ) ORDER BY a."createdAt" DESC,a."id" DESC),'[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT * FROM projectflow_import."Activity" a
      WHERE v_portfolio OR a."userId"=v_user.legacy_user_id
      ORDER BY a."createdAt" DESC,a."id" DESC LIMIT v_limit
    ) a
    LEFT JOIN public.projectflow_app_users u ON u.legacy_user_id=a."userId";
    v_payload:=v_payload||jsonb_build_object('activities',v_rows);
  END IF;

  -- Project scope একই membership/PIC/project-owner aturan dengan Apps Script.
  IF v_module='issues' OR v_module='documents' OR v_module='monitoring' OR v_full_load THEN
    IF v_module='issues' OR v_full_load THEN
      IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN
        SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i."createdAt" DESC,i."id"),'[]'::jsonb)
        INTO v_rows FROM projectflow_import."Issues" i
        WHERE EXISTS (
          SELECT 1 FROM projectflow_import."Projects" p
          WHERE p."id"=i."projectId" AND (
            v_portfolio OR 'supervisor'=ANY(v_roles)
            OR lower(coalesce(p."manager",''))=lower(v_user.username)
            OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
            OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
            OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
            OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
          )
        );
        v_payload:=v_payload||jsonb_build_object(CASE WHEN v_module='monitoring' THEN 'monitoringIssues' ELSE 'issues' END,v_rows);
      END IF;
    END IF;
    IF v_module='documents' OR v_full_load THEN
      IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN
        SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d."createdAt" DESC,d."id"),'[]'::jsonb)
        INTO v_rows FROM projectflow_import."Documents" d
        WHERE EXISTS (
          SELECT 1 FROM projectflow_import."Projects" p
          WHERE p."id"=d."projectId" AND (
            v_portfolio OR 'supervisor'=ANY(v_roles)
            OR lower(coalesce(p."manager",''))=lower(v_user.username)
            OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
            OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
            OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
            OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
          )
        );
        v_payload:=v_payload||jsonb_build_object('documents',v_rows);
      END IF;
    END IF;
  END IF;

  IF v_module='rnd' OR v_full_load THEN
    IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'rnd') THEN
      SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r."createdAt" DESC,r."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."RnDIntake" r;
      v_payload:=v_payload||jsonb_build_object('rndIntake',v_rows);
    END IF;
  END IF;

  IF v_module='role-settings' AND v_roles && ARRAY['admin','project_manager'] THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('role',r."role",'module',r."module",
      'enabled',lower(trim(r."enabled"))='true','updatedBy',r."updatedBy",'updatedAt',r."updatedAt")
      ORDER BY r."role",r."module"),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."RoleMenuPermissions" r
    WHERE r."role"=ANY(ARRAY['project_manager','supervisor','coordinator','technician','rnd','warehouse']);
    v_payload:=v_payload||jsonb_build_object('configurableRoles',to_jsonb(ARRAY['project_manager','supervisor','coordinator','technician','rnd','warehouse']::text[]),
      'roleMenuSettings',v_rows);
  END IF;

  IF v_module='monitoring' THEN
      SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i."createdAt" DESC,i."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."Issues" i
      WHERE EXISTS (
        SELECT 1 FROM projectflow_import."Projects" p WHERE p."id"=i."projectId" AND (
          v_portfolio OR 'supervisor'=ANY(v_roles) OR lower(coalesce(p."manager",''))=lower(v_user.username)
          OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
          OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
          OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
          OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
        )
      );
      v_payload:=v_payload||jsonb_build_object('monitoringIssues',v_rows);

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',s."id",'taskId',s."taskId",'text',coalesce(nullif(s."text",''),'Subtask'),
      'parentSubtaskId',coalesce(s."parentSubtaskId",''),'assignedTo',coalesce(s."assignedTo",''),
      'startDate',coalesce(s."startDate",''),'dueDate',coalesce(s."dueDate",''),
      'progress',CASE WHEN lower(s."isCompleted")='true' THEN 100 WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,s."progress"::numeric) ELSE 0 END,
      'isCompleted',lower(s."isCompleted")='true','weight',CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END
    ) ORDER BY s."taskId",nullif(s."dueDate",''),s."id"),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE (v_portfolio OR NOT EXISTS (
      SELECT 1 FROM public.projectflow_app_users parent_manager
      WHERE lower(parent_manager.username)=lower(trim(t."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(parent_manager.role,parent_manager.additional_roles))
    )) AND (v_portfolio OR NOT EXISTS (
      SELECT 1 FROM public.projectflow_app_users subtask_manager
      WHERE lower(subtask_manager.username)=lower(trim(s."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(subtask_manager.role,subtask_manager.additional_roles))
    ));
    v_payload:=v_payload||jsonb_build_object('monitoringSubtasks',v_rows);

    IF v_portfolio THEN
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'projectId',m."projectId",'itemName',coalesce(m."itemName",''),'itemType',coalesce(m."itemType",''),
        'quantity',CASE WHEN m."quantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."quantity"::numeric ELSE 0 END,
        'unit',coalesce(nullif(m."unit",''),'unit'),'status',coalesce(m."status",''),'requiredDate',coalesce(m."requiredDate",''),
        'warehouseAvailableQuantity',CASE WHEN m."warehouseAvailableQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."warehouseAvailableQuantity"::numeric ELSE 0 END,
        'purchaseQuantity',CASE WHEN m."purchaseQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."purchaseQuantity"::numeric ELSE 0 END,
        'receivedQuantity',CASE WHEN m."receivedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."receivedQuantity"::numeric ELSE 0 END,
        'toolLoanStatus',coalesce(m."toolLoanStatus",''),'toolIssuedQuantity',CASE WHEN m."toolIssuedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."toolIssuedQuantity"::numeric ELSE 0 END,
        'toolReturnedQuantity',CASE WHEN m."toolReturnedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."toolReturnedQuantity"::numeric ELSE 0 END
      ) ORDER BY m."requiredDate",m."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."Materials" m
      WHERE EXISTS(SELECT 1 FROM projectflow_import."Projects" p WHERE p."id"=m."projectId")
        AND (lower(coalesce(m."status",''))=ANY(ARRAY['warehouse-review','requested','coordinator-review','supervisor-review','purchase-request','purchase-order','partially-received','purchase-needed','purchase-verification','purchase-approved','ready-for-handover'])
          OR (m."itemType"='tool' AND lower(coalesce(m."toolLoanStatus",'')) IN ('loaned','partially-returned')));
      v_payload:=v_payload||jsonb_build_object('monitoringMaterials',v_rows);
    ELSE
      v_payload:=v_payload||jsonb_build_object('monitoringMaterials','[]'::jsonb);
    END IF;

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(nullif(j."title",''),'Job Order'),
      'description',coalesce(j."description",''),'scheduledDate',coalesce(j."scheduledDate",''),
      'finishDate',coalesce(nullif(j."finishDate",''),j."scheduledDate",''),'startTime',coalesce(j."startTime",''),
      'targetTime',coalesce(j."targetTime",''),'priority',coalesce(nullif(j."priority",''),'medium'),
      'assignee',coalesce(pic.full_name,j."assignedTo",'—'),'issuer',coalesce(issuer.full_name,j."issuedBy",'—'),
      'status',coalesce(nullif(j."status",''),'assigned'),
      'progress',CASE WHEN j."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,j."progress"::numeric) ELSE 0 END
    ) ORDER BY CASE lower(j."priority") WHEN 'high' THEN 0 WHEN 'medium' THEN 1 WHEN 'normal' THEN 1 WHEN 'low' THEN 2 ELSE 3 END,
       coalesce(nullif(j."finishDate",''),j."scheduledDate",'9999-12-31'),coalesce(nullif(j."targetTime",''),'99:99'),coalesce(pic.full_name,j."assignedTo",'')),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."JobOrders" j
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(trim(j."assignedTo"))
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(trim(j."issuedBy"))
    WHERE (v_portfolio OR NOT EXISTS(
      SELECT 1 FROM public.projectflow_app_users m WHERE lower(m.username)=lower(trim(j."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(m.role,m.additional_roles))
    )) AND (
      CASE WHEN lower(regexp_replace(trim(coalesce(j."status",'')),'[[:space:]_]+','-','g'))='done'
        THEN left(coalesce(j."scheduledDate",''),10)=v_now_day
          OR to_char(projectflow_import.monitor_waktu_wib(coalesce(nullif(j."approvedAt",''),j."updatedAt")),'YYYY-MM-DD')=v_now_day
        WHEN lower(regexp_replace(trim(coalesce(j."status",'')),'[[:space:]_]+','-','g')) IN ('in-progress','revision','awaiting-job-approval')
          OR CASE WHEN j."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN j."progress"::numeric>0 ELSE false END THEN true
        WHEN coalesce(left(j."scheduledDate",10),'')='' OR left(j."scheduledDate",10)<v_now_day THEN true
        WHEN left(j."scheduledDate",10)>v_now_day THEN false
        WHEN coalesce(j."startTime",'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN true
        ELSE j."startTime"<=v_now_time END
    );
    v_payload:=v_payload||jsonb_build_object('monitoringJobOrdersToday',v_rows);
  END IF;
  RETURN v_payload;
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_create_workflow_record(p_module text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_id text:=gen_random_uuid()::text; v_now text:=now()::text;
  v_project projectflow_import."Projects"%ROWTYPE; v_type text; v_title text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF p_module='rnd' THEN
    IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'rnd') THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat ide R&D.' USING ERRCODE='42501'; END IF;
    v_title:=left(trim(coalesce(p_data->>'title','')),200);
    IF v_title='' THEN RAISE EXCEPTION 'Judul ide R&D wajib diisi.'; END IF;
    INSERT INTO projectflow_import."RnDIntake" ("id","title","problemStatement","benefit","effortEstimate","priority","owner","status","decision","decisionBy","decisionAt","decisionComment","createdBy","createdAt","updatedAt")
    VALUES(v_id,v_title,left(coalesce(p_data->>'problemStatement',''),4000),left(coalesce(p_data->>'benefit',''),4000),left(coalesce(p_data->>'effortEstimate',''),500),coalesce(nullif(p_data->>'priority',''),'medium'),coalesce(nullif(p_data->>'owner',''),v_user.username),'submitted','pending','','','',v_user.legacy_user_id,v_now,v_now);
    INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','rnd',v_id,'Membuat catatan: '||v_title,v_now);
    RETURN jsonb_build_object('success',true,'id',v_id,'message','Catatan berhasil dibuat.');
  ELSIF p_module='issues' THEN
    IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat issue/risiko.' USING ERRCODE='42501'; END IF;
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_data->>'projectId';
    IF NOT FOUND OR NOT (
      v_roles && ARRAY['admin','director','project_manager'] OR
      lower(coalesce(v_project."manager",''))=lower(v_user.username) OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username) OR
      lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members")) OR
      EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username))) OR
      EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project."id" AND lower(s."assignedTo")=lower(v_user.username))
    ) THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    v_title:=left(trim(coalesce(p_data->>'title','')),200);
    IF v_title='' OR coalesce(p_data->>'owner','')='' OR coalesce(p_data->>'dueDate','')='' THEN RAISE EXCEPTION 'Issue/risiko wajib memiliki judul, PIC, dan target penyelesaian.'; END IF;
    v_type:=CASE WHEN p_data->>'recordType'='risk' THEN 'risk' ELSE 'issue' END;
    INSERT INTO projectflow_import."Issues" ("id","projectId","recordType","title","description","impact","probability","owner","dueDate","status","mitigation","createdBy","updatedBy","createdAt","updatedAt")
    VALUES(v_id,v_project."id",v_type,v_title,left(coalesce(p_data->>'description',''),4000),coalesce(nullif(p_data->>'impact',''),'medium'),coalesce(nullif(p_data->>'probability',''),'medium'),coalesce(nullif(p_data->>'owner',''),v_user.username),p_data->>'dueDate','open',left(coalesce(p_data->>'mitigation',''),4000),v_user.legacy_user_id,v_user.legacy_user_id,v_now,v_now);
    INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','issues',v_id,'Membuat catatan: '||v_title,v_now);
    RETURN jsonb_build_object('success',true,'id',v_id,'message','Catatan berhasil dibuat.');
  END IF;
  RAISE EXCEPTION 'Modul belum dipindahkan ke API Supabase.';
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_update_workflow_record(p_module text,p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_record projectflow_import."Issues"%ROWTYPE;
  v_project projectflow_import."Projects"%ROWTYPE; v_now text:=now()::text; v_patch_status text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF p_module<>'issues' OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN RAISE EXCEPTION 'Perubahan pada modul ini tidak tersedia.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_record FROM projectflow_import."Issues" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Catatan tidak ditemukan.'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_record."projectId";
  IF NOT FOUND OR NOT (
    v_roles && ARRAY['admin','director','project_manager'] OR lower(coalesce(v_project."manager",''))=lower(v_user.username) OR
    lower(coalesce(v_project."supervisor",''))=lower(v_user.username) OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members")) OR
    EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username))) OR
    EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project."id" AND lower(s."assignedTo")=lower(v_user.username))
  ) THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  IF (v_roles && ARRAY['technician','rnd']) AND NOT (v_roles && ARRAY['admin','director','project_manager','supervisor','coordinator']) AND v_record."owner"<>v_user.username THEN RAISE EXCEPTION 'Teknisi/R&D hanya dapat memperbarui issue yang menjadi tanggung jawabnya.' USING ERRCODE='42501'; END IF;
  v_patch_status:=coalesce(p_data->>'status',v_record."status");
  IF p_data ? 'status' AND v_patch_status NOT IN ('open','in-progress','blocked','resolved','closed') THEN RAISE EXCEPTION 'Status issue tidak valid.'; END IF;
  IF v_patch_status='closed' AND trim(coalesce(p_data->>'mitigation',v_record."mitigation",''))='' THEN RAISE EXCEPTION 'Catat tindakan penyelesaian sebelum menutup issue.'; END IF;
  UPDATE projectflow_import."Issues" SET
    "recordType"=coalesce(p_data->>'recordType',"recordType"),"title"=left(coalesce(p_data->>'title',"title"),200),
    "description"=left(coalesce(p_data->>'description',"description"),4000),"status"=v_patch_status,
    "owner"=coalesce(p_data->>'owner',"owner"),"dueDate"=coalesce(p_data->>'dueDate',"dueDate"),
    "mitigation"=left(coalesce(p_data->>'mitigation',"mitigation"),4000),"impact"=coalesce(p_data->>'impact',"impact"),
    "probability"=coalesce(p_data->>'probability',"probability"),"updatedBy"=v_user.legacy_user_id,"updatedAt"=v_now
  WHERE "id"=p_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','issues',p_id,'Memperbarui catatan',v_now);
  RETURN jsonb_build_object('success',true,'message','Catatan berhasil diperbarui.');
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_project_document(p_path text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project_id text; v_project projectflow_import."Projects"%ROWTYPE;
BEGIN
  IF p_path !~ '^project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR p_path ~ '\.\.' THEN RETURN false; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator'])
     OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RETURN false; END IF;
  v_project_id:=split_part(p_path,'/',2);
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_project_id;
  IF NOT FOUND THEN RETURN false; END IF;
  RETURN v_roles && ARRAY['admin','director','project_manager']
    OR lower(coalesce(v_project."manager",''))=lower(v_user.username)
    OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username)
    OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members"))
    OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project_id AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
    OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project_id AND lower(s."assignedTo")=lower(v_user.username));
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_project_document(p_path text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project_id text; v_project projectflow_import."Projects"%ROWTYPE;
BEGIN
  IF p_path !~ '^project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR p_path ~ '\.\.' THEN RETURN false; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_project_id:=split_part(p_path,'/',2);
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_project_id;
  IF NOT FOUND THEN RETURN false; END IF;
  RETURN v_roles && ARRAY['admin','director','project_manager','supervisor']
    OR lower(coalesce(v_project."manager",''))=lower(v_user.username)
    OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username)
    OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members"))
    OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project_id AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
    OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project_id AND lower(s."assignedTo")=lower(v_user.username));
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_save_workflow_document(p_id text,p_data jsonb,p_file jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project projectflow_import."Projects"%ROWTYPE;
  v_existing projectflow_import."Documents"%ROWTYPE; v_owner public.projectflow_app_users%ROWTYPE;
  v_id text:=coalesce(nullif(p_id,''),gen_random_uuid()::text); v_now text:=now()::text;
  v_category text:=coalesce(nullif(p_data->>'category',''),'technical'); v_status text:=coalesce(nullif(p_data->>'status',''),'draft');
  v_title text:=left(trim(coalesce(p_data->>'title','')),200); v_revision text:=left(trim(coalesce(p_data->>'revision','')),80);
  v_file_id text; v_file_name text; v_mime text; v_path text; v_size numeric;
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
    IF v_file_id !~ '^storage:project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR v_file_id ~ '\.\.' THEN RAISE EXCEPTION 'File dokumen tidak valid.'; END IF;
    v_path:=substr(v_file_id,9);
    IF split_part(v_path,'/',2)<>v_project."id" OR NOT public.projectflow_can_manage_project_document(v_path) THEN RAISE EXCEPTION 'Akses unggah dokumen ditolak.' USING ERRCODE='42501'; END IF;
    IF v_mime NOT IN ('application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation','text/plain','text/csv') AND v_mime NOT LIKE 'image/%' THEN RAISE EXCEPTION 'Format file tidak didukung.'; END IF;
    SELECT CASE WHEN o.metadata->>'size' ~ '^[0-9]+$' THEN (o.metadata->>'size')::numeric ELSE 0 END INTO v_size FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path;
    IF NOT FOUND OR coalesce(v_size,0)<=0 OR v_size>10485760 THEN RAISE EXCEPTION 'File belum terunggah atau ukuran melebihi 10 MB.'; END IF;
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
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_get_backup_data()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_result jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT ('admin'=ANY(v_roles)) THEN RAISE EXCEPTION 'Hanya Administrator yang dapat membuat backup.' USING ERRCODE='42501'; END IF;
  SELECT jsonb_build_object(
    'users',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id',u.legacy_user_id,'username',u.username,'fullName',u.full_name,'email',coalesce(u.email,''),
      'role',u.role,'avatar',u.avatar,'department',u.department,'position',u.position,'phone',u.phone,
      'status',u.status,'createdAt',u.imported_at::text,'additionalRoles',u.additional_roles
    ) ORDER BY u.username) FROM public.projectflow_app_users u),'[]'::jsonb),
    'projects',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p."name") FROM projectflow_import."Projects" p),'[]'::jsonb),
    'tasks',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t."projectId",t."title") FROM projectflow_import."Tasks" t),'[]'::jsonb),
    'subtasks',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY s."taskId",s."parentSubtaskId",s."text") FROM projectflow_import."Subtasks" s),'[]'::jsonb),
    'taskProgressUpdates',coalesce((SELECT jsonb_agg(to_jsonb(u) ORDER BY u."createdAt") FROM projectflow_import."TaskProgressUpdates" u),'[]'::jsonb),
    'taskProgressEvidence',coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY e."createdAt") FROM projectflow_import."TaskProgressEvidence" e),'[]'::jsonb),
    'taskProgressReviews',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r."createdAt") FROM projectflow_import."TaskProgressReviews" r),'[]'::jsonb),
    'taskWorkReports',coalesce((SELECT jsonb_agg(to_jsonb(w) ORDER BY w."createdAt") FROM projectflow_import."TaskWorkReports" w),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_user_accounts(p_admin_only boolean DEFAULT false)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_is_admin boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_is_admin:='admin'=ANY(v_roles);
  IF p_admin_only THEN RETURN v_is_admin AND public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'users'); END IF;
  IF v_is_admin THEN RETURN public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'users'); END IF;
  IF 'project_manager'=ANY(v_roles) THEN RETURN public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'team'); END IF;
  RETURN false;
END;
$function$;

DROP POLICY IF EXISTS projectflow_project_documents_insert ON storage.objects;
CREATE POLICY projectflow_project_documents_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_project_document(name));
DROP POLICY IF EXISTS projectflow_project_documents_select ON storage.objects;
CREATE POLICY projectflow_project_documents_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_project_document(name));
DROP POLICY IF EXISTS projectflow_project_documents_delete ON storage.objects;
CREATE POLICY projectflow_project_documents_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_project_document(name));

REVOKE ALL ON FUNCTION public.projectflow_get_supporting_module_data(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_workflow_record(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_workflow_record(text,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_project_document(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_project_document(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_workflow_document(text,jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_backup_data() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_user_accounts(boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_supporting_module_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_workflow_record(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_workflow_record(text,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_project_document(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_project_document(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_workflow_document(text,jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_backup_data() TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_user_accounts(boolean) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 18_supporting_module_api.sql =====


-- ===== BEGIN SOURCE: 19_material_request_edit_delete.sql =====
BEGIN;

-- Idempotent schema prerequisite so this API can also be applied from the 13-19 recovery bundle.
ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "purchaseReference" text;

-- PIC dapat memperbaiki atau membatalkan transaksi sebelum Warehouse mulai memprosesnya.
CREATE OR REPLACE FUNCTION public.projectflow_update_material_request(p_id text,p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_item projectflow_import."Materials"%ROWTYPE;
  v_entry jsonb;
  v_items jsonb;
  v_group text;
  v_line_id text;
  v_name text;
  v_unit text;
  v_quantity numeric;
  v_cost numeric;
  v_existing_cost numeric;
  v_purchase_reference text;
  v_existing_reference text;
  v_required text;
  v_notes text;
  v_now text := now()::text;
  v_patch jsonb;
  v_new_row jsonb;
  v_keep_ids text[] := ARRAY[]::text[];
  v_is_privileged boolean;
  v_deleted integer := 0;
  v_count integer;
BEGIN
  IF coalesce(jsonb_typeof(p_data),'')<>'object' THEN RAISE EXCEPTION 'Data perubahan pengajuan tidak valid.'; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat memperbarui pengajuan ini.' USING ERRCODE='42501';
  END IF;

  SELECT m.* INTO v_item FROM projectflow_import."Materials" m
  WHERE m."id"=p_id OR coalesce(nullif(m."requestGroupId",''),m."id")=p_id
  ORDER BY CASE WHEN m."id"=p_id THEN 0 ELSE 1 END,m."createdAt",m."id"
  LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks pengajuan ini.' USING ERRCODE='42501';
  END IF;
  v_is_privileged:=v_roles && ARRAY['admin','project_manager'];
  IF NOT v_is_privileged AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Hanya PIC pengaju atau administrator/manager yang dapat mengubah transaksi ini.' USING ERRCODE='42501';
  END IF;
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
    ORDER BY m."createdAt",m."id" FOR UPDATE;
  IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
    RAISE EXCEPTION 'Daftar barang pada transaksi tidak ditemukan.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
      AND (
        coalesce(nullif(trim(m."status"),''),'requested') NOT IN ('requested','warehouse-review')
        OR coalesce(nullif(trim(m."warehouseStatus"),''),'pending')<>'pending'
        OR coalesce(m."confirmedBy",'')<>'' OR coalesce(m."coordinatorApprovedBy",'')<>''
        OR coalesce(m."supervisorApprovedBy",'')<>'' OR coalesce(m."approvalRejectionBy",'')<>''
        OR coalesce(m."purchaseRequestApprovedBy",'')<>'' OR coalesce(m."purchaseRequestReference",'')<>''
        OR coalesce(m."provisionalPurchaseRequestReference",'')<>'' OR coalesce(m."purchaseOrderReference",'')<>''
        OR coalesce(m."receivedBy",'')<>'' OR coalesce(m."handoverBy",'')<>'' OR coalesce(m."toolIssuedBy",'')<>''
        OR coalesce(nullif(trim(m."receivedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
        OR coalesce(nullif(trim(m."toolIssuedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
      )
  ) THEN
    RAISE EXCEPTION 'Pengajuan hanya bisa diedit atau dihapus sebelum Warehouse mulai memprosesnya.';
  END IF;

  v_required:=CASE WHEN p_data ? 'requiredDate' THEN coalesce(p_data->>'requiredDate','') ELSE coalesce(v_item."requiredDate",'') END;
  IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;
  v_notes:=CASE WHEN p_data ? 'notes' THEN coalesce(p_data->>'notes','') ELSE coalesce(v_item."notes",'') END;
  IF length(v_notes)>2000 THEN RAISE EXCEPTION 'Catatan maksimal 2.000 karakter.'; END IF;
  v_patch:=jsonb_build_object('requiredDate',v_required,'notes',v_notes,'requestGroupId',v_group,'updatedAt',v_now);
  PERFORM public.projectflow_material_patch_group(v_group,v_patch);

  IF p_data ? 'items' THEN
    IF jsonb_typeof(p_data->'items')<>'array' THEN RAISE EXCEPTION 'Daftar barang pengajuan tidak valid.'; END IF;
    v_items:=p_data->'items';
    v_count:=jsonb_array_length(v_items);
    IF v_count<1 OR v_count>40 THEN RAISE EXCEPTION 'Satu pengajuan harus berisi 1 sampai 40 jenis barang.'; END IF;
    FOR v_entry IN SELECT value FROM jsonb_array_elements(v_items) LOOP
      v_line_id:=trim(coalesce(v_entry->>'id',''));
      IF v_line_id<>'' THEN
        IF v_line_id=ANY(v_keep_ids) OR NOT EXISTS (
          SELECT 1 FROM projectflow_import."Materials" m
          WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group
        ) THEN RAISE EXCEPTION 'Daftar barang pengajuan tidak cocok. Muat ulang sebelum mengedit.'; END IF;
      ELSE
        v_line_id:=gen_random_uuid()::text;
      END IF;
      v_existing_cost:=0;
      v_existing_reference:='';
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
        SELECT coalesce(nullif(m."estimatedCost",''),'0')::numeric,coalesce(m."purchaseReference",'')
          INTO v_existing_cost,v_existing_reference
        FROM projectflow_import."Materials" m WHERE m."id"=v_line_id;
      END IF;
      v_name:=trim(coalesce(v_entry->>'itemName',''));
      v_unit:=trim(coalesce(v_entry->>'unit','unit'));
      IF v_name='' OR length(v_name)>200 THEN RAISE EXCEPTION 'Nama setiap barang wajib diisi (maksimal 200 karakter).'; END IF;
      IF v_unit='' THEN v_unit:='unit'; END IF;
      IF length(v_unit)>40 THEN RAISE EXCEPTION 'Satuan maksimal 40 karakter.'; END IF;
      v_purchase_reference:=CASE WHEN v_entry ? 'purchaseReference' THEN trim(coalesce(v_entry->>'purchaseReference','')) ELSE v_existing_reference END;
      IF length(v_purchase_reference)>2000 THEN RAISE EXCEPTION 'Referensi pembelian maksimal 2.000 karakter.'; END IF;
      BEGIN
        v_quantity:=(v_entry->>'quantity')::numeric;
        v_cost:=CASE WHEN v_entry ? 'estimatedCost' THEN coalesce(nullif(v_entry->>'estimatedCost',''),'0')::numeric ELSE coalesce(v_existing_cost,0) END;
      EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah atau estimasi biaya tidak valid.';
      END;
      IF v_quantity IS NULL OR v_quantity<=0 OR v_cost IS NULL OR v_cost<0
         OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_cost::text IN ('NaN','Infinity','-Infinity') THEN
        RAISE EXCEPTION 'Jumlah harus lebih dari nol dan estimasi biaya tidak boleh negatif.';
      END IF;
      v_keep_ids:=array_append(v_keep_ids,v_line_id);
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
        PERFORM public.projectflow_material_patch_line(v_line_id,jsonb_build_object(
          'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,
          'requiredDate',v_required,'notes',v_notes,'requestGroupId',v_group,'updatedAt',v_now
        ));
      ELSE
        v_new_row:=to_jsonb(v_item)||jsonb_build_object(
          'id',v_line_id,'requestGroupId',v_group,'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,
          'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'requiredDate',v_required,'notes',v_notes,'createdAt',v_now,'updatedAt',v_now
        );
        INSERT INTO projectflow_import."Materials"
        SELECT r.* FROM jsonb_populate_record(NULL::projectflow_import."Materials",v_new_row) AS r;
      END IF;
    END LOOP;
    DELETE FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group AND NOT (m."id"=ANY(v_keep_ids));
  ELSIF NOT (p_data ? 'requiredDate' OR p_data ? 'notes') THEN
    RAISE EXCEPTION 'Tidak ada perubahan pengajuan yang dapat disimpan.';
  END IF;

  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Pemohon memperbarui rincian transaksi Material & Tools.');
  RETURN jsonb_build_object('success',true,'requestGroupId',v_group,'message','Pengajuan Material & Tools berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_delete_material_request(p_id text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_item projectflow_import."Materials"%ROWTYPE;
  v_group text;
  v_deleted integer;
  v_is_privileged boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat menghapus pengajuan ini.' USING ERRCODE='42501';
  END IF;
  SELECT m.* INTO v_item FROM projectflow_import."Materials" m
  WHERE m."id"=p_id OR coalesce(nullif(m."requestGroupId",''),m."id")=p_id
  ORDER BY CASE WHEN m."id"=p_id THEN 0 ELSE 1 END,m."createdAt",m."id"
  LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Transaksi Material & Tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks transaksi ini.' USING ERRCODE='42501';
  END IF;
  v_is_privileged:=v_roles && ARRAY['admin','project_manager'];
  IF NOT v_is_privileged AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Hanya PIC pengaju atau administrator/manager yang dapat menghapus transaksi ini.' USING ERRCODE='42501';
  END IF;
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
    ORDER BY m."createdAt",m."id" FOR UPDATE;
  IF EXISTS (
    SELECT 1 FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
      AND (
        coalesce(nullif(trim(m."status"),''),'requested') NOT IN ('requested','warehouse-review')
        OR coalesce(nullif(trim(m."warehouseStatus"),''),'pending')<>'pending'
        OR coalesce(m."confirmedBy",'')<>'' OR coalesce(m."coordinatorApprovedBy",'')<>''
        OR coalesce(m."supervisorApprovedBy",'')<>'' OR coalesce(m."approvalRejectionBy",'')<>''
        OR coalesce(m."purchaseRequestApprovedBy",'')<>'' OR coalesce(m."purchaseRequestReference",'')<>''
        OR coalesce(m."provisionalPurchaseRequestReference",'')<>'' OR coalesce(m."purchaseOrderReference",'')<>''
        OR coalesce(m."receivedBy",'')<>'' OR coalesce(m."handoverBy",'')<>'' OR coalesce(m."toolIssuedBy",'')<>''
        OR coalesce(nullif(trim(m."receivedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
        OR coalesce(nullif(trim(m."toolIssuedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
      )
  ) THEN RAISE EXCEPTION 'Pengajuan hanya bisa diedit atau dihapus sebelum Warehouse mulai memprosesnya.'; END IF;
  DELETE FROM projectflow_import."Materials" m
  WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  GET DIAGNOSTICS v_deleted=ROW_COUNT;
  IF v_deleted=0 THEN RAISE EXCEPTION 'Transaksi tidak ditemukan atau sudah dihapus.'; END IF;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'delete',v_group,'Menghapus transaksi Material & Tools '||v_group||'.');
  RETURN jsonb_build_object('success',true,'id',v_group,'deletedItems',v_deleted,'message','Pengajuan Material & Tools berhasil dihapus.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_update_material_request(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_update_material_request(text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_delete_material_request(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_material_request(text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 19_material_request_edit_delete.sql =====
