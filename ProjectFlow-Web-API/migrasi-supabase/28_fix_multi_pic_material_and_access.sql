-- 28_fix_multi_pic_material_and_access.sql
-- Perbaikan regresi multi-PIC dari 13_material_reference_photos_bulk_approval.sql
-- dan 5 fungsi lain yang masih membandingkan kolom skalar "assignedTo" secara langsung
-- alih-alih menggunakan helper multi-PIC public.projectflow_user_is_assignee(...).

DO $$
DECLARE
  v_def text;
  v_sig text;
BEGIN
  -- 1. projectflow_create_material_request(jsonb)
  v_def := pg_get_functiondef('public.projectflow_create_material_request(jsonb)'::regprocedure);
  v_def := regexp_replace(
    v_def,
    'lower\(\s*j\."assignedTo"\s*\)\s*=\s*lower\(\s*v_user\.username\s*\)',
    'public.projectflow_user_is_assignee(v_user.username,j."assignedUsernames",j."assignedTo")',
    'gi'
  );
  v_def := regexp_replace(
    v_def,
    'lower\(\s*v_task\."assignedTo"\s*\)\s*=\s*lower\(\s*v_user\.username\s*\)',
    'public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")',
    'gi'
  );
  v_def := regexp_replace(
    v_def,
    'lower\(\s*v_task\."assignedTo"\s*\)\s*<>\s*lower\(\s*v_user\.username\s*\)',
    'NOT public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")',
    'gi'
  );
  v_def := regexp_replace(
    v_def,
    'lower\(\s*s\."assignedTo"\s*\)\s*=\s*lower\(\s*v_user\.username\s*\)',
    'public.projectflow_user_is_assignee(v_user.username,s."assignedUsernames",s."assignedTo")',
    'gi'
  );
  IF position('projectflow_user_is_assignee(v_user.username,j."assignedUsernames",j."assignedTo")' IN v_def) = 0
     OR v_def ~* 'lower\(\s*j\."assignedTo"'
     OR v_def ~* 'lower\(\s*v_task\."assignedTo"'
     OR v_def ~* 'lower\(\s*s\."assignedTo"' THEN
    RAISE EXCEPTION 'Assertion gagal pada projectflow_create_material_request(jsonb).';
  END IF;
  EXECUTE v_def;

  -- 2. projectflow_can_manage_project_document, projectflow_can_read_project_document,
  --    projectflow_create_workflow_record, projectflow_update_workflow_record
  FOREACH v_sig IN ARRAY ARRAY[
    'public.projectflow_can_manage_project_document(text)',
    'public.projectflow_can_read_project_document(text)',
    'public.projectflow_create_workflow_record(text,jsonb)',
    'public.projectflow_update_workflow_record(text,text,jsonb)'
  ] LOOP
    v_def := pg_get_functiondef(v_sig::regprocedure);
    v_def := regexp_replace(
      v_def,
      'lower\(\s*t\."assignedTo"\s*\)\s*=\s*lower\(\s*v_user\.username\s*\)',
      'public.projectflow_user_is_assignee(v_user.username,t."assignedUsernames",t."assignedTo")',
      'gi'
    );
    v_def := regexp_replace(
      v_def,
      'lower\(\s*s\."assignedTo"\s*\)\s*=\s*lower\(\s*v_user\.username\s*\)',
      'public.projectflow_user_is_assignee(v_user.username,s."assignedUsernames",s."assignedTo")',
      'gi'
    );
    IF v_def ~* 'lower\(\s*t\."assignedTo"' OR v_def ~* 'lower\(\s*s\."assignedTo"' THEN
      RAISE EXCEPTION 'Assertion gagal pada %.', v_sig;
    END IF;
    EXECUTE v_def;
  END LOOP;

  -- 3. projectflow_review_job_order(text,text,text)
  v_def := pg_get_functiondef('public.projectflow_review_job_order(text,text,text)'::regprocedure);
  IF position('v_item."issuedBy",v_item."assignedTo",v_item."approverUsername"' IN v_def) = 0
     AND position('coalesce(v_item."assignedUsernames",v_item."assignedTo")' IN v_def) = 0 THEN
    RAISE EXCEPTION 'Signature argumen projectflow_can_view_job_order tidak ditemukan pada projectflow_review_job_order.';
  END IF;
  v_def := replace(
    v_def,
    'v_item."issuedBy",v_item."assignedTo",v_item."approverUsername"',
    'v_item."issuedBy",coalesce(v_item."assignedUsernames",v_item."assignedTo"),v_item."approverUsername"'
  );
  EXECUTE v_def;
END;
$$;

NOTIFY pgrst, 'reload schema';
