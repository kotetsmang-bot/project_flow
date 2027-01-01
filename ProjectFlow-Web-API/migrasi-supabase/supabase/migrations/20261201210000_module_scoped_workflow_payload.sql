-- Keep the shared app-user/session payload, but only send large task arrays
-- when the requested screen needs them. Also return the existing field-form
-- creator permission instead of forcing the UI to hide all create actions.
BEGIN;

DO $migration$
DECLARE
  v_def text;
  v_old text;
  v_new text;
BEGIN
  v_def := pg_get_functiondef('public.projectflow_get_workflow_data(jsonb)'::regprocedure);

  v_old := $old$  v_task_menu boolean;$old$;
  v_new := $new$  v_task_menu boolean;
  v_request_module text := coalesce(p_options->>'module','');
  v_request_bootstrap boolean := coalesce((p_options->>'bootstrap')::boolean,false);$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Deklarasi pemuatan workflow tidak cocok; tidak ada perubahan yang diterapkan.';
  END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$v_task_menu := v_menu_permissions && ARRAY['projects','monitoring','my-tasks','kanban','calendar','reports'];$old$;
  v_new := $new$v_task_menu := v_request_module = ''
    OR v_request_bootstrap
    OR (v_request_module = ANY(v_menu_permissions)
      AND v_request_module = ANY(ARRAY['dashboard','projects','monitoring','my-tasks','kanban','calendar','archive','reports','team','users']));$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Aturan menu workflow tidak cocok; tidak ada perubahan yang diterapkan.';
  END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$'canManageRoleMenus', v_roles && ARRAY['admin','project_manager'], 'canCreateFieldForms', false$old$;
  v_new := $new$'canManageRoleMenus', v_roles && ARRAY['admin','project_manager'], 'canCreateFieldForms', public.projectflow_field_form_actor_can_create()$new$;
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Penanda izin Form Lapangan tidak cocok; tidak ada perubahan yang diterapkan.';
  END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$'users', CASE WHEN v_warehouse_only THEN '[]'::jsonb ELSE v_users END,$old$;
  v_new := $new$'users', CASE WHEN NOT v_task_menu THEN NULL WHEN v_warehouse_only THEN '[]'::jsonb ELSE v_users END,$new$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'Field users tidak cocok.'; END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$    'tasks', v_tasks,$old$;
  v_new := $new$    'tasks', CASE WHEN v_task_menu THEN v_tasks ELSE NULL END,$new$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'Field tasks tidak cocok.'; END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$    'projectTasks', v_project_tasks,$old$;
  v_new := $new$    'projectTasks', CASE WHEN v_task_menu THEN v_project_tasks ELSE NULL END,$new$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'Field projectTasks tidak cocok.'; END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$    'mySubtasks', v_subtasks
  );
END;$old$;
  v_new := $new$    'mySubtasks', CASE WHEN v_task_menu THEN v_subtasks ELSE NULL END
  ));
END;$new$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'Penutup payload workflow tidak cocok.'; END IF;
  v_def := replace(v_def, v_old, v_new);

  v_old := $old$  RETURN jsonb_build_object(
    'actor',$old$;
  v_new := $new$  RETURN jsonb_strip_nulls(jsonb_build_object(
    'actor',$new$;
  IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'Awal payload workflow tidak cocok.'; END IF;
  v_def := replace(v_def, v_old, v_new);

  EXECUTE v_def;
END;
$migration$;

NOTIFY pgrst, 'reload schema';
COMMIT;
