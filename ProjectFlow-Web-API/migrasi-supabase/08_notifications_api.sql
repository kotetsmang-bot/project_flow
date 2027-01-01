-- Notifikasi task, persetujuan progres, dan Job Order untuk navbar.
-- Jalankan setelah 06_job_order_api.sql dan 07_task_progress_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_get_notifications(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_items jsonb;
  v_job_active integer:=0;
  v_job_pending integer:=0;
  v_result jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);

  WITH notifications AS (
    SELECT jsonb_build_object(
      'type',CASE WHEN d.days_left<0 THEN 'overdue' ELSE 'urgent' END,
      'taskId',d.task_id,
      'message',CASE WHEN d.days_left<0 THEN 'Task "'||d.title||'" sudah lewat deadline' ELSE 'Task "'||d.title||'" deadline dalam '||d.days_left||' hari' END,
      'icon',CASE WHEN d.days_left<0 THEN 'exclamation-triangle' ELSE 'clock' END,
      'color',CASE WHEN d.days_left<0 THEN 'danger' ELSE 'warning' END,
      'time',d.due_date
    ) AS item,d.due_date AS sort_time
    FROM (
      SELECT t."id" AS task_id,t."title",t."dueDate" AS due_date,
        (to_date(t."dueDate",'YYYY-MM-DD')-current_date)::integer AS days_left
      FROM projectflow_import."Tasks" t
      WHERE coalesce(p_options->>'includeTaskDeadlines','true')<>'false'
        AND lower(t."assignedTo")=lower(v_user.username)
        AND lower(coalesce(t."status",''))<>'done'
        AND t."dueDate" ~ '^[0-9]{4}-(0[1-9]|1[0-2])-([0-2][0-9]|3[01])$'
        AND public.projectflow_task_visible_to_user(v_user,t."id")
    ) d
    WHERE d.days_left<=2

    UNION ALL

    SELECT CASE WHEN n.state->>'state'='pending' THEN jsonb_build_object(
      'type','task-progress-review','taskId',n."taskId",'targetTitle',coalesce(nullif(n."targetTitle",''),t."title"),
      'projectName',coalesce(p."name",''),'targetType',coalesce(n."targetType",''),'nextReviewerUsername',coalesce(n.state->>'nextReviewerUsername',''),
      'message','Update progres "'||coalesce(nullif(n."targetTitle",''),t."title")||'" · '||coalesce(p."name",'proyek')||' menunggu konfirmasi '||
        CASE n.state->>'nextStage' WHEN 'coordinator' THEN 'Penanggung Jawab task' WHEN 'manager' THEN 'Manager proyek' WHEN 'manager_auto' THEN 'PIC Manager' ELSE 'Supervisor proyek' END||'.',
      'icon','clipboard-check','color','warning','time',coalesce(n."createdAt",''))
      ELSE jsonb_build_object(
        'type','task-progress-revision','taskId',n."taskId",'targetTitle',coalesce(nullif(n."targetTitle",''),t."title"),
        'projectName',coalesce(p."name",''),'targetType',coalesce(n."targetType",''),
        'message','Update progres "'||coalesce(nullif(n."targetTitle",''),t."title")||'" perlu revisi: '||coalesce(n.state->'review'->>'comment',''),
        'icon','arrow-counterclockwise','color','danger','time',coalesce(n.state->'review'->>'createdAt',n."createdAt",'')) END AS item,
      coalesce(n.state->'review'->>'createdAt',n."createdAt",'') AS sort_time
    FROM (
      SELECT latest.*,public.projectflow_task_progress_state(latest."id") AS state
      FROM (
        SELECT DISTINCT ON (u."taskId",u."targetType",u."targetId") u.*
        FROM projectflow_import."TaskProgressUpdates" u
        ORDER BY u."taskId",u."targetType",u."targetId",u."createdAt" DESC,u."id" DESC
      ) latest
    ) n
    JOIN projectflow_import."Tasks" t ON t."id"=n."taskId"
    LEFT JOIN projectflow_import."Projects" p ON p."id"=t."projectId"
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks')
      AND public.projectflow_task_visible_to_user(v_user,t."id")
      AND (n."targetType"<>'subtask' OR public.projectflow_subtask_visible_to_user(v_user,n."targetId"))
      AND ((n.state->>'state'='pending' AND lower(n.state->>'nextReviewerUsername')=lower(v_user.username))
        OR (n.state->>'state'='revision' AND lower(n."submittedByUsername")=lower(v_user.username)))

    UNION ALL

    SELECT jsonb_build_object(
      'type',CASE j."status" WHEN 'assigned' THEN 'job-order-assigned' WHEN 'revision' THEN 'job-order-revision' ELSE 'job-order-active' END,
      'jobOrderId',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(j."title",'Pekerjaan'),
      'scheduledDate',coalesce(j."scheduledDate",''),'finishDate',coalesce(j."finishDate",j."scheduledDate",''),
      'startTime',coalesce(j."startTime",''),'targetTime',coalesce(j."targetTime",''),'status',coalesce(j."status",''),
      'progress',coalesce(j."progress",'0'),'priority',coalesce(j."priority",''),
      'message',CASE j."status" WHEN 'assigned' THEN 'Job Order baru '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' menunggu dikerjakan.'
        WHEN 'revision' THEN 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' dikembalikan untuk revisi.'
        ELSE 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' masih dalam pengerjaan.' END,
      'icon',CASE WHEN j."status"='revision' THEN 'arrow-counterclockwise' ELSE 'clipboard2-check' END,
      'color',CASE WHEN j."status"='revision' THEN 'danger' ELSE 'warning' END,
      'time',coalesce(j."updatedAt",j."createdAt",'')) AS item,
      coalesce(j."updatedAt",j."createdAt",'') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders')
      AND lower(v_user.username)=ANY(public.projectflow_assignee_usernames(j."assignedUsernames",j."assignedTo"))
      AND j."status" IN ('assigned','in-progress','revision')

    UNION ALL

    SELECT jsonb_build_object(
      'type','job-order-approval','jobOrderId',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(j."title",'Pekerjaan'),
      'message','Hasil Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' dari PIC '||coalesce(j."assignedTo",'')||' menunggu persetujuan Anda.',
      'icon','clipboard-check','color','warning','time',coalesce(j."updatedAt",j."createdAt",'')) AS item,
      coalesce(j."updatedAt",j."createdAt",'') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders')
      AND lower(j."status")='awaiting-job-approval'
      AND (('admin'=ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name))
  )
  SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC),'[]'::jsonb) INTO v_items FROM notifications;

  IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN
    SELECT count(*)::integer INTO v_job_active FROM projectflow_import."JobOrders" j
    WHERE lower(v_user.username)=ANY(public.projectflow_assignee_usernames(j."assignedUsernames",j."assignedTo"))
      AND j."status" IN ('assigned','in-progress','revision');
    SELECT count(*)::integer INTO v_job_pending FROM projectflow_import."JobOrders" j
    WHERE lower(j."status")='awaiting-job-approval'
      AND (('admin'=ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name));
    v_result:=v_items||jsonb_build_array(jsonb_build_object('type','job-order-count','count',v_job_active+v_job_pending));
  ELSE
    v_result:=v_items;
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_notifications(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_notifications(jsonb) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
