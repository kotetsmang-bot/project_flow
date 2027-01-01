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
