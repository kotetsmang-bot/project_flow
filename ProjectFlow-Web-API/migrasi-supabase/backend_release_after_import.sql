-- ProjectFlow backend release bundle.
-- Run only after the imported projectflow_import snapshot has completed.
-- This file does not delete or re-import business data.
-- Order: auth profiles, monitor, then API 04-19.


-- ===== BEGIN SOURCE: 03_auth_profiles.sql =====
-- Profil autentikasi ProjectFlow.
-- Tabel ini menyimpan direktori akun hasil impor di sisi server saja.
-- Jalankan setelah impor projectflow_import selesai dan sebelum 02_monitor.sql.
BEGIN;

CREATE TABLE IF NOT EXISTS public.projectflow_app_users (
  legacy_user_id text PRIMARY KEY,
  username text NOT NULL,
  email text,
  full_name text NOT NULL DEFAULT '',
  department text NOT NULL DEFAULT '',
  position text NOT NULL DEFAULT '',
  phone text NOT NULL DEFAULT '',
  role text NOT NULL DEFAULT '',
  additional_roles text NOT NULL DEFAULT '[]',
  avatar text NOT NULL DEFAULT '',
  status text NOT NULL DEFAULT 'inactive',
  password_reset_required boolean NOT NULL DEFAULT true,
  auth_user_id uuid UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL,
  imported_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT projectflow_app_users_username_nonempty CHECK (length(trim(username)) > 0)
);

ALTER TABLE public.projectflow_app_users
  ADD COLUMN IF NOT EXISTS password_reset_required boolean NOT NULL DEFAULT true;
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS department text NOT NULL DEFAULT '';
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS position text NOT NULL DEFAULT '';
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS phone text NOT NULL DEFAULT '';

CREATE UNIQUE INDEX IF NOT EXISTS projectflow_app_users_username_ci
  ON public.projectflow_app_users (lower(username));

ALTER TABLE public.projectflow_app_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.projectflow_app_users FROM PUBLIC, anon, authenticated;
GRANT SELECT, UPDATE ON TABLE public.projectflow_app_users TO service_role;

INSERT INTO public.projectflow_app_users (
  legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status
)
SELECT
  trim(u."id"),
  lower(trim(u."username")),
  nullif(lower(trim(u."email")), ''),
  coalesce(u."fullName", ''),
  coalesce(u."department", ''),
  coalesce(u."position", ''),
  coalesce(u."phone", ''),
  lower(trim(coalesce(u."role", ''))),
  coalesce(nullif(trim(u."additionalRoles"), ''), '[]'),
  coalesce(u."avatar", ''),
  lower(trim(coalesce(u."status", 'inactive')))
FROM projectflow_import."Users" AS u
WHERE nullif(trim(u."id"), '') IS NOT NULL
  AND nullif(trim(u."username"), '') IS NOT NULL
ON CONFLICT (legacy_user_id) DO UPDATE SET
  username = EXCLUDED.username,
  email = EXCLUDED.email,
  full_name = EXCLUDED.full_name,
  department = EXCLUDED.department,
  position = EXCLUDED.position,
  phone = EXCLUDED.phone,
  role = EXCLUDED.role,
  additional_roles = EXCLUDED.additional_roles,
  avatar = EXCLUDED.avatar,
  status = EXCLUDED.status,
  imported_at = now();

-- Nonaktifkan profil lama yang sudah tidak ada lagi pada snapshot Users terbaru.
UPDATE public.projectflow_app_users AS profile
SET status = 'inactive', imported_at = now()
WHERE NOT EXISTS (
  SELECT 1 FROM projectflow_import."Users" AS source
  WHERE trim(source."id") = profile.legacy_user_id
);

NOTIFY pgrst, 'reload schema';
COMMIT;

-- Pemeriksaan aman: hanya jumlah akun dan jumlah akun aktif tanpa data identitas.
SELECT count(*) AS akun_terimpor,
       count(*) FILTER (WHERE status = 'active') AS akun_aktif,
       count(*) FILTER (WHERE email IS NULL) AS akun_tanpa_email,
       count(*) FILTER (WHERE password_reset_required) AS perlu_password_baru
FROM public.projectflow_app_users;

-- ===== END SOURCE: 03_auth_profiles.sql =====


-- ===== BEGIN SOURCE: 02_monitor.sql =====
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

-- ===== END SOURCE: 02_monitor.sql =====


-- ===== BEGIN SOURCE: 04_core_read_api.sql =====
-- API baca inti untuk aplikasi Supabase: akun, proyek, task, dan subtask.
-- Jalankan setelah 03_auth_profiles.sql. Seluruh tabel impor tetap tertutup bagi klien.
BEGIN;

-- Indeks untuk pencarian daftar kerja per proyek dan PIC.
CREATE INDEX IF NOT EXISTS projectflow_tasks_project_start_idx
  ON projectflow_import."Tasks" ("projectId", "startDate", "title");
CREATE INDEX IF NOT EXISTS projectflow_tasks_assignee_lower_idx
  ON projectflow_import."Tasks" (lower("assignedTo"));
CREATE INDEX IF NOT EXISTS projectflow_subtasks_task_due_idx
  ON projectflow_import."Subtasks" ("taskId", "dueDate");
CREATE INDEX IF NOT EXISTS projectflow_subtasks_assignee_lower_idx
  ON projectflow_import."Subtasks" (lower("assignedTo"));
CREATE INDEX IF NOT EXISTS projectflow_subtasks_parent_idx
  ON projectflow_import."Subtasks" ("parentSubtaskId");

CREATE OR REPLACE FUNCTION public.projectflow_normalize_role(value text)
RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE regexp_replace(lower(trim(coalesce(value, ''))), '\s+', '_', 'g')
    WHEN 'admin' THEN 'admin' WHEN 'administrator' THEN 'admin'
    WHEN 'director' THEN 'director' WHEN 'direksi' THEN 'director' WHEN 'direktur' THEN 'director'
    WHEN 'manager' THEN 'project_manager' WHEN 'project_manager' THEN 'project_manager' WHEN 'pm' THEN 'project_manager'
    WHEN 'supervisor' THEN 'supervisor' WHEN 'supervisi' THEN 'supervisor' WHEN 'spv' THEN 'supervisor'
    WHEN 'coordinator' THEN 'coordinator' WHEN 'koordinator' THEN 'coordinator' WHEN 'cordinator' THEN 'coordinator'
    WHEN 'warehouse' THEN 'warehouse' WHEN 'gudang' THEN 'warehouse' WHEN 'logistik' THEN 'warehouse'
    WHEN 'rnd' THEN 'rnd' WHEN 'r&d' THEN 'rnd' WHEN 'research_development' THEN 'rnd'
    WHEN 'research_and_development' THEN 'rnd' WHEN 'engineering' THEN 'rnd' WHEN 'engineer' THEN 'rnd'
    WHEN 'engineering_staff' THEN 'rnd'
    WHEN 'technician' THEN 'technician' WHEN 'teknisi' THEN 'technician' WHEN 'user' THEN 'technician' WHEN 'staff' THEN 'technician'
    ELSE '' END
$$;

CREATE OR REPLACE FUNCTION public.projectflow_role_list(primary_role text, extra_roles text)
RETURNS text[]
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT coalesce(array_agg(DISTINCT normalized_role) FILTER (WHERE normalized_role <> ''), ARRAY[]::text[])
  FROM (
    SELECT public.projectflow_normalize_role(raw_role) AS normalized_role
    FROM unnest(
      ARRAY[coalesce(primary_role, '')] ||
      regexp_split_to_array(regexp_replace(coalesce(extra_roles, ''), '[\[\]"]', '', 'g'), '\s*,\s*')
    ) AS source(raw_role)
  ) AS normalized
$$;

REVOKE ALL ON FUNCTION public.projectflow_normalize_role(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_role_list(text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.projectflow_get_workflow_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_account public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_modules text[] := ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','users','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings'];
  v_enabled text[] := ARRAY[]::text[];
  v_role text;
  v_role_modules text[];
  v_has_overrides boolean;
  v_portfolio boolean;
  v_warehouse_only boolean;
  v_can_manage_tasks boolean;
  v_menu_permissions text[];
  v_task_menu boolean;
  v_users jsonb := '[]'::jsonb;
  v_projects jsonb := '[]'::jsonb;
  v_tasks jsonb := '[]'::jsonb;
  v_project_tasks jsonb := '[]'::jsonb;
  v_subtasks jsonb := '[]'::jsonb;
BEGIN
  SELECT * INTO v_account
  FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun tidak aktif atau sesi tidak terhubung.' USING ERRCODE = '42501'; END IF;

  v_roles := public.projectflow_role_list(v_account.role, v_account.additional_roles);
  v_portfolio := v_roles && ARRAY['admin','director','project_manager'];
  v_warehouse_only := 'warehouse' = ANY(v_roles) AND cardinality(v_roles) = 1;
  v_can_manage_tasks := v_roles && ARRAY['admin','project_manager','supervisor','coordinator'];

  FOREACH v_role IN ARRAY v_roles LOOP
    SELECT EXISTS (
      SELECT 1 FROM projectflow_import."RoleMenuPermissions" permission
      WHERE lower(trim(permission."role")) = v_role
    ) INTO v_has_overrides;
    IF v_has_overrides THEN
      SELECT coalesce(array_agg(DISTINCT permission."module"), ARRAY[]::text[])
      INTO v_role_modules
      FROM projectflow_import."RoleMenuPermissions" permission
      WHERE lower(trim(permission."role")) = v_role
        AND lower(trim(permission."enabled")) = 'true';
    ELSE
      v_role_modules := CASE v_role
        WHEN 'admin' THEN v_modules
        WHEN 'director' THEN ARRAY['dashboard','projects','reports','monitoring','job-orders','field-forms']
        WHEN 'project_manager' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings']
        WHEN 'supervisor' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']
        WHEN 'coordinator' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']
        WHEN 'technician' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']
        WHEN 'rnd' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']
        WHEN 'warehouse' THEN ARRAY['dashboard','projects','reports','materials','field-forms','help','roadmap']
        ELSE ARRAY[]::text[] END;
    END IF;
    v_enabled := v_enabled || coalesce(v_role_modules, ARRAY[]::text[]);
  END LOOP;
  v_enabled := array_append(array_append(array_append(v_enabled, 'dashboard'), 'projects'), 'reports');
  SELECT coalesce(array_agg(module_name ORDER BY array_position(v_modules, module_name)), ARRAY[]::text[])
  INTO v_menu_permissions
  FROM (SELECT DISTINCT unnest(v_enabled) AS module_name) enabled
  WHERE module_name = ANY(v_modules);

  v_task_menu := v_menu_permissions && ARRAY['projects','monitoring','my-tasks','kanban','calendar','reports'];

  IF NOT v_warehouse_only THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', p."id", 'name', p."name", 'description', p."description",
      'startDate', p."startDate", 'endDate', p."endDate", 'status', p."status",
      'priority', p."priority", 'manager', p."manager", 'members', p."members",
      'progress', CASE WHEN p."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, p."progress"::numeric) ELSE 0 END,
      'color', p."color", 'createdAt', p."createdAt", 'customerName', p."customerName",
      'contractNumber', p."contractNumber", 'clientPic', p."clientPic", 'sponsor', p."sponsor",
      'supervisor', p."supervisor", 'requestedBudget', CASE WHEN v_portfolio THEN p."requestedBudget" ELSE '' END,
      'requiredResources', CASE WHEN v_portfolio THEN p."requiredResources" ELSE '' END,
      'closedAt', p."closedAt", 'preArchiveStatus', p."preArchiveStatus"
    ) ORDER BY p."name"), '[]'::jsonb)
    INTO v_projects FROM projectflow_import."Projects" p;
  END IF;

  IF v_task_menu THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', u.legacy_user_id, 'username', u.username, 'fullName', u.full_name, 'avatar', u.avatar,
      'position', u.position, 'role', public.projectflow_normalize_role(u.role),
      'additionalRoles', public.projectflow_role_list(u.role, u.additional_roles),
      'department', u.department, 'status', u.status, 'createdAt', u.imported_at::text,
      'email', CASE WHEN 'team' = ANY(v_menu_permissions) OR 'users' = ANY(v_menu_permissions) THEN coalesce(u.email,'') ELSE '' END,
      'phone', CASE WHEN 'team' = ANY(v_menu_permissions) OR 'users' = ANY(v_menu_permissions) THEN u.phone ELSE '' END
    ) ORDER BY u.full_name), '[]'::jsonb)
    INTO v_users FROM public.projectflow_app_users u
    WHERE lower(trim(coalesce(u.status, 'active'))) = 'active';

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', t."id", 'projectId', t."projectId", 'title', t."title", 'description', t."description",
      'assignedTo', t."assignedTo", 'status', t."status", 'priority', t."priority",
      'dueDate', t."dueDate", 'startDate', t."startDate", 'createdAt', t."createdAt",
      'taskType', t."taskType", 'milestone', t."milestone", 'progress',
      CASE WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, t."progress"::numeric)
           WHEN lower(t."status") = 'done' THEN 100 ELSE 0 END,
      'coordinator', t."coordinator", 'approvedBy', t."approvedBy", 'approvedAt', t."approvedAt",
      'approvalNote', t."approvalNote", 'updatedAt', t."updatedAt", 'completionNote', t."completionNote"
    ) ORDER BY nullif(t."startDate", ''), t."title"), '[]'::jsonb)
    INTO v_project_tasks
    FROM projectflow_import."Tasks" t
    WHERE v_portfolio OR NOT EXISTS (
      SELECT 1 FROM public.projectflow_app_users manager_user
      WHERE lower(manager_user.username) = lower(trim(t."assignedTo"))
        AND 'project_manager' = ANY(public.projectflow_role_list(manager_user.role, manager_user.additional_roles))
    );

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', t."id", 'projectId', t."projectId", 'title', t."title", 'description', t."description",
      'assignedTo', t."assignedTo", 'status', t."status", 'priority', t."priority",
      'dueDate', t."dueDate", 'startDate', t."startDate", 'createdAt', t."createdAt",
      'taskType', t."taskType", 'milestone', t."milestone", 'progress',
      CASE WHEN t."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, t."progress"::numeric)
           WHEN lower(t."status") = 'done' THEN 100 ELSE 0 END,
      'coordinator', t."coordinator", 'updatedAt', t."updatedAt"
    ) ORDER BY nullif(t."dueDate", ''), t."title"), '[]'::jsonb)
    INTO v_tasks
    FROM projectflow_import."Tasks" t
    WHERE (t."assignedTo" = v_account.username OR t."coordinator" = v_account.username OR EXISTS (
        SELECT 1 FROM projectflow_import."Subtasks" delegated
        WHERE delegated."taskId" = t."id" AND delegated."assignedTo" = v_account.username
      ))
      AND (v_portfolio OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user
        WHERE lower(manager_user.username) = lower(trim(t."assignedTo"))
          AND 'project_manager' = ANY(public.projectflow_role_list(manager_user.role, manager_user.additional_roles))
      ));

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', s."id", 'taskId', s."taskId", 'parentSubtaskId', s."parentSubtaskId",
      'text', s."text", 'assignedTo', s."assignedTo", 'isCompleted', lower(s."isCompleted") = 'true',
      'progress', CASE WHEN lower(s."isCompleted") = 'true' THEN 100
                       WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END,
      'weight', CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END,
      'startDate', s."startDate", 'dueDate', s."dueDate", 'createdAt', s."createdAt",
      'updatedAt', s."updatedAt", 'parentTaskTitle', t."title", 'projectId', t."projectId"
    ) ORDER BY nullif(s."dueDate", ''), s."text"), '[]'::jsonb)
    INTO v_subtasks
    FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id" = s."taskId"
    WHERE s."assignedTo" = v_account.username
      AND (v_portfolio OR (
        NOT EXISTS (SELECT 1 FROM public.projectflow_app_users m WHERE lower(m.username) = lower(trim(t."assignedTo")) AND 'project_manager' = ANY(public.projectflow_role_list(m.role, m.additional_roles)))
        AND NOT EXISTS (SELECT 1 FROM public.projectflow_app_users m WHERE lower(m.username) = lower(trim(s."assignedTo")) AND 'project_manager' = ANY(public.projectflow_role_list(m.role, m.additional_roles)))
      ));
  END IF;

  RETURN jsonb_build_object(
    'actor', jsonb_build_object('id', v_account.legacy_user_id, 'username', v_account.username,
      'role', public.projectflow_normalize_role(v_account.role), 'roles', v_roles, 'fullName', v_account.full_name),
    'roles', jsonb_build_object(
      'canReview', false, 'canManageProjects', v_roles && ARRAY['admin','project_manager'],
      'canManageTasks', v_can_manage_tasks, 'canManageUsers', 'admin' = ANY(v_roles),
      'canManageRoleMenus', v_roles && ARRAY['admin','project_manager'], 'canCreateFieldForms', false
    ),
    'menuPermissions', to_jsonb(v_menu_permissions),
    'menuModules', to_jsonb(array_remove(array_remove(v_modules, 'users'), 'role-settings')),
    'approvals', '[]'::jsonb,
    'projects', v_projects,
    'users', CASE WHEN v_warehouse_only THEN '[]'::jsonb ELSE v_users END,
    'tasks', v_tasks,
    'projectTasks', v_project_tasks,
    'mySubtasks', v_subtasks
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_get_subtasks(p_task_id text)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_account public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_portfolio boolean;
BEGIN
  SELECT * INTO v_account FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun tidak aktif atau sesi tidak terhubung.' USING ERRCODE = '42501'; END IF;
  v_roles := public.projectflow_role_list(v_account.role, v_account.additional_roles);
  v_portfolio := v_roles && ARRAY['admin','director','project_manager'];
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', s."id", 'taskId', s."taskId", 'parentSubtaskId', s."parentSubtaskId", 'text', s."text",
      'assignedTo', s."assignedTo", 'isCompleted', lower(s."isCompleted") = 'true',
      'progress', CASE WHEN lower(s."isCompleted") = 'true' THEN 100
                       WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END,
      'weight', CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END,
      'startDate', s."startDate", 'dueDate', s."dueDate", 'createdAt', s."createdAt", 'updatedAt', s."updatedAt"
    ) ORDER BY nullif(s."startDate", ''), nullif(s."dueDate", ''), s."text"), '[]'::jsonb)
    FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id" = s."taskId"
    WHERE s."taskId" = p_task_id
      AND (v_portfolio OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user
        WHERE lower(manager_user.username) = lower(trim(t."assignedTo"))
          AND 'project_manager' = ANY(public.projectflow_role_list(manager_user.role, manager_user.additional_roles))
      ))
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_get_subtasks_batch(p_task_ids text[])
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_account public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_portfolio boolean;
BEGIN
  SELECT * INTO v_account FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun tidak aktif atau sesi tidak terhubung.' USING ERRCODE = '42501'; END IF;
  v_roles := public.projectflow_role_list(v_account.role, v_account.additional_roles);
  v_portfolio := v_roles && ARRAY['admin','director','project_manager'];
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id', s."id", 'taskId', s."taskId", 'parentSubtaskId', s."parentSubtaskId", 'text', s."text",
      'assignedTo', s."assignedTo", 'isCompleted', lower(s."isCompleted") = 'true',
      'progress', CASE WHEN lower(s."isCompleted") = 'true' THEN 100
                       WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END,
      'weight', CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END,
      'startDate', s."startDate", 'dueDate', s."dueDate", 'createdAt', s."createdAt", 'updatedAt', s."updatedAt"
    ) ORDER BY s."taskId", nullif(s."startDate", ''), nullif(s."dueDate", ''), s."text"), '[]'::jsonb)
    FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id" = s."taskId"
    WHERE s."taskId" = ANY(coalesce(p_task_ids, ARRAY[]::text[]))
      AND (v_portfolio OR NOT EXISTS (
        SELECT 1 FROM public.projectflow_app_users manager_user
        WHERE lower(manager_user.username) = lower(trim(t."assignedTo"))
          AND 'project_manager' = ANY(public.projectflow_role_list(manager_user.role, manager_user.additional_roles))
      ))
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.projectflow_get_workflow_data(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_get_subtasks(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_get_subtasks_batch(text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_workflow_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_subtasks(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_subtasks_batch(text[]) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;

-- ===== END SOURCE: 04_core_read_api.sql =====


-- ===== BEGIN SOURCE: 05_core_write_api.sql =====
-- Operasi tulis inti ProjectFlow. Jalankan sesudah 03_auth_profiles.sql dan 04_core_read_api.sql.
-- Fungsi menerima sesi Supabase pengguna; tabel impor tetap tidak dapat ditulis langsung oleh browser.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_project_member_list(p_members text)
RETURNS text[] LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_json jsonb;
BEGIN
  v_json := coalesce(nullif(trim(p_members), ''), '[]')::jsonb;
  IF jsonb_typeof(v_json) = 'array' THEN
    RETURN ARRAY(SELECT jsonb_array_elements_text(v_json));
  END IF;
  RETURN ARRAY[]::text[];
EXCEPTION WHEN others THEN
  RETURN ARRAY[]::text[];
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_project(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_manager public.projectflow_app_users%ROWTYPE;
  v_supervisor public.projectflow_app_users%ROWTYPE; v_members text[]; v_id text; v_project jsonb;
  v_start text; v_end text; v_priority text; v_color text; v_budget numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat membuat proyek.' USING ERRCODE='42501'; END IF;
  IF trim(coalesce(p_data->>'name',''))='' OR length(trim(p_data->>'name'))>200 THEN RAISE EXCEPTION 'Nama proyek wajib diisi (maksimal 200 karakter).'; END IF;
  v_start:=p_data->>'startDate'; v_end:=p_data->>'endDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_end,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_end::date<v_start::date THEN RAISE EXCEPTION 'Rentang tanggal proyek tidak valid.'; END IF;
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas proyek tidak valid.'; END IF;
  v_color:=coalesce(nullif(p_data->>'color',''),'#4361ee');
  IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna proyek tidak valid.'; END IF;
  BEGIN v_budget:=coalesce(nullif(p_data->>'requestedBudget','')::numeric,0); EXCEPTION WHEN others THEN RAISE EXCEPTION 'Estimasi anggaran tidak valid.'; END;
  IF v_budget<0 THEN RAISE EXCEPTION 'Estimasi anggaran tidak boleh negatif.'; END IF;
  SELECT * INTO v_manager FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(nullif(p_data->>'manager',''),v_user.username)) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_manager.role,v_manager.additional_roles) && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'PIC proyek harus Admin atau Project Manager aktif.'; END IF;
  SELECT * INTO v_supervisor FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'supervisor','')) AND status='active';
  IF NOT FOUND OR NOT ('supervisor'=ANY(public.projectflow_role_list(v_supervisor.role,v_supervisor.additional_roles))) THEN RAISE EXCEPTION 'Pilih Supervisor aktif.'; END IF;
  IF jsonb_typeof(p_data->'members')='array' THEN
    SELECT coalesce(array_agg(DISTINCT lower(value)),ARRAY[]::text[]) INTO v_members FROM jsonb_array_elements_text(p_data->'members') AS valueset(value);
  ELSE v_members:=ARRAY[lower(v_user.username)]; END IF;
  v_members:=ARRAY(SELECT DISTINCT m FROM unnest(v_members || ARRAY[lower(v_manager.username),lower(v_supervisor.username)]) m WHERE m<>'');
  IF EXISTS (SELECT 1 FROM unnest(v_members) m WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=m AND u.status='active')) THEN RAISE EXCEPTION 'Semua anggota proyek harus akun aktif.'; END IF;
  v_id:=gen_random_uuid()::text;
  INSERT INTO projectflow_import."Projects" ("id","name","description","startDate","endDate","status","priority","manager","members","progress","color","createdAt","customerName","contractNumber","clientPic","sponsor","supervisor","requestedBudget","requiredResources")
  VALUES (v_id,trim(p_data->>'name'),coalesce(p_data->>'description',''),v_start,v_end,'ready',v_priority,v_manager.username,to_jsonb(v_members)::text,'0',v_color,now()::text,coalesce(p_data->>'customerName',''),coalesce(p_data->>'contractNumber',''),coalesce(p_data->>'clientPic',''),coalesce(p_data->>'sponsor',''),v_supervisor.username,v_budget::text,coalesce(p_data->>'requiredResources',''));
  SELECT to_jsonb(p) INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_id;
  RETURN jsonb_build_object('success',true,'id',v_id,'project',v_project,'message','Proyek dibuat dan siap digunakan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_project(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_manager public.projectflow_app_users%ROWTYPE; v_supervisor public.projectflow_app_users%ROWTYPE; v_members text[]; v_is_team_supervisor boolean; v_start text; v_end text; v_priority text; v_color text; v_budget numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor']) THEN RAISE EXCEPTION 'Role ini tidak dapat mengubah proyek.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
  v_is_team_supervisor:='supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username AND NOT (v_roles && ARRAY['admin','project_manager']);
  IF 'supervisor'=ANY(v_roles) AND NOT (v_roles && ARRAY['admin','project_manager']) AND NOT v_is_team_supervisor THEN RAISE EXCEPTION 'Hanya Supervisor penanggung jawab proyek yang dapat mengatur proyek ini.' USING ERRCODE='42501'; END IF;
  IF v_is_team_supervisor AND (p_data - 'members' - 'sessionToken') <> '{}'::jsonb THEN RAISE EXCEPTION 'Supervisor hanya dapat memperbarui anggota tim proyek.'; END IF;
  v_start:=coalesce(p_data->>'startDate',v_project."startDate"); v_end:=coalesce(p_data->>'endDate',v_project."endDate");
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_end,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_end::date<v_start::date THEN RAISE EXCEPTION 'Rentang tanggal proyek tidak valid.'; END IF;
  v_priority:=coalesce(p_data->>'priority',v_project."priority"); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas proyek tidak valid.'; END IF;
  v_color:=coalesce(p_data->>'color',v_project."color"); IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna proyek tidak valid.'; END IF;
  IF p_data ? 'manager' THEN
    SELECT * INTO v_manager FROM public.projectflow_app_users WHERE lower(username)=lower(p_data->>'manager') AND status='active';
    IF NOT FOUND OR NOT (public.projectflow_role_list(v_manager.role,v_manager.additional_roles) && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'PIC proyek harus Admin atau Project Manager aktif.'; END IF;
  END IF;
  IF p_data ? 'supervisor' THEN
    SELECT * INTO v_supervisor FROM public.projectflow_app_users WHERE lower(username)=lower(p_data->>'supervisor') AND status='active';
    IF NOT FOUND OR NOT ('supervisor'=ANY(public.projectflow_role_list(v_supervisor.role,v_supervisor.additional_roles))) THEN RAISE EXCEPTION 'Supervisor proyek harus pengguna aktif.'; END IF;
  END IF;
  IF p_data ? 'members' THEN
    IF jsonb_typeof(p_data->'members')<>'array' THEN RAISE EXCEPTION 'Daftar anggota proyek tidak valid.'; END IF;
    SELECT coalesce(array_agg(DISTINCT lower(value)),ARRAY[]::text[]) INTO v_members FROM jsonb_array_elements_text(p_data->'members') AS valueset(value);
    IF EXISTS (SELECT 1 FROM unnest(v_members) m WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=m AND u.status='active')) THEN RAISE EXCEPTION 'Anggota proyek harus merupakan pengguna aktif.'; END IF;
    v_members:=ARRAY(SELECT DISTINCT m FROM unnest(v_members || ARRAY[lower(coalesce(p_data->>'manager',v_project."manager")),lower(coalesce(p_data->>'supervisor',v_project."supervisor"))]) m WHERE m<>'');
  END IF;
  IF p_data ? 'requestedBudget' THEN BEGIN v_budget:=coalesce(nullif(p_data->>'requestedBudget','')::numeric,0); EXCEPTION WHEN others THEN RAISE EXCEPTION 'Estimasi anggaran tidak valid.'; END; IF v_budget<0 THEN RAISE EXCEPTION 'Estimasi anggaran tidak boleh negatif.'; END IF; ELSE v_budget:=coalesce(nullif(v_project."requestedBudget",'')::numeric,0); END IF;
  UPDATE projectflow_import."Projects" SET
    "name"=CASE WHEN p_data ? 'name' THEN trim(p_data->>'name') ELSE v_project."name" END,
    "description"=CASE WHEN p_data ? 'description' THEN p_data->>'description' ELSE v_project."description" END,
    "startDate"=v_start,"endDate"=v_end,"priority"=v_priority,"color"=v_color,
    "manager"=CASE WHEN p_data ? 'manager' THEN v_manager.username ELSE v_project."manager" END,
    "supervisor"=CASE WHEN p_data ? 'supervisor' THEN v_supervisor.username ELSE v_project."supervisor" END,
    "members"=CASE WHEN p_data ? 'members' THEN to_jsonb(v_members)::text ELSE v_project."members" END,
    "customerName"=CASE WHEN p_data ? 'customerName' THEN p_data->>'customerName' ELSE v_project."customerName" END,
    "contractNumber"=CASE WHEN p_data ? 'contractNumber' THEN p_data->>'contractNumber' ELSE v_project."contractNumber" END,
    "clientPic"=CASE WHEN p_data ? 'clientPic' THEN p_data->>'clientPic' ELSE v_project."clientPic" END,
    "sponsor"=CASE WHEN p_data ? 'sponsor' THEN p_data->>'sponsor' ELSE v_project."sponsor" END,
    "requestedBudget"=CASE WHEN p_data ? 'requestedBudget' THEN v_budget::text ELSE v_project."requestedBudget" END,
    "requiredResources"=CASE WHEN p_data ? 'requiredResources' THEN p_data->>'requiredResources' ELSE v_project."requiredResources" END,
    "status"=CASE WHEN v_project."status"='pending-approval' THEN 'ready' ELSE v_project."status" END
  WHERE "id"=p_id;
  RETURN jsonb_build_object('success',true,'id',p_id,'message','Data proyek berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_task(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_assignee public.projectflow_app_users%ROWTYPE; v_coordinator public.projectflow_app_users%ROWTYPE; v_task jsonb; v_id text; v_status text; v_priority text; v_type text; v_start text; v_due text; v_task_members text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=p_data->>'projectId';
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) OR ('coordinator'=ANY(v_roles) AND v_user.username=ANY(public.projectflow_project_member_list(v_project."members")))) THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat Task pada proyek ini.' USING ERRCODE='42501'; END IF;
  IF trim(coalesce(p_data->>'title',''))='' OR length(trim(p_data->>'title'))>200 THEN RAISE EXCEPTION 'Judul Task wajib diisi (maksimal 200 karakter).'; END IF;
  v_start:=p_data->>'startDate'; v_due:=p_data->>'dueDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Task tidak valid.'; END IF;
  v_status:=coalesce(nullif(p_data->>'status',''),'todo'); IF v_status NOT IN ('todo','in-progress') THEN RAISE EXCEPTION 'Task baru harus dimulai dari To Do atau In Progress.'; END IF;
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium'); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Task tidak valid.'; END IF;
  v_type:=coalesce(nullif(p_data->>'taskType',''),'project_management');
  IF v_type NOT IN ('project_management','survey_engineering','procurement_warehouse','production_assembly','installation','software_integration','testing_commissioning','handover_documentation','maintenance_support') THEN RAISE EXCEPTION 'Pilih Workstream Task yang tersedia.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'assignedTo','')) AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'PIC tidak ditemukan atau akunnya tidak aktif.'; END IF;
  SELECT * INTO v_coordinator FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'coordinator','')) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_coordinator.role,v_coordinator.additional_roles) && ARRAY['project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Penanggung jawab Task harus Manager, Supervisor, atau Koordinator aktif.'; END IF;
  v_task_members:=public.projectflow_project_member_list(v_project."members") || ARRAY[lower(v_project."manager"),lower(v_project."supervisor")];
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND (NOT (lower(v_assignee.username)=ANY(v_task_members)) OR NOT (lower(v_coordinator.username)=ANY(v_task_members))) THEN RAISE EXCEPTION 'PIC dan penanggung jawab Task harus menjadi anggota tim proyek.'; END IF;
  v_id:=gen_random_uuid()::text;
  INSERT INTO projectflow_import."Tasks" ("id","projectId","title","description","assignedTo","status","priority","dueDate","startDate","createdAt","completionNote","evidenceUrl","evidenceFileId","evidenceFileName","evidenceMimeType","evidenceFileUrl","evidencePreviewUrl","taskType","milestone","progress","updatedAt","coordinator","approvedBy","approvedAt","approvalNote","approvalEvidenceUrl","approvalEvidenceFileId","approvalEvidenceFileName","approvalEvidenceMimeType","approvalEvidenceFileUrl","approvalEvidencePreviewUrl")
  VALUES (v_id,v_project."id",trim(p_data->>'title'),coalesce(p_data->>'description',''),v_assignee.username,v_status,v_priority,v_due,v_start,now()::text,'','','','','','','',v_type,coalesce(p_data->>'milestone',''),'0',now()::text,v_coordinator.username,'','','','','','','','','');
  SELECT to_jsonb(t) INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_id;
  RETURN jsonb_build_object('success',true,'id',v_id,'task',v_task,'message','Task berhasil dibuat.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_task(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record; v_target_project record; v_assignee public.projectflow_app_users%ROWTYPE; v_coordinator public.projectflow_app_users%ROWTYPE; v_members text[]; v_assignee_name text; v_coordinator_name text; v_start text; v_due text; v_priority text; v_type text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF 'director'=ANY(v_roles) OR NOT (v_roles && ARRAY['admin','project_manager','supervisor']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah Task.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT ('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah metadata Task ini.' USING ERRCODE='42501'; END IF;
  IF p_data ? 'status' AND (coalesce(p_data->>'status','') NOT IN ('todo','in-progress') AND p_data->>'status' IS DISTINCT FROM v_task."status") THEN RAISE EXCEPTION 'Status review dan selesai harus diperbarui melalui alur progres Task.'; END IF;
  IF p_data ? 'title' AND (trim(coalesce(p_data->>'title',''))='' OR length(trim(p_data->>'title'))>200) THEN RAISE EXCEPTION 'Judul Task wajib diisi (maksimal 200 karakter).'; END IF;
  SELECT * INTO v_target_project FROM projectflow_import."Projects" p WHERE p."id"=coalesce(p_data->>'projectId',v_task."projectId");
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tujuan tidak ditemukan.'; END IF;
  IF 'supervisor'=ANY(v_roles) AND NOT (v_roles && ARRAY['admin','project_manager']) AND v_target_project."supervisor"<>v_user.username THEN RAISE EXCEPTION 'Task hanya dapat dipindahkan ke proyek yang Anda tangani.' USING ERRCODE='42501'; END IF;
  v_start:=coalesce(p_data->>'startDate',v_task."startDate"); v_due:=coalesce(p_data->>'dueDate',v_task."dueDate");
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Task tidak valid.'; END IF;
  v_priority:=coalesce(p_data->>'priority',v_task."priority"); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Task tidak valid.'; END IF;
  v_type:=coalesce(p_data->>'taskType',v_task."taskType"); IF v_type NOT IN ('project_management','survey_engineering','procurement_warehouse','production_assembly','installation','software_integration','testing_commissioning','handover_documentation','maintenance_support') THEN RAISE EXCEPTION 'Pilih Workstream Task yang tersedia.'; END IF;
  v_assignee_name:=v_task."assignedTo";
  IF p_data ? 'assignedTo' THEN
    SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(p_data->>'assignedTo')) AND status='active';
    IF NOT FOUND OR trim(coalesce(p_data->>'assignedTo',''))='' THEN RAISE EXCEPTION 'PIC Task harus pengguna aktif.'; END IF;
    v_assignee_name:=v_assignee.username;
  END IF;
  v_coordinator_name:=coalesce(v_task."coordinator",'');
  IF p_data ? 'coordinator' THEN
    v_coordinator_name:=lower(trim(coalesce(p_data->>'coordinator','')));
    IF v_coordinator_name<>'' THEN
      SELECT * INTO v_coordinator FROM public.projectflow_app_users WHERE lower(username)=v_coordinator_name AND status='active';
      IF NOT FOUND OR NOT (public.projectflow_role_list(v_coordinator.role,v_coordinator.additional_roles) && ARRAY['project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Penanggung jawab Task harus Manager, Supervisor, atau Koordinator aktif.'; END IF;
      v_coordinator_name:=v_coordinator.username;
    END IF;
  END IF;
  v_members:=public.projectflow_project_member_list(v_target_project."members") || ARRAY[lower(v_target_project."manager"),lower(v_target_project."supervisor")];
  IF cardinality(public.projectflow_project_member_list(v_target_project."members"))>0 AND ((p_data ? 'assignedTo' AND NOT (lower(v_assignee_name)=ANY(v_members))) OR (p_data ? 'coordinator' AND v_coordinator_name<>'' AND NOT (lower(v_coordinator_name)=ANY(v_members)))) THEN RAISE EXCEPTION 'PIC dan penanggung jawab Task harus menjadi anggota tim proyek.'; END IF;
  UPDATE projectflow_import."Tasks" SET "projectId"=v_target_project."id","title"=CASE WHEN p_data ? 'title' THEN trim(p_data->>'title') ELSE v_task."title" END,
    "description"=CASE WHEN p_data ? 'description' THEN p_data->>'description' ELSE v_task."description" END,
    "assignedTo"=v_assignee_name,"coordinator"=v_coordinator_name,"status"=CASE WHEN p_data ? 'status' THEN p_data->>'status' ELSE v_task."status" END,
    "priority"=v_priority,"startDate"=v_start,"dueDate"=v_due,
    "taskType"=v_type,"milestone"=CASE WHEN p_data ? 'milestone' THEN p_data->>'milestone' ELSE v_task."milestone" END,"updatedAt"=now()::text
  WHERE "id"=p_id;
  RETURN jsonb_build_object('success',true,'id',p_id,'message','Task berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_recalculate_task_progress(p_task_id text)
RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_progress numeric;
BEGIN
  WITH RECURSIVE descendants(ancestor_id, node_id, task_id, factor, path) AS (
    SELECT s."id", s."id", s."taskId", 1::numeric, ARRAY[s."id"]::text[]
    FROM projectflow_import."Subtasks" s WHERE s."taskId" = p_task_id
    UNION ALL
    SELECT d.ancestor_id, child."id", child."taskId",
      d.factor * (
        CASE WHEN coalesce(sibling_weights.total, 0) > 0 THEN
          CASE WHEN child."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN child."weight"::numeric ELSE 1 END / sibling_weights.total
        ELSE 1 END
      ), d.path || child."id"
    FROM descendants d
    JOIN projectflow_import."Subtasks" child
      ON child."taskId" = d.task_id AND child."parentSubtaskId" = d.node_id
    CROSS JOIN LATERAL (
      SELECT sum(CASE WHEN sibling."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN sibling."weight"::numeric ELSE 1 END) AS total
      FROM projectflow_import."Subtasks" sibling
      WHERE sibling."taskId" = d.task_id AND sibling."parentSubtaskId" = d.node_id
    ) sibling_weights
    WHERE NOT child."id" = ANY(d.path) AND cardinality(d.path) < 50
  ), leaf_progress AS (
    SELECT d.ancestor_id,
      sum((CASE WHEN lower(leaf."isCompleted") = 'true' THEN 100
                WHEN leaf."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, leaf."progress"::numeric)
                ELSE 0 END) * d.factor) AS progress
    FROM descendants d
    JOIN projectflow_import."Subtasks" leaf ON leaf."id" = d.node_id AND leaf."taskId" = d.task_id
    WHERE NOT EXISTS (
      SELECT 1 FROM projectflow_import."Subtasks" child
      WHERE child."taskId" = leaf."taskId" AND child."parentSubtaskId" = leaf."id"
    )
    GROUP BY d.ancestor_id
  ), roots AS (
    SELECT s."id", coalesce(lp.progress,
      CASE WHEN lower(s."isCompleted") = 'true' THEN 100
           WHEN s."progress" ~ '^\\d{1,4}([.]\\d{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END) AS progress,
      CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END AS weight
    FROM projectflow_import."Subtasks" s
    LEFT JOIN leaf_progress lp ON lp.ancestor_id = s."id"
    WHERE s."taskId" = p_task_id AND coalesce(s."parentSubtaskId", '') = ''
  ), total AS (
    SELECT CASE WHEN sum(weight) > 0 THEN round(sum(progress * weight) / sum(weight)) ELSE 0 END AS progress
    FROM roots
  )
  SELECT progress INTO v_progress FROM total;

  IF v_progress IS NULL THEN RETURN NULL; END IF;

  WITH RECURSIVE descendants(ancestor_id, node_id, task_id, factor, path) AS (
    SELECT s."id", s."id", s."taskId", 1::numeric, ARRAY[s."id"]::text[]
    FROM projectflow_import."Subtasks" s WHERE s."taskId" = p_task_id
    UNION ALL
    SELECT d.ancestor_id, child."id", child."taskId",
      d.factor * (CASE WHEN coalesce(sibling_weights.total, 0) > 0 THEN
        (CASE WHEN child."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN child."weight"::numeric ELSE 1 END) / sibling_weights.total
        ELSE 1 END), d.path || child."id"
    FROM descendants d
    JOIN projectflow_import."Subtasks" child ON child."taskId" = d.task_id AND child."parentSubtaskId" = d.node_id
    CROSS JOIN LATERAL (
      SELECT sum(CASE WHEN sibling."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN sibling."weight"::numeric ELSE 1 END) AS total
      FROM projectflow_import."Subtasks" sibling WHERE sibling."taskId" = d.task_id AND sibling."parentSubtaskId" = d.node_id
    ) sibling_weights
    WHERE NOT child."id" = ANY(d.path) AND cardinality(d.path) < 50
  ), leaf_progress AS (
    SELECT d.ancestor_id, sum((CASE WHEN lower(leaf."isCompleted") = 'true' THEN 100
      WHEN leaf."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, leaf."progress"::numeric) ELSE 0 END) * d.factor) AS progress
    FROM descendants d JOIN projectflow_import."Subtasks" leaf ON leaf."id" = d.node_id AND leaf."taskId" = d.task_id
    WHERE NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId" = leaf."taskId" AND child."parentSubtaskId" = leaf."id")
    GROUP BY d.ancestor_id
  )
  UPDATE projectflow_import."Subtasks" s
  SET "progress" = round(coalesce(lp.progress,
        CASE WHEN lower(s."isCompleted") = 'true' THEN 100
             WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END))::text,
      "isCompleted" = (round(coalesce(lp.progress,
        CASE WHEN lower(s."isCompleted") = 'true' THEN 100
             WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END)) >= 100)::text,
      "updatedAt" = now()::text
  FROM leaf_progress lp WHERE s."id" = lp.ancestor_id;

  UPDATE projectflow_import."Tasks" t
  SET "progress" = v_progress::text,
      "status" = CASE WHEN lower(t."status") = 'done' AND v_progress >= 100 THEN 'done'
                      WHEN v_progress >= 100 THEN 'review' WHEN v_progress > 0 THEN 'in-progress' ELSE 'todo' END,
      "updatedAt" = now()::text
  WHERE t."id" = p_task_id;
  RETURN v_progress;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_add_subtask(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record;
  v_username text; v_assignee text; v_assignee_user public.projectflow_app_users%ROWTYPE;
  v_parent text; v_id text; v_weight integer; v_start text; v_due text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_username := v_user.username; v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR 'director' = ANY(v_roles) THEN
    RAISE EXCEPTION 'Role ini tidak dapat membuat Subtask.' USING ERRCODE='42501';
  END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id" = p_data->>'taskId';
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  IF lower(v_task."status") = 'done' THEN RAISE EXCEPTION 'Buka kembali Task sebelum menambahkan Subtask.'; END IF;
  IF lower(v_task."status") = 'review' THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres Task sebelum mengubah struktur Subtask.'; END IF;
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id" = v_task."projectId";
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek induk Task tidak ditemukan.'; END IF;
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor' = ANY(v_roles) AND v_project."supervisor" = v_username) OR ('coordinator' = ANY(v_roles) AND v_task."coordinator" = v_username)) THEN
    RAISE EXCEPTION 'Anda tidak memiliki izin untuk membuat Subtask pada Task ini.' USING ERRCODE='42501';
  END IF;
  v_parent := trim(coalesce(p_data->>'parentSubtaskId',''));
  IF v_parent <> '' AND NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."id"=v_parent AND s."taskId"=v_task."id") THEN RAISE EXCEPTION 'Subtask induk tidak valid.'; END IF;
  IF trim(coalesce(p_data->>'text','')) = '' THEN RAISE EXCEPTION 'Nama Subtask wajib diisi.'; END IF;
  v_assignee := lower(trim(coalesce(p_data->>'assignedTo','')));
  SELECT * INTO v_assignee_user FROM public.projectflow_app_users u WHERE lower(u.username)=v_assignee AND u.status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles) && ARRAY['technician','rnd','coordinator','project_manager','supervisor']) THEN RAISE EXCEPTION 'PIC Subtask harus pengguna aktif dengan role yang sesuai.'; END IF;
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND NOT (v_assignee = ANY(public.projectflow_project_member_list(v_project."members")) OR v_assignee=lower(v_project."manager") OR v_assignee=lower(v_project."supervisor")) THEN RAISE EXCEPTION 'PIC Subtask harus anggota tim proyek.'; END IF;
  v_start := p_data->>'startDate'; v_due := p_data->>'dueDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal mulai dan selesai Subtask wajib diisi dengan format YYYY-MM-DD.'; END IF;
  IF v_start::date > v_due::date THEN RAISE EXCEPTION 'Tanggal mulai Subtask tidak boleh melewati tanggal selesai.'; END IF;
  IF coalesce(p_data->>'weight','1') !~ '^[0-9]{1,3}$' THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  IF coalesce(nullif(p_data->>'weight','')::integer,1) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  v_weight := coalesce(nullif(p_data->>'weight','')::integer,1); v_id := gen_random_uuid()::text; v_now := now()::text;
  INSERT INTO projectflow_import."Subtasks" ("id","taskId","text","isCompleted","createdAt","parentSubtaskId","startDate","dueDate","assignedTo","progress","updatedAt","weight")
  VALUES (v_id,v_task."id",trim(p_data->>'text'),'false',v_now,v_parent,v_start,v_due,v_assignee,'0',v_now,v_weight::text);
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'id',v_id,'taskId',v_task."id",'text',trim(p_data->>'text'),'assignedTo',v_assignee,'parentSubtaskId',v_parent,'progress',0,'weight',v_weight);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_subtask(p_id text, p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_s record; v_task record; v_project record; v_assignee_user public.projectflow_app_users%ROWTYPE;
  v_text text; v_assignee text; v_parent text; v_start text; v_due text; v_weight integer; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT s.* INTO v_s FROM projectflow_import."Subtasks" s WHERE s."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_s."taskId";
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) OR ('coordinator'=ANY(v_roles) AND v_task."coordinator"=v_user.username)) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah Subtask ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_task."status")='review' AND ((p_data ? 'parentSubtaskId' AND coalesce(p_data->>'parentSubtaskId','') IS DISTINCT FROM coalesce(v_s."parentSubtaskId",'')) OR (p_data ? 'weight' AND coalesce(p_data->>'weight','') IS DISTINCT FROM coalesce(v_s."weight",''))) THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres sebelum mengubah bobot atau hierarki Subtask.'; END IF;
  v_text:=coalesce(p_data->>'text',v_s."text"); v_assignee:=lower(coalesce(p_data->>'assignedTo',v_s."assignedTo"));
  v_parent:=coalesce(p_data->>'parentSubtaskId',v_s."parentSubtaskId",''); v_start:=coalesce(p_data->>'startDate',v_s."startDate"); v_due:=coalesce(p_data->>'dueDate',v_s."dueDate");
  v_weight:=coalesce(nullif(p_data->>'weight','')::integer,CASE WHEN v_s."weight" ~ '^[0-9]{1,3}$' THEN v_s."weight"::integer ELSE 1 END);
  IF trim(v_text)='' OR trim(v_assignee)='' THEN RAISE EXCEPTION 'Nama Subtask dan PIC wajib diisi.'; END IF;
  IF v_start !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_due !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Subtask tidak valid.'; END IF;
  IF v_weight NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  SELECT * INTO v_assignee_user FROM public.projectflow_app_users u WHERE lower(u.username)=v_assignee AND u.status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles) && ARRAY['technician','rnd','coordinator','project_manager','supervisor']) THEN RAISE EXCEPTION 'PIC Subtask harus pengguna aktif dengan role yang sesuai.'; END IF;
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND NOT (v_assignee = ANY(public.projectflow_project_member_list(v_project."members")) OR v_assignee=lower(v_project."manager") OR v_assignee=lower(v_project."supervisor")) THEN RAISE EXCEPTION 'PIC Subtask harus anggota tim proyek.'; END IF;
  IF v_parent<>'' AND NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" p WHERE p."id"=v_parent AND p."taskId"=v_task."id" AND p."id"<>p_id) THEN RAISE EXCEPTION 'Subtask induk tidak valid.'; END IF;
  IF v_parent=p_id THEN RAISE EXCEPTION 'Subtask tidak dapat menjadi induk bagi dirinya sendiri.'; END IF;
  IF v_parent<>'' THEN
    IF EXISTS (
      WITH RECURSIVE ancestors(id,parent_id,path) AS (
        SELECT s."id",s."parentSubtaskId",ARRAY[s."id"]::text[] FROM projectflow_import."Subtasks" s WHERE s."id"=v_parent AND s."taskId"=v_task."id"
        UNION ALL
        SELECT parent."id",parent."parentSubtaskId",a.path||parent."id" FROM ancestors a
        JOIN projectflow_import."Subtasks" parent ON parent."id"=a.parent_id AND parent."taskId"=v_task."id"
        WHERE NOT parent."id"=ANY(a.path) AND cardinality(a.path)<50
      ) SELECT 1 FROM ancestors WHERE id=p_id
    ) THEN RAISE EXCEPTION 'Perubahan hierarki Subtask membentuk siklus.'; END IF;
  END IF;
  v_now:=now()::text;
  UPDATE projectflow_import."Subtasks" SET "text"=trim(v_text),"assignedTo"=v_assignee,"parentSubtaskId"=v_parent,"startDate"=v_start,"dueDate"=v_due,"weight"=v_weight::text,"updatedAt"=v_now WHERE "id"=p_id;
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'id',p_id,'taskId',v_task."id",'message','Subtask berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_delete_subtask(p_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_s record; v_task record; v_project record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT s.* INTO v_s FROM projectflow_import."Subtasks" s WHERE s."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_s."taskId";
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (('admin'=ANY(v_roles) OR 'project_manager'=ANY(v_roles)) OR ('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username)) OR 'director'=ANY(v_roles) THEN RAISE EXCEPTION 'Anda tidak memiliki izin menghapus Subtask ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_task."status")='done' THEN RAISE EXCEPTION 'Buka kembali Task sebelum menghapus Subtask.'; END IF;
  IF lower(v_task."status")='review' THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres Task sebelum menghapus Subtask.'; END IF;
  IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId"=v_task."id" AND child."parentSubtaskId"=p_id) THEN RAISE EXCEPTION 'Hapus terlebih dahulu Subtask di bawahnya.'; END IF;
  IF to_regclass('projectflow_import."TaskProgressUpdates"') IS NOT NULL AND EXISTS (SELECT 1 FROM projectflow_import."TaskProgressUpdates" u WHERE u."taskId"=v_task."id" AND u."targetType"='subtask' AND u."targetId"=p_id) THEN RAISE EXCEPTION 'Subtask memiliki riwayat progres dan tidak dapat dihapus.'; END IF;
  DELETE FROM projectflow_import."Subtasks" WHERE "id"=p_id;
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'message','Subtask berhasil dihapus.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_project_member_list(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_recalculate_task_progress(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_add_subtask(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_subtask(text,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_delete_subtask(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_create_project(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_project(text,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_create_task(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_task(text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_add_subtask(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_subtask(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_subtask(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_project(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_project(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_task(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_task(text,jsonb) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;

-- ===== END SOURCE: 05_core_write_api.sql =====


-- ===== BEGIN SOURCE: 06_job_order_api.sql =====
-- API Job Order: daftar, terbitkan, edit, kirim progres+bukti, dan persetujuan.
-- Jalankan setelah 03_auth_profiles.sql, 04_core_read_api.sql, dan 05_core_write_api.sql.
BEGIN;

-- Indeks agar monitor harian dan daftar JO per PIC tetap responsif.
CREATE INDEX IF NOT EXISTS projectflow_job_orders_status_finish_idx
  ON projectflow_import."JobOrders" ("status", "finishDate", "targetTime");
CREATE INDEX IF NOT EXISTS projectflow_job_orders_assignee_finish_idx
  ON projectflow_import."JobOrders" (lower("assignedTo"), "status", "finishDate", "targetTime");
CREATE INDEX IF NOT EXISTS projectflow_job_order_evidence_parent_idx
  ON projectflow_import."JobOrderEvidence" ("jobOrderId", "createdAt");

CREATE OR REPLACE FUNCTION public.projectflow_user_menu_enabled(p_primary_role text,p_additional_roles text,p_module text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(bool_or(
    CASE WHEN EXISTS (
      SELECT 1 FROM projectflow_import."RoleMenuPermissions" configured
      WHERE lower(trim(configured."role"))=role_name
    ) THEN EXISTS (
      SELECT 1 FROM projectflow_import."RoleMenuPermissions" enabled
      WHERE lower(trim(enabled."role"))=role_name AND enabled."module"=p_module AND lower(trim(enabled."enabled"))='true'
    ) ELSE p_module=ANY(default_modules) END
  ),false)
  FROM unnest(public.projectflow_role_list(p_primary_role,p_additional_roles)) role_name
  CROSS JOIN LATERAL (
    SELECT CASE role_name
      WHEN 'admin' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','users','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings']::text[]
      WHEN 'director' THEN ARRAY['dashboard','projects','reports','monitoring','job-orders','field-forms']::text[]
      WHEN 'project_manager' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings']::text[]
      WHEN 'supervisor' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']::text[]
      WHEN 'coordinator' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']::text[]
      WHEN 'technician' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']::text[]
      WHEN 'rnd' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']::text[]
      WHEN 'warehouse' THEN ARRAY['dashboard','projects','reports','materials','field-forms','help','roadmap']::text[]
      ELSE ARRAY[]::text[] END AS default_modules
  ) defaults
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_view_job_order(
  p_username text,p_user_id text,p_email text,p_full_name text,p_roles text[],
  p_issued_by text,p_assigned_to text,p_approver text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(p_roles && ARRAY['admin','director','project_manager','supervisor','coordinator'],false)
    OR lower(trim(coalesce(p_issued_by,'')))=lower(trim(coalesce(p_username,'')))
    OR lower(trim(coalesce(p_assigned_to,'')))=lower(trim(coalesce(p_username,'')))
    OR lower(trim(coalesce(p_approver,''))) IN (lower(trim(coalesce(p_username,''))),lower(trim(coalesce(p_user_id,''))),lower(trim(coalesce(p_email,''))))
    OR (lower(trim(coalesce(p_full_name,'')))=lower(trim(coalesce(p_approver,''))) AND (
      SELECT count(*)=1 FROM public.projectflow_app_users u WHERE lower(trim(u.full_name))=lower(trim(coalesce(p_approver,''))) AND u.status='active'
    ))
$$;

CREATE OR REPLACE FUNCTION public.projectflow_job_order_approver_is(
  p_approver text,p_username text,p_user_id text,p_email text,p_full_name text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT lower(trim(coalesce(p_approver,''))) IN (
      lower(trim(coalesce(p_username,''))),lower(trim(coalesce(p_user_id,''))),lower(trim(coalesce(p_email,'')))
    )
    OR (lower(trim(coalesce(p_full_name,'')))=lower(trim(coalesce(p_approver,''))) AND (
      SELECT count(*)=1 FROM public.projectflow_app_users u
      WHERE lower(trim(u.full_name))=lower(trim(coalesce(p_approver,''))) AND u.status='active'
    ))
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_job_orders(p_filters jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_status text; v_query text; v_period text;
  v_page integer; v_total integer; v_pages integer; v_active integer; v_done integer; v_jobs jsonb; v_ids text[]; v_evidence jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan untuk role Anda.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_status:=CASE WHEN p_filters->'jobOrderFilters'->>'status' IN ('active','done','all') THEN p_filters->'jobOrderFilters'->>'status' ELSE 'active' END;
  v_query:=lower(trim(coalesce(p_filters->'jobOrderFilters'->>'query','')));
  v_period:=CASE WHEN coalesce(p_filters->'jobOrderFilters'->>'period','') ~ '^[0-9]{4}-[0-9]{2}$' THEN p_filters->'jobOrderFilters'->>'period' ELSE '' END;
  v_page:=greatest(1,coalesce(nullif(p_filters->'jobOrderFilters'->>'page','')::integer,1));

  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  )
  SELECT count(*) FILTER (WHERE lower(status)='done')::integer,
         count(*) FILTER (WHERE lower(status)<>'done')::integer
  INTO v_done,v_active FROM visible;

  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  ), filtered AS (
    SELECT j.* FROM visible j
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(j."issuedBy")
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(j."assignedTo")
    WHERE (v_status='all' OR (v_status='done' AND lower(j."status")='done') OR (v_status='active' AND lower(j."status")<>'done'))
      AND (v_period='' OR left(j."createdAt",7)=v_period)
      AND (v_query='' OR concat_ws(' ',j."jobOrderNo",j."title",j."description",j."issuedBy",j."assignedTo",issuer.full_name,pic.full_name) ILIKE '%'||v_query||'%')
  )
  SELECT count(*)::integer INTO v_total FROM filtered;
  v_pages:=greatest(1,ceil(v_total::numeric/20)::integer);
  v_page:=least(v_page,v_pages);
  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  ), filtered AS (
    SELECT j.* FROM visible j
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(j."issuedBy")
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(j."assignedTo")
    WHERE (v_status='all' OR (v_status='done' AND lower(j."status")='done') OR (v_status='active' AND lower(j."status")<>'done'))
      AND (v_period='' OR left(j."createdAt",7)=v_period)
      AND (v_query='' OR concat_ws(' ',j."jobOrderNo",j."title",j."description",j."issuedBy",j."assignedTo",issuer.full_name,pic.full_name) ILIKE '%'||v_query||'%')
  )
  SELECT coalesce(jsonb_agg(to_jsonb(page_row) ORDER BY page_row."scheduledDate" DESC,page_row."targetTime",page_row."createdAt" DESC),'[]'::jsonb)
  INTO v_jobs FROM (
    SELECT * FROM filtered ORDER BY "scheduledDate" DESC,"targetTime","createdAt" DESC LIMIT 20 OFFSET ((v_page-1)*20)
  ) page_row;
  SELECT coalesce(array_agg(item->>'id'),ARRAY[]::text[]) INTO v_ids FROM jsonb_array_elements(v_jobs) item;
  SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e."createdAt"),'[]'::jsonb) INTO v_evidence
  FROM projectflow_import."JobOrderEvidence" e WHERE e."jobOrderId"=ANY(v_ids);
  RETURN jsonb_build_object(
    'jobOrders',v_jobs,'jobOrderEvidence',v_evidence,
    'jobOrderCounts',jsonb_build_object('active',coalesce(v_active,0),'done',coalesce(v_done,0)),
    'jobOrderTotal',v_total,'jobOrderTotalPages',v_pages,
    'jobOrderFilter',jsonb_build_object('status',v_status,'query',coalesce(p_filters->'jobOrderFilters'->>'query',''),'period',v_period,'page',v_page,'pageSize',20)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_job_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_assignee public.projectflow_app_users%ROWTYPE; v_approver public.projectflow_app_users%ROWTYPE;
  v_title text; v_description text; v_scheduled text; v_finish text; v_start_time text; v_target_time text; v_priority text; v_prefix text; v_num integer; v_id text; v_now text; v_job jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin menerbitkan Job Order.' USING ERRCODE='42501'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_description:=trim(coalesce(p_data->>'description',''));
  v_scheduled:=p_data->>'scheduledDate'; v_finish:=p_data->>'finishDate'; v_start_time:=coalesce(p_data->>'startTime',''); v_target_time:=p_data->>'targetTime';
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_title='' OR length(v_title)>200 OR length(v_description)>4000 THEN RAISE EXCEPTION 'Judul wajib diisi; maksimal 200 karakter dan uraian maksimal 4.000 karakter.'; END IF;
  IF coalesce(v_scheduled,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_finish,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan dan tanggal selesai wajib diisi.'; END IF;
  IF v_finish::date<v_scheduled::date THEN RAISE EXCEPTION 'Tanggal selesai tidak boleh sebelum tanggal pekerjaan.'; END IF;
  IF coalesce(v_target_time,'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR (v_start_time<>'' AND v_start_time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') THEN RAISE EXCEPTION 'Format jam Job Order tidak valid.'; END IF;
  IF v_finish=v_scheduled AND v_start_time<>'' AND v_start_time>v_target_time THEN RAISE EXCEPTION 'Jam target selesai harus setelah jam mulai.'; END IF;
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Job Order tidak valid.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'assignedTo',''))) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee.role,v_assignee.additional_roles) && ARRAY['project_manager','supervisor','coordinator','technician','rnd']) THEN RAISE EXCEPTION 'Penerima Job Order harus pengguna operasional aktif.'; END IF;
  SELECT * INTO v_approver FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'approverUsername',''))) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_approver.role,v_approver.additional_roles) && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Pilih penanggung jawab yang berwenang menyetujui hasil.'; END IF;
  IF v_approver.username=v_assignee.username THEN RAISE EXCEPTION 'Penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  PERFORM pg_advisory_xact_lock(0,hashtext('projectflow-jo-'||v_scheduled));
  v_prefix:='JO-'||replace(v_scheduled,'-','')||'-';
  SELECT coalesce(max(substring(j."jobOrderNo" from length(v_prefix)+1)::integer),0)+1 INTO v_num
  FROM projectflow_import."JobOrders" j WHERE j."jobOrderNo" LIKE v_prefix||'%' AND substring(j."jobOrderNo" from length(v_prefix)+1) ~ '^[0-9]+$';
  v_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."JobOrders" ("id","jobOrderNo","title","description","scheduledDate","startTime","targetTime","issuedBy","assignedTo","approverUsername","status","progress","progressNote","approvalNote","createdAt","updatedAt","approvedBy","approvedAt","finishDate","priority")
  VALUES (v_id,v_prefix||lpad(v_num::text,3,'0'),v_title,v_description,v_scheduled,v_start_time,v_target_time,v_user.username,v_assignee.username,v_approver.username,'assigned','0','','',v_now,v_now,'','',v_finish,v_priority);
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,v_id,'created','0','Job Order diterbitkan.',v_user.username,v_user.full_name,v_now);
  SELECT to_jsonb(j) INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=v_id;
  RETURN jsonb_build_object('success',true,'jobOrder',v_job,'message','Job Order '||v_prefix||lpad(v_num::text,3,'0')||' berhasil dibuat.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_item record; v_assignee public.projectflow_app_users%ROWTYPE; v_approver public.projectflow_app_users%ROWTYPE;
  v_title text; v_desc text; v_sched text; v_finish text; v_start text; v_target text; v_priority text; v_changed text[]:=ARRAY[]::text[]; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND OR lower(trim(v_item."issuedBy"))<>lower(v_user.username) THEN RAISE EXCEPTION 'Hanya pemberi Job Order yang dapat mengedit data ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status") IN ('done','awaiting-job-approval') THEN RAISE EXCEPTION 'Job Order selesai atau menunggu persetujuan tidak dapat diedit.'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_desc:=trim(coalesce(p_data->>'description',''));
  v_sched:=p_data->>'scheduledDate'; v_finish:=p_data->>'finishDate'; v_start:=coalesce(p_data->>'startTime',''); v_target:=p_data->>'targetTime'; v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_title='' OR length(v_title)>200 OR length(v_desc)>4000 THEN RAISE EXCEPTION 'Judul wajib diisi; maksimal 200 karakter dan uraian maksimal 4.000 karakter.'; END IF;
  IF coalesce(v_sched,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_finish,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_finish::date<v_sched::date THEN RAISE EXCEPTION 'Rentang tanggal Job Order tidak valid.'; END IF;
  IF coalesce(v_target,'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR (v_start<>'' AND v_start !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') THEN RAISE EXCEPTION 'Format jam Job Order tidak valid.'; END IF;
  IF v_finish=v_sched AND v_start<>'' AND v_start>v_target THEN RAISE EXCEPTION 'Jam target selesai harus setelah jam mulai.'; END IF;
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Job Order tidak valid.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'assignedTo',''))) AND (status='active' OR username=v_item."assignedTo");
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee.role,v_assignee.additional_roles) && ARRAY['project_manager','supervisor','coordinator','technician','rnd']) THEN RAISE EXCEPTION 'Penerima Job Order harus pengguna operasional aktif.'; END IF;
  SELECT * INTO v_approver FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'approverUsername',''))) AND (status='active' OR username=v_item."approverUsername");
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_approver.role,v_approver.additional_roles) && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Pilih penanggung jawab yang berwenang menyetujui hasil.'; END IF;
  IF v_approver.username=v_assignee.username THEN RAISE EXCEPTION 'Penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  IF coalesce(nullif(v_item."progress",'')::numeric,0)>0 AND v_assignee.username<>v_item."assignedTo" THEN RAISE EXCEPTION 'PIC penerima tidak dapat diganti setelah progres dimulai.'; END IF;
  IF v_title IS DISTINCT FROM v_item."title" THEN v_changed:=array_append(v_changed,'judul'); END IF;
  IF v_desc IS DISTINCT FROM v_item."description" THEN v_changed:=array_append(v_changed,'uraian'); END IF;
  IF v_sched IS DISTINCT FROM v_item."scheduledDate" THEN v_changed:=array_append(v_changed,'tanggal mulai'); END IF;
  IF v_finish IS DISTINCT FROM v_item."finishDate" THEN v_changed:=array_append(v_changed,'tanggal selesai'); END IF;
  IF v_start IS DISTINCT FROM v_item."startTime" THEN v_changed:=array_append(v_changed,'jam mulai'); END IF;
  IF v_target IS DISTINCT FROM v_item."targetTime" THEN v_changed:=array_append(v_changed,'jam selesai'); END IF;
  IF v_priority IS DISTINCT FROM v_item."priority" THEN v_changed:=array_append(v_changed,'prioritas'); END IF;
  IF v_assignee.username IS DISTINCT FROM v_item."assignedTo" THEN v_changed:=array_append(v_changed,'penerima'); END IF;
  IF v_approver.username IS DISTINCT FROM v_item."approverUsername" THEN v_changed:=array_append(v_changed,'penanggung jawab persetujuan'); END IF;
  IF cardinality(v_changed)=0 THEN RETURN jsonb_build_object('success',true,'message','Tidak ada perubahan pada Job Order.'); END IF;
  v_now:=now()::text;
  UPDATE projectflow_import."JobOrders" SET "title"=v_title,"description"=v_desc,"scheduledDate"=v_sched,"finishDate"=v_finish,"startTime"=v_start,"targetTime"=v_target,"priority"=v_priority,"assignedTo"=v_assignee.username,"approverUsername"=v_approver.username,"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,'edited',coalesce(v_item."progress",'0'),'Data Job Order diperbarui: '||array_to_string(v_changed,', ')||'.',v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'message','Job Order '||v_item."jobOrderNo"||' berhasil diperbarui.');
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

CREATE OR REPLACE FUNCTION public.projectflow_review_job_order(p_id text,p_decision text,p_comment text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_item record; v_visible boolean; v_now text; v_status text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF 'director'=ANY(v_roles) AND NOT 'admin'=ANY(v_roles) THEN RAISE EXCEPTION 'Direksi hanya dapat memantau Job Order.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job Order tidak ditemukan.'; END IF;
  v_visible:=public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,v_item."issuedBy",v_item."assignedTo",v_item."approverUsername");
  IF NOT v_visible OR (NOT public.projectflow_job_order_approver_is(v_item."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name) AND NOT 'admin'=ANY(v_roles)) THEN RAISE EXCEPTION 'Persetujuan hanya dapat dilakukan oleh penanggung jawab yang ditunjuk.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status")<>'awaiting-job-approval' THEN RAISE EXCEPTION 'Job Order belum menunggu persetujuan hasil.'; END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approved','revision') THEN RAISE EXCEPTION 'Keputusan persetujuan tidak valid.'; END IF;
  IF length(coalesce(p_comment,''))>2000 OR (p_decision='revision' AND trim(coalesce(p_comment,''))='') THEN RAISE EXCEPTION 'Catatan revisi wajib diisi dan maksimal 2.000 karakter.'; END IF;
  v_now:=now()::text; v_status:=CASE WHEN p_decision='approved' THEN 'done' ELSE 'revision' END;
  UPDATE projectflow_import."JobOrders" SET "status"=v_status,"progress"=CASE WHEN p_decision='approved' THEN '100' ELSE "progress" END,"approvalNote"=coalesce(p_comment,''),"approvedBy"=CASE WHEN p_decision='approved' THEN v_user.username ELSE '' END,"approvedAt"=CASE WHEN p_decision='approved' THEN v_now ELSE '' END,"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,p_decision,CASE WHEN p_decision='approved' THEN '100' ELSE coalesce(v_item."progress",'0') END,coalesce(p_comment,''),v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'status',v_status,'message',CASE WHEN p_decision='approved' THEN 'Hasil Job Order disetujui.' ELSE 'Job Order dikembalikan untuk revisi.' END);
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

-- Storage policies bind an uploaded object to the assigned PIC and job ID.
CREATE OR REPLACE FUNCTION public.projectflow_can_upload_job_order_evidence(p_job_order_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."JobOrders" j ON lower(j."assignedTo")=lower(u.username)
    WHERE u.auth_user_id=auth.uid() AND u.status='active' AND j."id"=p_job_order_id
      AND lower(j."status") NOT IN ('done','awaiting-job-approval')
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'job-orders')
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_job_order_evidence(p_job_order_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."JobOrders" j ON j."id"=p_job_order_id
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'job-orders')
      AND public.projectflow_can_view_job_order(
        u.username,u.legacy_user_id,u.email,u.full_name,
        public.projectflow_role_list(u.role,u.additional_roles),j."issuedBy",j."assignedTo",j."approverUsername"
      )
  )
$$;

INSERT INTO storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
VALUES ('projectflow-evidence','projectflow-evidence',false,10485760,ARRAY['image/*','application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation','text/plain','text/csv'])
ON CONFLICT (id) DO UPDATE SET public=false,file_size_limit=10485760,allowed_mime_types=EXCLUDED.allowed_mime_types;

REVOKE ALL ON FUNCTION public.projectflow_user_menu_enabled(text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_can_view_job_order(text,text,text,text,text[],text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_job_order_approver_is(text,text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_job_orders(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_job_order(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order_progress(text,integer,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_review_job_order(text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_job_order_evidence(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_upload_job_order_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_job_order_evidence(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_job_orders(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_job_order(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order_progress(text,integer,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_review_job_order(text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_job_order_evidence(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_upload_job_order_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_job_order_evidence(text) TO authenticated;

DROP POLICY IF EXISTS projectflow_job_order_evidence_insert ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_upload_job_order_evidence(split_part(name,'/',1))
  );
DROP POLICY IF EXISTS projectflow_job_order_evidence_select ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_read_job_order_evidence(split_part(name,'/',1))
  );
DROP POLICY IF EXISTS projectflow_job_order_evidence_delete ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_upload_job_order_evidence(split_part(name,'/',1))
  );

NOTIFY pgrst, 'reload schema';
COMMIT;

-- ===== END SOURCE: 06_job_order_api.sql =====


-- ===== BEGIN SOURCE: 07_task_progress_api.sql =====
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

-- ===== END SOURCE: 07_task_progress_api.sql =====


-- ===== BEGIN SOURCE: 08_notifications_api.sql =====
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
      'type','task-progress-review','taskId',n."taskId",
      'message','Update progres "'||coalesce(nullif(n."targetTitle",''),t."title")||'" · '||coalesce(p."name",'proyek')||' menunggu konfirmasi '||
        CASE n.state->>'nextStage' WHEN 'coordinator' THEN 'Penanggung Jawab task' WHEN 'manager' THEN 'Manager proyek' WHEN 'manager_auto' THEN 'PIC Manager' ELSE 'Supervisor proyek' END||'.',
      'icon','clipboard-check','color','warning','time',coalesce(n."createdAt",''))
      ELSE jsonb_build_object(
        'type','task-progress-revision','taskId',n."taskId",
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
      'jobOrderId',j."id",
      'message',CASE j."status" WHEN 'assigned' THEN 'Job Order baru '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' menunggu dikerjakan.'
        WHEN 'revision' THEN 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' dikembalikan untuk revisi.'
        ELSE 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' masih dalam pengerjaan.' END,
      'icon',CASE WHEN j."status"='revision' THEN 'arrow-counterclockwise' ELSE 'clipboard2-check' END,
      'color',CASE WHEN j."status"='revision' THEN 'danger' ELSE 'warning' END,
      'time',coalesce(j."updatedAt",j."createdAt",'')) AS item,
      coalesce(j."updatedAt",j."createdAt",'') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders')
      AND lower(j."assignedTo")=lower(v_user.username)
      AND j."status" IN ('assigned','in-progress','revision')

    UNION ALL

    SELECT jsonb_build_object(
      'type','job-order-approval','jobOrderId',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),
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
    WHERE lower(j."assignedTo")=lower(v_user.username) AND j."status" IN ('assigned','in-progress','revision');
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

-- ===== END SOURCE: 08_notifications_api.sql =====


-- ===== BEGIN SOURCE: 09_task_comments_api.sql =====
-- Komentar task dan payload detail task untuk kartu Task Detail.
-- Jalankan setelah 04_core_read_api.sql dan 07_task_progress_api.sql.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_comments_task_created_idx
  ON projectflow_import."Comments" ("taskId", "createdAt" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_get_comments(p_task_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  RETURN (
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',c."id",'taskId',c."taskId",'userId',c."userId",'comment',c."comment",'createdAt',c."createdAt",
      'fullName',coalesce(u.full_name,'Unknown')
    ) ORDER BY c."createdAt"),'[]'::jsonb)
    FROM projectflow_import."Comments" c
    LEFT JOIN public.projectflow_app_users u ON u.legacy_user_id=c."userId"
    WHERE c."taskId"=p_task_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_comment(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_text text; v_id text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd'])
    OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat membuat komentar.' USING ERRCODE='42501';
  END IF;
  IF coalesce(p_data->>'userId','')<>v_user.legacy_user_id THEN RAISE EXCEPTION 'Pengguna tidak valid.' USING ERRCODE='42501'; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=p_data->>'taskId' FOR UPDATE;
  IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,v_task."id") THEN RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  IF lower(coalesce(v_task."status",''))='done' THEN RAISE EXCEPTION 'Task yang sudah selesai harus dibuka kembali sebelum menambah komentar.'; END IF;
  IF v_roles <@ ARRAY['technician','rnd']::text[] AND lower(v_task."assignedTo")<>lower(v_user.username) AND NOT EXISTS (
    SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task."id" AND lower(s."assignedTo")=lower(v_user.username)
  ) THEN RAISE EXCEPTION 'Teknisi/R&D hanya dapat berdiskusi pada task yang ditugaskan kepadanya.' USING ERRCODE='42501'; END IF;
  v_text:=trim(coalesce(p_data->>'comment',''));
  IF v_text='' OR length(v_text)>4000 THEN RAISE EXCEPTION 'Komentar wajib diisi dan maksimal 4.000 karakter.'; END IF;
  v_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."Comments" ("id","taskId","userId","comment","createdAt")
  VALUES (v_id,v_task."id",v_user.legacy_user_id,v_text,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Komentar berhasil ditambahkan.','commentData',jsonb_build_object(
    'id',v_id,'taskId',v_task."id",'userId',v_user.legacy_user_id,'comment',v_text,'createdAt',v_now,'fullName',v_user.full_name
  ));
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_detail_sections(p_task_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_subtasks jsonb; v_comments jsonb;
BEGIN
  BEGIN
    v_subtasks:=public.projectflow_get_subtasks(p_task_id);
  EXCEPTION WHEN OTHERS THEN
    v_subtasks:=jsonb_build_object('ok',false,'error',SQLERRM);
  END;
  BEGIN
    v_comments:=public.projectflow_get_comments(p_task_id);
    v_comments:=jsonb_build_object('ok',true,'data',v_comments);
  EXCEPTION WHEN OTHERS THEN
    v_comments:=jsonb_build_object('ok',false,'error',SQLERRM);
  END;
  RETURN jsonb_build_object('subtasks',CASE WHEN v_subtasks ? 'ok' THEN v_subtasks ELSE jsonb_build_object('ok',true,'data',v_subtasks) END,'comments',v_comments);
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_comments(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_comment(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_detail_sections(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_comments(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_comment(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_detail_sections(text) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;

-- ===== END SOURCE: 09_task_comments_api.sql =====


-- ===== BEGIN SOURCE: 10_timeline_progress_dates.sql =====
-- Tanggal update progres terbaru untuk garis kemajuan pada timeline task.
-- Jalankan setelah 07_task_progress_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_get_timeline_progress_dates(p_task_ids text[])
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects')) THEN
    RAISE EXCEPTION 'Sesi tidak valid atau menu pekerjaan belum aktif.' USING ERRCODE='42501';
  END IF;
  IF coalesce(array_length(p_task_ids,1),0)>500 THEN RAISE EXCEPTION 'Daftar task untuk timeline terlalu panjang.'; END IF;
  RETURN (
    SELECT coalesce(jsonb_object_agg(latest."targetType"||'|'||latest."targetId",latest."createdAt"),'{}'::jsonb)
    FROM (
      SELECT DISTINCT ON (u."targetType",u."targetId") u."targetType",u."targetId",u."createdAt"
      FROM projectflow_import."TaskProgressUpdates" u
      JOIN projectflow_import."Tasks" t ON t."id"=u."taskId"
      WHERE u."taskId"=ANY(coalesce(p_task_ids,ARRAY[]::text[]))
        AND u."targetType" IN ('task','subtask')
        AND public.projectflow_task_visible_to_user(v_user,t."id")
        AND (u."targetType"='task' OR public.projectflow_subtask_visible_to_user(v_user,u."targetId"))
        AND coalesce(u."createdAt",'')<>''
      ORDER BY u."targetType",u."targetId",u."createdAt" DESC,u."id" DESC
    ) latest
  );
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_timeline_progress_dates(text[]) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_timeline_progress_dates(text[]) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;

-- ===== END SOURCE: 10_timeline_progress_dates.sql =====


-- ===== BEGIN SOURCE: 11_materials_tracker_api.sql =====
-- Pengajuan material/tools multi-item dan alur Warehouse, persetujuan, PR, PO,
-- penerimaan, serah terima, pinjam, dan kembali.
-- Jalankan setelah 06_job_order_api.sql.
BEGIN;

-- Keep the requester purchasing hint available for this API and direct SQL deployments.
ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "purchaseReference" text;

-- Indeks untuk transaksi multi-item, antrean status, dan konteks pekerjaan.
CREATE INDEX IF NOT EXISTS projectflow_materials_group_created_idx
  ON projectflow_import."Materials" ("requestGroupId", "createdAt", "id");
CREATE INDEX IF NOT EXISTS projectflow_materials_status_created_idx
  ON projectflow_import."Materials" ("status", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_materials_requester_created_idx
  ON projectflow_import."Materials" ("requestedBy", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_materials_job_status_idx
  ON projectflow_import."Materials" ("jobOrderId", "status");
CREATE INDEX IF NOT EXISTS projectflow_tool_transactions_material_created_idx
  ON projectflow_import."ToolTransactions" ("materialId", "createdAt" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_material_can_access_project(p_user public.projectflow_app_users,p_project_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Projects" p
    WHERE p."id"=p_project_id AND (
      public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','director','project_manager']
      OR lower(p_user.username)=lower(coalesce(p."manager",''))
      OR lower(p_user.username)=lower(coalesce(p."supervisor",''))
      OR lower(p_user.username)=ANY(public.projectflow_project_member_list(p."members"))
      OR EXISTS (
        SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (
          lower(t."assignedTo")=lower(p_user.username) OR lower(t."coordinator")=lower(p_user.username)
          OR EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=t."id" AND lower(s."assignedTo")=lower(p_user.username))
        )
      )
    )
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_request_visible(p_user public.projectflow_app_users,p_material projectflow_import."Materials")
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce(p_material."jobOrderId",'')<>'' THEN EXISTS (
      SELECT 1 FROM projectflow_import."JobOrders" j WHERE j."id"=p_material."jobOrderId" AND (
        public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','project_manager','supervisor','warehouse']
        OR p_material."requestedBy"=p_user.legacy_user_id
        OR lower(p_user.username) IN (lower(coalesce(j."assignedTo",'')),lower(coalesce(j."issuedBy",'')),lower(coalesce(j."approverUsername",'')))
        OR ('coordinator'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles)) AND (
          p_material."status" IN ('coordinator-review','purchase-verification','purchase-needed')
          OR p_material."coordinatorApprovedBy"=p_user.legacy_user_id OR p_material."coordinatorVerifiedBy"=p_user.legacy_user_id
          OR p_material."approvalRejectionBy"=p_user.legacy_user_id
        ))
      )
    )
    WHEN coalesce(p_material."projectId",'')<>'' THEN (
      'warehouse'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
      OR public.projectflow_material_can_access_project(p_user,p_material."projectId")
      OR ('coordinator'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles)) AND (
        p_material."status"='coordinator-review'
        OR (p_material."status" IN ('purchase-verification','purchase-needed') AND coalesce(p_material."coordinatorVerifiedBy",'')='')
        OR p_material."coordinatorApprovedBy"=p_user.legacy_user_id OR p_material."coordinatorVerifiedBy"=p_user.legacy_user_id
        OR p_material."approvalRejectionBy"=p_user.legacy_user_id
      ))
    )
    ELSE false
  END
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_group_key(p_id text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(nullif(m."requestGroupId",''),m."id") FROM projectflow_import."Materials" m WHERE m."id"=p_id
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_patch_line(p_id text,p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_set_list text; v_updated integer;
BEGIN
  SELECT string_agg(format('%1$I=(jsonb_populate_record(m,$1)).%1$I',column_name),',')
  INTO v_set_list FROM information_schema.columns
  WHERE table_schema='projectflow_import' AND table_name='Materials' AND column_name<>'id';
  IF v_set_list IS NULL THEN RAISE EXCEPTION 'Struktur tabel Material tidak tersedia.'; END IF;
  EXECUTE format('UPDATE projectflow_import."Materials" m SET %s WHERE m."id"=$2',v_set_list) USING p_patch,p_id;
  GET DIAGNOSTICS v_updated=ROW_COUNT;
  IF v_updated=0 THEN RAISE EXCEPTION 'Barang pada pengajuan tidak ditemukan.'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_patch_group(p_group_id text,p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_line_id text;
BEGIN
  FOR v_line_id IN SELECT m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=p_group_id ORDER BY m."createdAt",m."id" FOR UPDATE
  LOOP
    PERFORM public.projectflow_material_patch_line(v_line_id,p_patch);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_quantity_map(p_ids text[],p_value jsonb,p_label text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_map jsonb:='{}'::jsonb; v_entry jsonb; v_id text; v_qty numeric; v_id_count integer;
BEGIN
  v_id_count:=coalesce(array_length(p_ids,1),0);
  IF v_id_count=0 THEN RAISE EXCEPTION 'Daftar barang untuk % tidak tersedia.',p_label; END IF;
  IF jsonb_typeof(p_value)='array' THEN
    FOR v_entry IN SELECT value FROM jsonb_array_elements(p_value) LOOP
      v_id:=coalesce(v_entry->>'id',v_entry->>'itemId',v_entry->>'materialId','');
      IF v_id='' OR NOT v_id=ANY(p_ids) OR v_map ? v_id THEN RAISE EXCEPTION 'Daftar % berisi barang yang tidak valid atau duplikat.',p_label; END IF;
      BEGIN v_qty:=(v_entry->>'quantity')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END;
      IF v_qty IS NULL OR v_qty::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END IF;
      v_map:=v_map||jsonb_build_object(v_id,v_qty);
    END LOOP;
  ELSIF v_id_count=1 THEN
    BEGIN v_qty:=(p_value #>> '{}')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END;
    IF v_qty IS NULL OR v_qty::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END IF;
    v_map:=jsonb_build_object(p_ids[1],v_qty);
  ELSE
    RAISE EXCEPTION 'Masukkan jumlah % untuk setiap barang dalam pengajuan.',p_label;
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(p_ids) AS item_id(value) WHERE NOT (v_map ? value)) THEN RAISE EXCEPTION 'Jumlah % harus dicatat untuk setiap barang.',p_label; END IF;
  RETURN v_map;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_log(p_user_id text,p_action text,p_entity_id text,p_details text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (gen_random_uuid()::text,p_user_id,p_action,'materials',p_entity_id,p_details,now()::text);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_materials(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_portfolio boolean; v_warehouse_only boolean; v_can_choose_context boolean;
  v_materials jsonb; v_tasks jsonb; v_subtasks jsonb; v_jobs jsonb; v_projects jsonb; v_transactions jsonb; v_users jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') THEN RAISE EXCEPTION 'Menu Material & Tools Tracker belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_portfolio:=v_roles && ARRAY['admin','project_manager','director'];
  v_warehouse_only:='warehouse'=ANY(v_roles) AND cardinality(v_roles)=1;
  v_can_choose_context:=NOT ('warehouse'=ANY(v_roles)) OR 'technician'=ANY(v_roles);

  SELECT coalesce(jsonb_agg(
    to_jsonb(m)||jsonb_build_object('estimatedCost',CASE WHEN v_portfolio THEN m."estimatedCost" ELSE '' END)
    ORDER BY m."createdAt" DESC,m."id" DESC),'[]'::jsonb)
  INTO v_materials FROM projectflow_import."Materials" m
  WHERE public.projectflow_material_request_visible(v_user,m);

  IF v_can_choose_context THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',t."id",'projectId',t."projectId",'title',t."title",'assignedTo',t."assignedTo") ORDER BY t."title"),'[]'::jsonb)
    INTO v_tasks FROM projectflow_import."Tasks" t
    WHERE (lower(t."assignedTo")=lower(v_user.username) OR EXISTS (
      SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=t."id" AND lower(s."assignedTo")=lower(v_user.username)
    )) AND (
      v_portfolio OR NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(trim(t."assignedTo")) AND 'project_manager'=ANY(public.projectflow_role_list(u.role,u.additional_roles)) )
    );
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',s."id",'taskId',s."taskId",'projectId',t."projectId",'text',s."text",'assignedTo',s."assignedTo") ORDER BY s."text"),'[]'::jsonb)
    INTO v_subtasks FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE lower(s."assignedTo")=lower(v_user.username) AND public.projectflow_task_visible_to_user(v_user,t."id")
      AND public.projectflow_subtask_visible_to_user(v_user,s."id");
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',j."id",'jobOrderNo',j."jobOrderNo",'title',coalesce(nullif(j."title",''),'Job Order'),
      'scheduledDate',j."scheduledDate",'finishDate',coalesce(nullif(j."finishDate",''),j."scheduledDate"),'targetTime',j."targetTime",'status',j."status")
      ORDER BY coalesce(nullif(j."finishDate",''),j."scheduledDate"),j."targetTime"),'[]'::jsonb)
    INTO v_jobs FROM projectflow_import."JobOrders" j WHERE lower(j."assignedTo")=lower(v_user.username) AND j."status" IN ('assigned','in-progress','revision');
  ELSE
    v_tasks:='[]'::jsonb; v_subtasks:='[]'::jsonb; v_jobs:='[]'::jsonb;
  END IF;

  IF v_warehouse_only THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('projectId',p."id",'projectName',p."name") ORDER BY p."name"),'[]'::jsonb) INTO v_projects
    FROM projectflow_import."Projects" p;
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',u.legacy_user_id,'fullName',u.full_name) ORDER BY u.full_name),'[]'::jsonb) INTO v_users
    FROM public.projectflow_app_users u WHERE u.status='active' AND u.legacy_user_id IN (
      SELECT DISTINCT referenced.user_id FROM projectflow_import."Materials" m
      CROSS JOIN LATERAL unnest(ARRAY[m."requestedBy",m."coordinatorApprovedBy",m."supervisorApprovedBy",m."purchaseRequestApprovedBy",m."purchaseOrderBy",m."confirmedBy",m."receivedBy",m."handoverBy",m."toolIssuedBy",m."toolReturnedBy"]) referenced(user_id)
      WHERE public.projectflow_material_request_visible(v_user,m) AND coalesce(referenced.user_id,'')<>''
    );
  ELSE
    v_projects:='[]'::jsonb; v_users:='[]'::jsonb;
  END IF;

  IF 'warehouse'=ANY(v_roles) OR 'admin'=ANY(v_roles) THEN
    SELECT coalesce(jsonb_agg(to_jsonb(tr) ORDER BY tr."createdAt",tr."id"),'[]'::jsonb) INTO v_transactions
    FROM projectflow_import."ToolTransactions" tr WHERE EXISTS (
      SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=tr."materialId" AND public.projectflow_material_request_visible(v_user,m)
    );
  ELSE v_transactions:='[]'::jsonb; END IF;

  RETURN jsonb_build_object('materials',coalesce(v_materials,'[]'::jsonb),'materialTaskOptions',coalesce(v_tasks,'[]'::jsonb),
    'materialSubtaskOptions',coalesce(v_subtasks,'[]'::jsonb),'materialJobOrderOptions',coalesce(v_jobs,'[]'::jsonb),
    'materialProjectReferences',coalesce(v_projects,'[]'::jsonb),'toolTransactions',coalesce(v_transactions,'[]'::jsonb),'users',coalesce(v_users,'[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_material_request(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_items jsonb; v_item jsonb; v_count integer; v_line_id text;
  v_group_id text; v_project_id text:=''; v_task_id text:=''; v_subtask_id text:=''; v_task_title text:=''; v_subtask_title text:='';
  v_job_id text:=''; v_job_no text:=''; v_job_title text:=''; v_item_type text; v_name text; v_unit text; v_quantity numeric; v_cost numeric; v_purchase_reference text; v_required text; v_now text; v_records jsonb:='[]'::jsonb;
  v_task record; v_subtask record; v_row jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') OR NOT (v_roles && ARRAY['admin','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat membuat pengajuan material/tools.' USING ERRCODE='42501';
  END IF;
  v_items:=p_data->'items';
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' THEN
    IF coalesce(p_data->>'jobOrderId','')<>'' THEN
      v_items:=jsonb_build_array(jsonb_build_object('itemName',p_data->>'itemName','quantity',p_data->>'quantity','unit',p_data->>'unit','estimatedCost',p_data->>'estimatedCost','purchaseReference',p_data->>'purchaseReference'));
    ELSE RAISE EXCEPTION 'Daftar item pengajuan tidak valid.'; END IF;
  END IF;
  v_count:=jsonb_array_length(v_items);
  IF v_count<1 OR v_count>40 THEN RAISE EXCEPTION 'Tambahkan minimal satu barang; satu pengajuan maksimal berisi 40 barang.'; END IF;
  v_item_type:=CASE WHEN p_data->>'itemType'='tool' THEN 'tool' ELSE 'material' END;
  v_required:=coalesce(p_data->>'requiredDate','');
  IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;

  v_job_id:=coalesce(p_data->>'jobOrderId','');
  IF v_job_id<>'' THEN
    IF coalesce(p_data->>'projectId','')<>'' OR coalesce(p_data->>'taskId','')<>'' OR coalesce(p_data->>'subtaskId','')<>'' THEN RAISE EXCEPTION 'Satu pengajuan hanya dapat dikaitkan ke proyek/task atau Job Order.'; END IF;
    SELECT j."jobOrderNo",j."title" INTO v_job_no,v_job_title FROM projectflow_import."JobOrders" j
      WHERE j."id"=v_job_id AND j."status" IN ('assigned','in-progress','revision') AND lower(j."assignedTo")=lower(v_user.username) FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Pilih Job Order aktif yang ditugaskan kepada Anda.' USING ERRCODE='42501'; END IF;
  ELSE
    v_project_id:=coalesce(p_data->>'projectId',''); v_task_id:=coalesce(p_data->>'taskId',''); v_subtask_id:=coalesce(p_data->>'subtaskId','');
    SELECT t.* INTO v_task FROM projectflow_import."Tasks" t
      WHERE t."id"=v_task_id AND t."projectId"=v_project_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Pilih task pada proyek yang dipilih untuk mengaitkan permintaan.'; END IF;
    IF NOT public.projectflow_material_can_access_project(v_user,v_project_id) OR NOT (
      lower(v_task."assignedTo")=lower(v_user.username)
      OR (v_roles && ARRAY['admin','supervisor','coordinator'])
      OR (v_roles && ARRAY['technician','rnd'] AND EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task_id AND lower(s."assignedTo")=lower(v_user.username)))
    ) THEN RAISE EXCEPTION 'Anda hanya dapat meminta kebutuhan untuk task yang ditugaskan kepada Anda atau task yang Anda kelola.' USING ERRCODE='42501'; END IF;
    v_task_title:=coalesce(v_task."title",'');
    IF v_subtask_id<>'' THEN
      SELECT s.* INTO v_subtask FROM projectflow_import."Subtasks" s
      WHERE s."id"=v_subtask_id AND s."taskId"=v_task_id AND lower(s."assignedTo")=lower(v_user.username);
      IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan hanya dapat dikaitkan ke subtask yang ditugaskan kepada Anda.' USING ERRCODE='42501'; END IF;
      v_subtask_title:=coalesce(v_subtask."text",'');
    ELSIF lower(v_task."assignedTo")<>lower(v_user.username) THEN
      RAISE EXCEPTION 'Pengajuan tingkat task hanya dapat dibuat oleh PIC task. Pilih subtask Anda jika hanya subtask yang ditugaskan kepada Anda.' USING ERRCODE='42501';
    END IF;
  END IF;

  v_group_id:=gen_random_uuid()::text; v_now:=now()::text;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) LOOP
    v_name:=trim(coalesce(v_item->>'itemName','')); v_unit:=trim(coalesce(v_item->>'unit','unit')); v_purchase_reference:=trim(coalesce(v_item->>'purchaseReference',''));
    IF v_name='' OR length(v_name)>200 THEN RAISE EXCEPTION 'Nama setiap barang wajib diisi (maksimal 200 karakter).'; END IF;
    IF length(v_purchase_reference)>2000 THEN RAISE EXCEPTION 'Referensi pembelian maksimal 2.000 karakter.'; END IF;
    BEGIN v_quantity:=(v_item->>'quantity')::numeric; v_cost:=coalesce(nullif(v_item->>'estimatedCost',''), '0')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah atau estimasi biaya tidak valid.'; END;
    IF v_quantity<=0 OR v_cost<0 OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_cost::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah setiap barang harus lebih dari nol dan estimasi biaya tidak boleh negatif.'; END IF;
    IF v_unit='' THEN v_unit:='unit'; END IF;
    v_line_id:=CASE WHEN v_records='[]'::jsonb THEN v_group_id ELSE gen_random_uuid()::text END;
    v_row:=jsonb_build_object(
      'id',v_line_id,'requestGroupId',v_group_id,'projectId',v_project_id,'taskId',v_task_id,'subtaskId',v_subtask_id,
      'taskTitle',v_task_title,'subtaskTitle',v_subtask_title,'jobOrderId',v_job_id,'jobOrderNo',v_job_no,'jobOrderTitle',v_job_title,
      'itemType',v_item_type,'itemCode','','itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,'requiredDate',v_required,
      'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'supplier','','status','warehouse-review','warehouseStatus','pending','warehouseAvailableQuantity','0','purchaseQuantity','0',
      'warehouseNote','','confirmedBy','','confirmedAt','','coordinatorApprovedBy','','coordinatorApprovedAt','','coordinatorApprovalNote',''
    ) || jsonb_build_object(
      'supervisorApprovedBy','','supervisorApprovedAt','','supervisorApprovalNote','','approvalRejectionBy','','approvalRejectionAt','','approvalRejectionNote','',
      'purchaseRequestApprovedBy','','purchaseRequestApprovedAt','','purchaseRequestReference','','provisionalPurchaseRequestReference','',
      'toolIssuedQuantity','0','toolReturnedQuantity','0','toolLoanStatus','not-issued','toolIssuedBy','','toolIssuedAt','',
      'toolReturnedBy','','toolReturnedAt','','toolReturnCondition','','toolReturnNote','','purchaseVerificationStatus','not-required',
      'supervisorVerifiedBy','','supervisorVerifiedAt','','supervisorVerificationNote','','coordinatorVerifiedBy','','coordinatorVerifiedAt','',
      'coordinatorVerificationNote','','purchaseOrderReference','','purchaseOrderBy','','purchaseOrderAt','','receivedQuantity','0','receivedBy','','receivedAt',''
    ) || jsonb_build_object(
      'handoverRecipientName','','handoverBy','','handoverAt','','handoverNote','','handoverDocumentReference','','approvalId','',
      'notes',coalesce(p_data->>'notes',''),'requestedBy',v_user.legacy_user_id,'createdAt',v_now,'updatedAt',v_now
    );
    INSERT INTO projectflow_import."Materials"
    SELECT r.* FROM jsonb_populate_record(NULL::projectflow_import."Materials",v_row) AS r;
    v_records:=v_records||jsonb_build_array(jsonb_build_object('id',v_line_id,'requestGroupId',v_group_id,'projectId',v_project_id,'taskId',v_task_id,'subtaskId',v_subtask_id,
      'taskTitle',v_task_title,'subtaskTitle',v_subtask_title,'jobOrderId',v_job_id,'jobOrderNo',v_job_no,'jobOrderTitle',v_job_title,'itemType',v_item_type,'itemCode','',
      'itemName',v_name,'quantity',v_quantity,'unit',v_unit,'requiredDate',v_required,'estimatedCost',v_cost,'purchaseReference',v_purchase_reference,'supplier','','status','warehouse-review','warehouseStatus','pending',
      'warehouseAvailableQuantity',0,'purchaseQuantity',0,'toolIssuedQuantity',0,'toolReturnedQuantity',0,'toolLoanStatus','not-issued','requestedBy',v_user.legacy_user_id,'createdAt',v_now,'updatedAt',v_now));
  END LOOP;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'create',v_group_id,'Membuat satu pengajuan '||CASE WHEN v_item_type='tool' THEN 'tools' ELSE 'material' END||' berisi '||v_count||' jenis barang.');
  RETURN jsonb_build_object('success',true,'id',v_group_id,'requestGroupId',v_group_id,'records',v_records,'record',v_records->0,'message','Satu pengajuan berhasil dibuat dengan '||v_count||' jenis barang.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_material_request(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_item projectflow_import."Materials"%ROWTYPE; v_group text; v_patch jsonb; v_required text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat memperbarui pengajuan ini.' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks pengajuan ini.' USING ERRCODE='42501'; END IF;
  IF (v_roles && ARRAY['technician','rnd']) AND NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Teknisi hanya dapat memperbarui pengajuan yang mereka buat.' USING ERRCODE='42501';
  END IF;
  v_patch:='{}'::jsonb;
  IF p_data ? 'requiredDate' THEN
    v_required:=coalesce(p_data->>'requiredDate','');
    IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;
    v_patch:=v_patch||jsonb_build_object('requiredDate',v_required);
  END IF;
  IF p_data ? 'notes' THEN v_patch:=v_patch||jsonb_build_object('notes',coalesce(p_data->>'notes','')); END IF;
  IF v_patch='{}'::jsonb THEN RAISE EXCEPTION 'Tidak ada perubahan pengajuan yang dapat disimpan.'; END IF;
  v_patch:=v_patch||jsonb_build_object('updatedAt',now()::text);
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM public.projectflow_material_patch_group(v_group,v_patch);
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Memperbarui tanggal kebutuhan atau catatan pengajuan.');
  RETURN jsonb_build_object('success',true,'requestGroupId',v_group,'message','Pengajuan berhasil diperbarui.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_update_material_request(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_update_material_request(text,jsonb) TO authenticated;

REVOKE ALL ON FUNCTION public.projectflow_material_can_access_project(public.projectflow_app_users,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_visible(public.projectflow_app_users,projectflow_import."Materials") FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_group_key(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_line(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_group(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_quantity_map(text[],jsonb,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_log(text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_materials(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_material_request(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_materials(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_material_request(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 11_materials_tracker_api.sql =====


-- ===== BEGIN SOURCE: 12_material_actions_api.sql =====
-- Transisi status Material & Tools Tracker. Semua perubahan satu transaksi
-- dijalankan dalam satu RPC Postgres sehingga tidak tersimpan setengah jalan.
-- Jalankan setelah 11_materials_tracker_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_material_action(p_action text,p_args jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_record projectflow_import."Materials"%ROWTYPE;
  v_item projectflow_import."Materials"%ROWTYPE; v_group text; v_ids text[]; v_receiving_ids text[];
  v_id text; v_status text; v_decision text; v_note text; v_reference text; v_recipient text; v_verifier text; v_other text;
  v_quantity_map jsonb; v_patch jsonb; v_quantity numeric; v_requested numeric; v_available numeric; v_purchase numeric;
  v_received numeric; v_prior numeric; v_issued numeric; v_returned numeric; v_condition text; v_entry jsonb;
  v_now text; v_short text; v_pr text; v_po text; v_ref text; v_has_purchase boolean; v_other_done boolean;
  v_complete boolean; v_results jsonb:='[]'::jsonb; v_changed integer:=0; v_returned_ids text[]:=ARRAY[]::text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') THEN RAISE EXCEPTION 'Menu Material & Tools Tracker belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_id:=coalesce(p_args->>0,'');
  IF v_id='' THEN RAISE EXCEPTION 'Nomor pengajuan tidak valid.'; END IF;
  SELECT * INTO v_record FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  v_group:=coalesce(nullif(v_record."requestGroupId",''),v_record."id");
  SELECT array_agg(m."id" ORDER BY m."createdAt",m."id") INTO v_ids FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  IF coalesce(array_length(v_ids,1),0)=0 THEN RAISE EXCEPTION 'Daftar barang pada pengajuan tidak ditemukan.'; END IF;
  v_now:=now()::text; v_short:=upper(left(regexp_replace(v_group,'[^A-Za-z0-9]','','g'),8));

  IF p_action='confirmMaterialAvailability' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat memeriksa ketersediaan.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" NOT IN ('warehouse-review','requested','available','partial','purchase-needed','purchase-verification','received','partially-received')) THEN RAISE EXCEPTION 'Pengajuan sudah melewati tahap pemeriksaan Warehouse.'; END IF;
    v_quantity_map:=public.projectflow_material_quantity_map(v_ids,p_args->2,'jumlah tersedia');
    v_has_purchase:=false;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0);
      IF v_quantity<0 OR v_quantity>v_requested THEN RAISE EXCEPTION 'Jumlah tersedia harus antara nol dan jumlah yang diminta untuk %.',v_item."itemName"; END IF;
      v_purchase:=greatest(0,v_requested-v_quantity); IF v_purchase>0 THEN v_has_purchase:=true; END IF;
      v_patch:=jsonb_build_object('warehouseStatus',CASE WHEN v_quantity>=v_requested THEN 'available' WHEN v_quantity>0 THEN 'partial' ELSE 'purchase-needed' END,
        'warehouseAvailableQuantity',v_quantity::text,'purchaseQuantity',v_purchase::text,'warehouseNote',coalesce(p_args->>3,''),
        'confirmedBy',v_user.legacy_user_id,'confirmedAt',v_now,'status','coordinator-review','coordinatorApprovedBy','','coordinatorApprovedAt','',
        'coordinatorApprovalNote','','supervisorApprovedBy','','supervisorApprovedAt','','supervisorApprovalNote','',
        'approvalRejectionBy','','approvalRejectionAt','','approvalRejectionNote','','purchaseRequestApprovedBy','','purchaseRequestApprovedAt','',
        'purchaseRequestReference','','provisionalPurchaseRequestReference',CASE WHEN v_purchase>0 THEN 'PR-S-ATAP-'||v_short ELSE '' END,
        'purchaseOrderReference','','purchaseOrderBy','','purchaseOrderAt','','purchaseVerificationStatus',CASE WHEN v_purchase>0 THEN 'provisional' ELSE 'not-required' END,
        'supervisorVerifiedBy','','supervisorVerifiedAt','','supervisorVerificationNote','','coordinatorVerifiedBy','','coordinatorVerifiedAt','',
        'coordinatorVerificationNote','','receivedQuantity','0','receivedBy','','receivedAt','','handoverRecipientName','','handoverBy','','handoverAt','',
        'handoverNote','','handoverDocumentReference','','updatedAt',v_now);
      PERFORM public.projectflow_material_patch_line(v_id,v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mengonfirmasi ketersediaan untuk '||array_length(v_ids,1)||' jenis barang.');
    RETURN jsonb_build_object('success',true,'message',CASE WHEN v_has_purchase THEN 'Pemeriksaan Warehouse selesai. Pengajuan menunggu persetujuan Koordinator dan Supervisor.' ELSE 'Pemeriksaan Warehouse selesai. Pengajuan menunggu persetujuan Koordinator dan Supervisor.' END);
  ELSIF p_action='reviewMaterialRequest' THEN
    v_decision:=coalesce(p_args->>1,''); v_note:=trim(coalesce(p_args->>2,''));
    IF v_decision NOT IN ('approved','rejected') THEN RAISE EXCEPTION 'Pilih keputusan persetujuan yang valid.'; END IF;
    IF v_record."requestedBy"=v_user.legacy_user_id THEN RAISE EXCEPTION 'Pemohon tidak dapat menyetujui atau menolak permintaannya sendiri.'; END IF;
    v_status:=CASE v_record."status" WHEN 'coordinator-review' THEN 'coordinator' WHEN 'supervisor-review' THEN 'supervisor' ELSE '' END;
    IF v_status='' OR NOT (v_status=ANY(v_roles)) THEN RAISE EXCEPTION 'Permintaan ini tidak menunggu persetujuan role Anda.' USING ERRCODE='42501'; END IF;
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks permintaan ini.' USING ERRCODE='42501'; END IF;
    IF v_decision='rejected' AND v_note='' THEN RAISE EXCEPTION 'Catatan wajib diisi saat menolak kebutuhan.'; END IF;
    IF v_decision='rejected' THEN
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','rejected','approvalRejectionBy',v_user.legacy_user_id,'approvalRejectionAt',v_now,'approvalRejectionNote',v_note,'updatedAt',v_now));
    ELSIF v_status='coordinator' THEN
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','supervisor-review','coordinatorApprovedBy',v_user.legacy_user_id,'coordinatorApprovedAt',v_now,'coordinatorApprovalNote',v_note,'updatedAt',v_now));
    ELSE
      IF coalesce(v_record."coordinatorApprovedBy",'')='' THEN RAISE EXCEPTION 'Persetujuan Koordinator harus tercatat sebelum Supervisor.'; END IF;
      IF v_record."coordinatorApprovedBy"=v_user.legacy_user_id THEN RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus dilakukan oleh dua pengguna berbeda.'; END IF;
      v_has_purchase:=coalesce(nullif(v_record."purchaseQuantity",'')::numeric,0)>0;
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status',CASE WHEN v_has_purchase THEN 'purchase-request' ELSE 'ready-for-handover' END,
        'supervisorApprovedBy',v_user.legacy_user_id,'supervisorApprovedAt',v_now,'supervisorApprovalNote',v_note,'purchaseRequestReference','',
        'purchaseVerificationStatus',CASE WHEN v_has_purchase THEN 'provisional' ELSE 'not-required' END,'updatedAt',v_now));
    END IF;
    SELECT bool_and(m."status" IN ('purchase-request','ready-for-handover','rejected')) INTO v_complete FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids);
    IF coalesce(v_complete,false) THEN
      SELECT count(*)>0 INTO v_has_purchase FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request';
      IF v_has_purchase THEN
        v_pr:='PR-ATAP-'||v_short;
        UPDATE projectflow_import."Materials" SET "purchaseRequestReference"=v_pr,"purchaseVerificationStatus"='final',"updatedAt"=v_now
          WHERE "id"=ANY(v_ids) AND "status"='purchase-request';
      END IF;
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,CASE WHEN v_decision='approved' THEN 'Menyetujui' ELSE 'Menolak' END||' satu jenis barang pada tahap '||v_status||'.');
    RETURN jsonb_build_object('success',true,'id',v_id,'requestGroupId',v_group,'status',CASE WHEN v_decision='rejected' THEN 'rejected' WHEN v_status='coordinator' THEN 'supervisor-review' WHEN coalesce(nullif(v_record."purchaseQuantity",'')::numeric,0)>0 THEN 'purchase-request' ELSE 'ready-for-handover' END,'message','Keputusan persetujuan berhasil disimpan.');
  ELSIF p_action='verifyMaterialPurchase' THEN
    v_verifier:=coalesce(p_args->>1,''); v_note:=coalesce(p_args->>2,'');
    IF v_verifier NOT IN ('supervisor','coordinator') OR NOT (v_verifier=ANY(v_roles)) THEN RAISE EXCEPTION 'Pilih verifikasi sesuai role Supervisor atau Koordinator Anda.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" NOT IN ('purchase-verification','purchase-needed')) THEN RAISE EXCEPTION 'Permintaan tidak sedang menunggu verifikasi pembelian.'; END IF;
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks permintaan ini.' USING ERRCODE='42501'; END IF;
    v_other:=CASE WHEN v_verifier='supervisor' THEN 'coordinator' ELSE 'supervisor' END;
    IF v_verifier='supervisor' AND coalesce(v_record."supervisorVerifiedBy",'')<>'' OR v_verifier='coordinator' AND coalesce(v_record."coordinatorVerifiedBy",'')<>'' THEN RAISE EXCEPTION 'Verifikasi role ini sudah tercatat.'; END IF;
    IF (v_other='supervisor' AND v_record."supervisorVerifiedBy"=v_user.legacy_user_id) OR (v_other='coordinator' AND v_record."coordinatorVerifiedBy"=v_user.legacy_user_id) THEN RAISE EXCEPTION 'Verifikasi Supervisor dan Koordinator harus dilakukan oleh dua pengguna berbeda.'; END IF;
    v_other_done:=CASE WHEN v_other='supervisor' THEN coalesce(v_record."supervisorVerifiedBy",'')<>'' ELSE coalesce(v_record."coordinatorVerifiedBy",'')<>'' END;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id;
      v_patch:=jsonb_build_object('purchaseQuantity',coalesce(v_item."purchaseQuantity",(coalesce(nullif(v_item."quantity",'')::numeric,0)-coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0))::text),
        'purchaseVerificationStatus',CASE WHEN v_other_done THEN 'verified' WHEN v_verifier='supervisor' THEN 'waiting-coordinator' ELSE 'waiting-supervisor' END,
        'status',CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,'updatedAt',v_now);
      IF v_verifier='supervisor' THEN v_patch:=v_patch||jsonb_build_object('supervisorVerifiedBy',v_user.legacy_user_id,'supervisorVerifiedAt',v_now,'supervisorVerificationNote',v_note);
      ELSE v_patch:=v_patch||jsonb_build_object('coordinatorVerifiedBy',v_user.legacy_user_id,'coordinatorVerifiedAt',v_now,'coordinatorVerificationNote',v_note); END IF;
      PERFORM public.projectflow_material_patch_line(v_id,v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Verifikasi pembelian oleh '||v_verifier||CASE WHEN v_other_done THEN '; verifikasi lengkap.' ELSE '.' END);
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,'message',CASE WHEN v_other_done THEN 'Verifikasi lengkap. Permintaan menunggu Purchase Order Manager.' ELSE 'Verifikasi tersimpan; menunggu role '||v_other||'.' END);
  ELSIF p_action IN ('createMaterialPurchaseOrder','approveMaterialPurchaseRequest') THEN
    IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat memproses PR/PO.' USING ERRCODE='42501'; END IF;
    v_reference:=trim(coalesce(p_args->>1,''));
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks PR/PO ini.' USING ERRCODE='42501'; END IF;
    IF p_action='createMaterialPurchaseOrder' THEN
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND (m."status"<>'purchase-approved' OR m."purchaseVerificationStatus"<>'verified')) THEN RAISE EXCEPTION 'PO hanya dapat dibuat setelah verifikasi Koordinator dan Supervisor lengkap.'; END IF;
      IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND coalesce(nullif(m."purchaseQuantity",'')::numeric,0)>0) THEN RAISE EXCEPTION 'Tidak ada barang yang perlu dibeli.'; END IF;
      v_po:=coalesce(nullif(v_reference,''),'PO-ATAP-'||v_short);
      UPDATE projectflow_import."Materials" SET "status"='purchase-order',"purchaseOrderReference"=v_po,"purchaseOrderBy"=v_user.legacy_user_id,"purchaseOrderAt"=v_now,"updatedAt"=v_now WHERE "id"=ANY(v_ids);
      v_pr:=coalesce(nullif(v_record."purchaseRequestReference",''),'PR-ATAP-'||v_short);
    ELSE
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" IN ('warehouse-review','requested','coordinator-review','supervisor-review','purchase-order')) THEN RAISE EXCEPTION 'PR diproses setelah keputusan Koordinator dan Supervisor lengkap.'; END IF;
      IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request' AND coalesce(nullif(m."purchaseQuantity",'')::numeric,0)>0) THEN RAISE EXCEPTION 'Tidak ada barang yang disetujui untuk dibeli.'; END IF;
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request' AND (coalesce(m."coordinatorApprovedBy",'')='' OR coalesce(m."supervisorApprovedBy",'')='')) THEN RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus lengkap.'; END IF;
      v_pr:=coalesce(nullif(v_record."purchaseRequestReference",''),'PR-ATAP-'||v_short); v_po:=coalesce(nullif(v_reference,''),'PO-ATAP-'||v_short);
      UPDATE projectflow_import."Materials" SET "status"='purchase-order',"purchaseRequestApprovedBy"=v_user.legacy_user_id,"purchaseRequestApprovedAt"=v_now,
        "purchaseRequestReference"=v_pr,"purchaseOrderReference"=v_po,"purchaseOrderBy"=v_user.legacy_user_id,"purchaseOrderAt"=v_now,"updatedAt"=v_now
        WHERE "id"=ANY(v_ids) AND "status"='purchase-request';
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Memproses PR '||v_pr||' dan PO '||v_po||'.');
    RETURN jsonb_build_object('success',true,'status','purchase-order','reference',v_po,'purchaseRequestReference',v_pr,'requestGroupId',v_group,'message','PR/PO berhasil dicatat untuk pengajuan ini.');
  ELSIF p_action='markMaterialReceived' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat penerimaan barang.' USING ERRCODE='42501'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" IN ('purchase-request-approved','purchase-order','partially-received');
    IF coalesce(array_length(v_receiving_ids,1),0)=0 THEN RAISE EXCEPTION 'Barang hanya dapat diterima setelah PR disetujui Manager dan PO terbit.'; END IF;
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah diterima kumulatif'); v_note:=coalesce(p_args->>2,''); v_complete:=true;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_prior:=coalesce(nullif(v_item."receivedQuantity",'')::numeric,0); v_purchase:=coalesce(nullif(v_item."purchaseQuantity",'')::numeric,0);
      IF v_quantity<v_prior OR v_quantity>v_purchase THEN RAISE EXCEPTION 'Jumlah penerimaan kumulatif tidak valid untuk %.',v_item."itemName"; END IF;
      v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0); v_available:=coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0);
      v_status:=CASE WHEN v_available+v_quantity>=v_requested THEN 'ready-for-handover' ELSE 'partially-received' END;
      IF v_quantity>v_prior THEN
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status',v_status,'warehouseStatus',CASE WHEN v_available+v_quantity>=v_requested THEN 'available' WHEN v_available+v_quantity>0 THEN 'partial' ELSE 'purchase-needed' END,'receivedQuantity',v_quantity::text,'receivedBy',v_user.legacy_user_id,'receivedAt',v_now,'warehouseNote',v_note,'updatedAt',v_now));
        v_changed:=v_changed+1;
      END IF;
      IF v_status<>'ready-for-handover' THEN v_complete:=false; END IF;
    END LOOP;
    IF v_changed=0 THEN RAISE EXCEPTION 'Masukkan penerimaan baru untuk setidaknya satu barang.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mencatat penerimaan barang PO.');
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_complete THEN 'ready-for-handover' ELSE 'partially-received' END,'requestGroupId',v_group,'message',CASE WHEN v_complete THEN 'Barang yang dibeli sudah lengkap dan siap diserahterimakan.' ELSE 'Penerimaan parsial berhasil dicatat.' END);
  ELSIF p_action='recordMaterialHandover' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat serah terima.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"='tool') THEN RAISE EXCEPTION 'Gunakan pencatatan peminjaman untuk tools.'; END IF;
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0))) THEN RAISE EXCEPTION 'Serah terima menunggu seluruh barang yang disetujui lengkap.'; END IF;
    v_recipient:=trim(coalesce(p_args->>1,v_record."handoverRecipientName",v_record."requestedBy",'')); v_note:=trim(coalesce(p_args->>2,''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama penerima wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'ST-ATAP-'||v_short);
    UPDATE projectflow_import."Materials" SET "status"='handed-over',"handoverRecipientName"=v_recipient,"handoverBy"=v_user.legacy_user_id,"handoverAt"=v_now,"handoverNote"=v_note,"handoverDocumentReference"=v_ref,"updatedAt"=v_now WHERE "id"=ANY(v_ids) AND "status"<>'rejected';
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse menyerahkan material kepada '||v_recipient||'.');
    RETURN jsonb_build_object('success',true,'status','handed-over','reference',v_ref,'requestGroupId',v_group,'message','Serah terima material dicatat.');
  ELSIF p_action='recordToolIssue' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat peminjaman tools.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"<>'tool') THEN RAISE EXCEPTION 'Peminjaman hanya tersedia untuk pengajuan tools.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0) OR coalesce(nullif(m."toolIssuedQuantity",'')::numeric,0)>coalesce(nullif(m."toolReturnedQuantity",'')::numeric,0))) THEN RAISE EXCEPTION 'Seluruh tools harus tersedia dan belum memiliki pinjaman aktif.'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected';
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah pinjaman'); v_note:=coalesce(p_args->>2,''); v_recipient:=trim(coalesce(p_args->>3,v_record."handoverRecipientName",v_record."requestedBy",''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama peminjam wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'PMJ-ATAP-'||v_short);
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0);
      IF v_quantity<>v_requested THEN RAISE EXCEPTION 'Peminjaman harus mencakup jumlah penuh untuk %.',v_item."itemName"; END IF;
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','handed-over','toolIssuedQuantity',(coalesce(nullif(v_item."toolIssuedQuantity",'')::numeric,0)+v_quantity)::text,'toolLoanStatus','loaned','toolIssuedBy',v_user.legacy_user_id,'toolIssuedAt',v_now,'handoverRecipientName',v_recipient,'handoverBy',v_user.legacy_user_id,'handoverAt',v_now,'handoverNote',v_note,'handoverDocumentReference',v_ref,'updatedAt',v_now));
      INSERT INTO projectflow_import."ToolTransactions" ("id","materialId","itemName","itemCode","unit","projectId","jobOrderId","taskId","subtaskId","transactionType","quantity","condition","note","actorId","createdAt")
        VALUES (gen_random_uuid()::text,v_item."id",v_item."itemName",v_item."itemCode",v_item."unit",v_item."projectId",v_item."jobOrderId",v_item."taskId",v_item."subtaskId",'issued',v_quantity::text,'',v_note,v_user.legacy_user_id,v_now);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse meminjamkan tools kepada '||v_recipient||'.');
    RETURN jsonb_build_object('success',true,'reference',v_ref,'requestGroupId',v_group,'message','Peminjaman tools berhasil dicatat.');
  ELSIF p_action='recordToolReturn' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat pengembalian tools.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"<>'tool') THEN RAISE EXCEPTION 'Pengembalian hanya tersedia untuk pengajuan tools.'; END IF;
    IF jsonb_typeof(p_args->1)='array' THEN
      FOR v_entry IN SELECT value FROM jsonb_array_elements(p_args->1) LOOP
        v_id:=coalesce(v_entry->>'id',v_entry->>'itemId',v_entry->>'materialId','');
        IF v_id='' OR NOT (v_id=ANY(v_ids)) OR v_id=ANY(v_returned_ids) THEN RAISE EXCEPTION 'Daftar pengembalian berisi barang yang tidak termasuk pengajuan atau duplikat.'; END IF;
        v_returned_ids:=array_append(v_returned_ids,v_id);
        SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
        BEGIN v_quantity:=(v_entry->>'quantity')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah pengembalian tidak valid.'; END;
        v_condition:=coalesce(v_entry->>'condition',''); v_note:=coalesce(v_entry->>'note','');
        v_issued:=coalesce(nullif(v_item."toolIssuedQuantity",'')::numeric,0); v_returned:=coalesce(nullif(v_item."toolReturnedQuantity",'')::numeric,0);
        IF v_quantity IS NULL OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_quantity<=0 OR v_quantity>v_issued-v_returned THEN RAISE EXCEPTION 'Jumlah pengembalian melebihi tools yang masih dipinjam atau tidak valid.'; END IF;
        IF v_condition NOT IN ('good','damaged','lost') OR (v_condition IN ('damaged','lost') AND trim(v_note)='') THEN RAISE EXCEPTION 'Kondisi harus valid dan catatan wajib diisi untuk barang rusak/hilang.'; END IF;
        v_returned:=v_returned+v_quantity; v_status:=CASE WHEN v_condition='lost' THEN 'lost' WHEN v_returned>=v_issued THEN 'returned' ELSE 'partially-returned' END;
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('toolReturnedQuantity',v_returned::text,'toolLoanStatus',v_status,'toolReturnCondition',v_condition,'toolReturnNote',v_note,'toolReturnedBy',v_user.legacy_user_id,'toolReturnedAt',v_now,'updatedAt',v_now));
        INSERT INTO projectflow_import."ToolTransactions" ("id","materialId","itemName","itemCode","unit","projectId","jobOrderId","taskId","subtaskId","transactionType","quantity","condition","note","actorId","createdAt")
          VALUES (gen_random_uuid()::text,v_item."id",v_item."itemName",v_item."itemCode",v_item."unit",v_item."projectId",v_item."jobOrderId",v_item."taskId",v_item."subtaskId",'returned',v_quantity::text,v_condition,v_note,v_user.legacy_user_id,v_now);
        v_results:=v_results||jsonb_build_array(jsonb_build_object('id',v_id,'returnedQuantity',v_returned,'loanStatus',v_status)); v_changed:=v_changed+1;
      END LOOP;
    ELSE
      RAISE EXCEPTION 'Daftar pengembalian per item tidak valid.';
    END IF;
    IF v_changed=0 THEN RAISE EXCEPTION 'Pilih setidaknya satu tools yang dikembalikan.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mencatat pengembalian '||v_changed||' jenis tools.');
    RETURN jsonb_build_object('success',true,'results',v_results,'requestGroupId',v_group,'message','Pengembalian tools berhasil dicatat.');
  ELSE
    RAISE EXCEPTION 'Aksi Material & Tools belum dikenal.';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_material_action(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_material_action(text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_can_access_project(public.projectflow_app_users,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_visible(public.projectflow_app_users,projectflow_import."Materials") FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_group_key(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_line(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_group(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_quantity_map(text[],jsonb,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_log(text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_materials(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_material_request(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_materials(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_material_request(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;

-- ===== END SOURCE: 12_material_actions_api.sql =====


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
