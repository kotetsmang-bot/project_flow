-- Ringkasan monitor sebelum login. Jalankan sekali di SQL Editor setelah impor
-- dan setelah 03_auth_profiles.sql karena roster publik memakai profil aktif.
BEGIN;

CREATE OR REPLACE FUNCTION projectflow_import.monitor_waktu_wib(v text)
RETURNS timestamp LANGUAGE plpgsql STABLE STRICT SET search_path = '' AS $$
BEGIN
  IF v !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN RETURN NULL; END IF;
  IF v ~ '(Z|[+-][0-9]{2}:?[0-9]{2})$' THEN
    RETURN v::timestamptz AT TIME ZONE 'Asia/Jakarta';
  END IF;
  RETURN v::timestamp;
EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow THEN RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION projectflow_import.monitor_waktu_wib(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.projectflow_monitor()
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $monitor$
WITH RECURSIVE
clock_wib AS (
  SELECT to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYY-MM-DD') AS day,
         to_char(now() AT TIME ZONE 'Asia/Jakarta','HH24:MI') AS hm
),
people AS (
  SELECT lower(trim(username)) AS login, min(full_name) AS name,
         count(*) = 1 AND NOT bool_or(
           lower(concat_ws(',',role,additional_roles))
           ~ '(^|[^[:alnum:]_])(pm|manager|project[ _-]+manager)([^[:alnum:]_]|$)'
         ) AS visible
  FROM public.projectflow_app_users
  WHERE nullif(trim(username),'') IS NOT NULL
    AND lower(trim(coalesce(status,'active')))='active'
  GROUP BY lower(trim(username))
),
projects AS (
  SELECT p.*, regexp_replace(lower(trim(p.status)), '[[:space:]_]+','-','g') AS state
  FROM projectflow_import."Projects" p
  WHERE regexp_replace(lower(trim(p.status)), '[[:space:]_]+','-','g')
        IN ('ready','in-progress','blocked','planning','on-hold','active','ongoing')
),
tasks AS (
  SELECT t.*, u.name AS pic
  FROM projectflow_import."Tasks" t JOIN projects p ON p.id=t."projectId"
  LEFT JOIN people u ON u.login=lower(trim(t."assignedTo"))
  WHERE coalesce(trim(t."assignedTo"),'')='' OR u.visible
),
sub_candidates AS (
  SELECT s.*, u.name AS pic
  FROM projectflow_import."Subtasks" s JOIN tasks t ON t.id=s."taskId"
  LEFT JOIN people u ON u.login=lower(trim(s."assignedTo"))
  WHERE coalesce(trim(s."assignedTo"),'')='' OR u.visible
),
visible_tree(id,task_id) AS (
  SELECT id,"taskId" FROM sub_candidates WHERE coalesce("parentSubtaskId",'')=''
  UNION
  SELECT s.id,s."taskId" FROM sub_candidates s
  JOIN visible_tree parent ON parent.id=s."parentSubtaskId" AND parent.task_id=s."taskId"
),
subs_by_task AS (
  SELECT s."taskId", jsonb_agg(jsonb_build_object(
    'id',s.id,'parentSubtaskId',s."parentSubtaskId",'title',s.text,'assignee',s.pic,
    'startDate',left(s."startDate",10),'dueDate',left(s."dueDate",10),
    'status',CASE WHEN lower(s."isCompleted")='true' THEN 'done'
                  WHEN n.progress>0 THEN 'in-progress' ELSE 'todo' END,
    'progress',CASE WHEN lower(s."isCompleted")='true' THEN 100 ELSE n.progress END,
    'weight',CASE WHEN s.weight ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s.weight::numeric ELSE 1 END
  ) ORDER BY nullif(s."dueDate",''),s.id) AS items
  FROM sub_candidates s JOIN visible_tree tree ON tree.id=s.id AND tree.task_id=s."taskId"
  CROSS JOIN LATERAL (SELECT CASE WHEN s.progress ~ '^[0-9]{1,4}([.][0-9]{1,10})?$'
                                  THEN least(100,s.progress::numeric) ELSE 0 END AS progress) n
  GROUP BY s."taskId"
),
tasks_by_project AS (
  SELECT t."projectId",jsonb_agg(jsonb_build_object(
    'id',t.id,'title',t.title,'assignee',t.pic,'status',t.status,
    'startDate',left(t."startDate",10),'dueDate',left(t."dueDate",10),
    'progress',CASE WHEN t.progress ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,t.progress::numeric)
                    WHEN t.status='done' THEN 100 ELSE 0 END,
    'subtasks',coalesce(s.items,'[]'::jsonb)
  ) ORDER BY (t.status='done'),nullif(t."dueDate",''),t.id) AS items
  FROM tasks t LEFT JOIN subs_by_task s ON s."taskId"=t.id GROUP BY t."projectId"
),
portfolio AS (
  SELECT jsonb_agg(jsonb_build_object(
    'id',p.id,'name',p.name,'status',p.state,'color',p.color,
    'progress',CASE WHEN p.progress ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,p.progress::numeric) ELSE 0 END,
    'startDate',left(p."startDate",10),'endDate',left(p."endDate",10),
    'manager',m.name,'supervisor',sp.name,'tasks',coalesce(t.items,'[]'::jsonb)
  ) ORDER BY CASE p.state WHEN 'blocked' THEN 0 WHEN 'on-hold' THEN 3
                          WHEN 'planning' THEN 2 WHEN 'ready' THEN 2 ELSE 1 END,
             nullif(p."endDate",''),p.id) AS items
  FROM projects p LEFT JOIN tasks_by_project t ON t."projectId"=p.id
  LEFT JOIN people m ON m.login=lower(trim(p.manager))
  LEFT JOIN people sp ON sp.login=lower(trim(p.supervisor))
),
jobs AS (
  SELECT j.*, lower(regexp_replace(trim(j.status),'[[:space:]_]+','-','g')) AS state,
         pic.name AS recipient, issuer.name AS issuer, approver.name AS approver,
         left(j."scheduledDate",10) AS start_day,
         projectflow_import.monitor_waktu_wib(j."createdAt") AS issued,
         projectflow_import.monitor_waktu_wib(coalesce(nullif(j."approvedAt",''),j."updatedAt")) AS completed
  FROM projectflow_import."JobOrders" j
  LEFT JOIN people pic ON pic.login=lower(trim(j."assignedTo"))
  LEFT JOIN people issuer ON issuer.login=lower(trim(j."issuedBy"))
  LEFT JOIN people approver ON approver.login=lower(trim(coalesce(nullif(j."approvedBy",''),j."approverUsername")))
  WHERE coalesce(trim(j."assignedTo"),'')='' OR pic.visible
),
job_list AS (
  SELECT jsonb_agg(jsonb_build_object(
    'jobOrderNo',j."jobOrderNo",'title',j.title,'status',j.state,'priority',j.priority,
    'assignee',j.recipient,'issuedBy',j.issuer,'approver',j.approver,
    'issuedDate',to_char(j.issued,'YYYY-MM-DD'),'issuedTime',to_char(j.issued,'HH24:MI'),
    'scheduledDate',j.start_day,'finishDate',coalesce(nullif(left(j."finishDate",10),''),j.start_day),
    'startTime',left(j."startTime",5),'targetTime',left(j."targetTime",5),
    'progress',CASE WHEN j.progress ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,j.progress::numeric) ELSE 0 END
  ) ORDER BY CASE j.priority WHEN 'high' THEN 0 WHEN 'low' THEN 2 ELSE 1 END,
             coalesce(nullif(j."finishDate",''),j.start_day),nullif(j."targetTime",''),j."jobOrderNo") AS items
  FROM jobs j CROSS JOIN clock_wib c
  WHERE CASE WHEN j.state='done' THEN j.start_day=c.day OR to_char(j.completed,'YYYY-MM-DD')=c.day
             ELSE (coalesce(j.start_day,'')<c.day OR
                  (j.start_day=c.day AND (coalesce(j."startTime",'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR j."startTime"<=c.hm))) END
)
SELECT jsonb_build_object('refreshedAt',now(),'monitorDate',c.day,'monitorTime',c.hm,
       'projects',coalesce(p.items,'[]'::jsonb),'jobOrdersToday',coalesce(j.items,'[]'::jsonb))
FROM clock_wib c CROSS JOIN portfolio p CROSS JOIN job_list j;
$monitor$;
REVOKE ALL ON FUNCTION public.projectflow_monitor() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.projectflow_monitor() TO anon, authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;

WITH monitor AS MATERIALIZED (SELECT public.projectflow_monitor() AS data)
SELECT 'Monitor siap' AS status,
       jsonb_array_length(data->'projects') AS proyek_aktif,
       jsonb_array_length(data->'jobOrdersToday') AS job_terpantau
FROM monitor;
