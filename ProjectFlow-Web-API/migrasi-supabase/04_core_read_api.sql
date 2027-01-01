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
