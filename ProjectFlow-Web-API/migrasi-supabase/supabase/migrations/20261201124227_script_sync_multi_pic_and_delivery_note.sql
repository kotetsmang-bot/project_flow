-- Synchronize Script additions with the Flare API:
-- shared PIC assignment for tasks, subtasks, and Job Orders; editable Job Order
-- evidence captions; and the Surat Jalan field form.
BEGIN;

ALTER TABLE projectflow_import."Tasks" ADD COLUMN IF NOT EXISTS "assignedUsernames" text;
ALTER TABLE projectflow_import."Subtasks" ADD COLUMN IF NOT EXISTS "assignedUsernames" text;
ALTER TABLE projectflow_import."JobOrders" ADD COLUMN IF NOT EXISTS "assignedUsernames" text;

UPDATE projectflow_import."Tasks"
SET "assignedUsernames"=to_jsonb(ARRAY[trim("assignedTo")])::text
WHERE coalesce("assignedUsernames",'')='' AND coalesce(trim("assignedTo"),'')<>'';
UPDATE projectflow_import."Subtasks"
SET "assignedUsernames"=to_jsonb(ARRAY[trim("assignedTo")])::text
WHERE coalesce("assignedUsernames",'')='' AND coalesce(trim("assignedTo"),'')<>'';
UPDATE projectflow_import."JobOrders"
SET "assignedUsernames"=to_jsonb(ARRAY[trim("assignedTo")])::text
WHERE coalesce("assignedUsernames",'')='' AND coalesce(trim("assignedTo"),'')<>'';

CREATE OR REPLACE FUNCTION public.projectflow_assignee_usernames(p_assigned_usernames text,p_primary text DEFAULT '')
RETURNS text[] LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_json jsonb; v_names text[]:=ARRAY[]::text[]; v_name text;
BEGIN
  IF coalesce(trim(p_assigned_usernames),'')<>'' THEN
    BEGIN v_json:=p_assigned_usernames::jsonb; EXCEPTION WHEN others THEN v_json:=NULL; END;
    IF jsonb_typeof(v_json)='array' THEN
      FOR v_name IN SELECT value FROM jsonb_array_elements_text(v_json) LOOP
        v_name:=lower(trim(v_name));
        IF v_name<>'' AND NOT v_name=ANY(v_names) THEN v_names:=array_append(v_names,v_name); END IF;
      END LOOP;
    ELSIF jsonb_typeof(v_json)='string' THEN
      v_name:=lower(trim(v_json #>> '{}'));
      IF v_name<>'' THEN v_names:=array_append(v_names,v_name); END IF;
    END IF;
  END IF;
  v_name:=lower(trim(coalesce(p_primary,'')));
  IF v_name<>'' AND NOT v_name=ANY(v_names) THEN v_names:=array_append(v_names,v_name); END IF;
  RETURN v_names;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_user_is_assignee(p_username text,p_assigned_usernames text,p_primary text DEFAULT '')
RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path = '' AS $$
  SELECT lower(trim(coalesce(p_username,'')))=ANY(public.projectflow_assignee_usernames(p_assigned_usernames,p_primary))
$$;

CREATE OR REPLACE FUNCTION public.projectflow_resolve_assignee_usernames(
  p_requested jsonb,p_primary text,p_project_id text,p_allowed_roles text[] DEFAULT NULL,p_require_project_member boolean DEFAULT false
) RETURNS text[] LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_input jsonb; v_raw text; v_name text; v_assignee public.projectflow_app_users%ROWTYPE; v_project record;
  v_members text[]:=ARRAY[]::text[]; v_result text[]:=ARRAY[]::text[]; v_count integer:=0;
BEGIN
  IF p_requested IS NULL OR p_requested='null'::jsonb THEN
    v_input:=to_jsonb(ARRAY[trim(coalesce(p_primary,''))]);
  ELSIF jsonb_typeof(p_requested)='array' THEN
    v_input:=p_requested;
  ELSIF jsonb_typeof(p_requested)='string' THEN
    v_raw:=p_requested #>> '{}';
    BEGIN v_input:=v_raw::jsonb; EXCEPTION WHEN others THEN v_input:=NULL; END;
    IF jsonb_typeof(v_input) IS DISTINCT FROM 'array' THEN v_input:=to_jsonb(ARRAY[v_raw]); END IF;
  ELSE
    RAISE EXCEPTION 'Daftar PIC tidak valid.';
  END IF;
  IF jsonb_array_length(v_input)<1 OR jsonb_array_length(v_input)>25 THEN RAISE EXCEPTION 'Pilih 1 sampai 25 PIC.'; END IF;
  IF coalesce(p_project_id,'')<>'' THEN
    SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=p_project_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
    v_members:=public.projectflow_project_member_list(v_project."members")||ARRAY[lower(coalesce(v_project."manager",'')),lower(coalesce(v_project."supervisor",''))];
  ELSIF p_require_project_member THEN
    RAISE EXCEPTION 'Pilih proyek sebelum menetapkan PIC.';
  END IF;
  FOR v_raw IN SELECT value FROM jsonb_array_elements_text(v_input) LOOP
    v_name:=lower(trim(coalesce(v_raw,'')));
    IF v_name='' THEN RAISE EXCEPTION 'Setiap PIC harus dipilih dari daftar pengguna aktif.'; END IF;
    IF EXISTS(SELECT 1 FROM unnest(v_result) x(name) WHERE lower(x.name)=v_name) THEN RAISE EXCEPTION 'PIC yang sama tidak boleh dipilih lebih dari sekali.'; END IF;
    SELECT * INTO v_assignee FROM public.projectflow_app_users u WHERE lower(u.username)=v_name AND u.status='active';
    IF NOT FOUND THEN RAISE EXCEPTION 'PIC % tidak ditemukan atau akunnya tidak aktif.',v_raw; END IF;
    IF coalesce(cardinality(p_allowed_roles),0)>0 AND NOT (public.projectflow_role_list(v_assignee.role,v_assignee.additional_roles)&&p_allowed_roles) THEN
      RAISE EXCEPTION 'PIC % tidak memiliki role yang sesuai.',v_raw;
    END IF;
    IF p_require_project_member THEN
      IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND NOT (v_name=ANY(v_members)) THEN
        RAISE EXCEPTION 'Semua PIC harus menjadi anggota tim proyek.';
      END IF;
    END IF;
    v_result:=array_append(v_result,v_assignee.username); v_count:=v_count+1;
  END LOOP;
  RETURN v_result;
END;
$$;

-- RPC wrappers retain the existing permission and workflow checks while
-- storing the full PIC list alongside the legacy primary-PIC field.
CREATE OR REPLACE FUNCTION public.projectflow_create_task_v2(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_project_id text:=coalesce(p_data->>'projectId',''); v_names text[]; v_payload jsonb; v_result jsonb; v_id text;
BEGIN
  v_names:=public.projectflow_resolve_assignee_usernames(p_data->'assignedUsernames',p_data->>'assignedTo',v_project_id,NULL,true);
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_create_task(v_payload); v_id:=v_result->>'id';
  UPDATE projectflow_import."Tasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;
  IF v_result ? 'task' THEN v_result:=jsonb_set(v_result,'{task,assignedUsernames}',to_jsonb(v_names),true); END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_task_v2(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_task record; v_project_id text; v_names text[]; v_old_names text[]; v_requested jsonb; v_primary text; v_payload jsonb; v_result jsonb;
BEGIN
  SELECT * INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  v_old_names:=public.projectflow_assignee_usernames(v_task."assignedUsernames",v_task."assignedTo");
  v_project_id:=coalesce(p_data->>'projectId',v_task."projectId");
  IF p_data ? 'assignedUsernames' THEN v_requested:=p_data->'assignedUsernames'; v_primary:=coalesce(p_data->>'assignedTo',v_task."assignedTo");
  ELSIF p_data ? 'assignedTo' THEN v_requested:=to_jsonb(ARRAY[p_data->>'assignedTo']); v_primary:=p_data->>'assignedTo';
  ELSE v_requested:=to_jsonb(public.projectflow_assignee_usernames(v_task."assignedUsernames",v_task."assignedTo")); v_primary:=v_task."assignedTo"; END IF;
  v_names:=public.projectflow_resolve_assignee_usernames(v_requested,v_primary,v_project_id,NULL,true);
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_update_task(p_id,v_payload);
  UPDATE projectflow_import."Tasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=p_id;
  IF public.projectflow_assignee_usernames(to_jsonb(v_names)::text,v_names[1]) IS DISTINCT FROM v_old_names AND v_result->>'message'='Tidak ada perubahan pada Task.' THEN
    v_result:=jsonb_set(v_result,'{message}',to_jsonb('Daftar PIC Task berhasil diperbarui.'::text),true);
  END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_add_subtask_v2(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_task record; v_names text[]; v_result jsonb; v_id text; v_payload jsonb;
BEGIN
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=p_data->>'taskId';
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  v_names:=public.projectflow_resolve_assignee_usernames(p_data->'assignedUsernames',p_data->>'assignedTo',v_task."projectId",ARRAY['technician','rnd','coordinator','project_manager','supervisor'],true);
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_add_subtask(v_payload); v_id:=v_result->>'id';
  UPDATE projectflow_import."Subtasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;
  RETURN jsonb_set(v_result,'{assignedUsernames}',to_jsonb(v_names),true);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_subtask_v2(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_subtask record; v_task record; v_names text[]; v_requested jsonb; v_primary text; v_payload jsonb; v_result jsonb;
BEGIN
  SELECT * INTO v_subtask FROM projectflow_import."Subtasks" s WHERE s."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
  SELECT * INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_subtask."taskId";
  IF p_data ? 'assignedUsernames' THEN v_requested:=p_data->'assignedUsernames'; v_primary:=coalesce(p_data->>'assignedTo',v_subtask."assignedTo");
  ELSIF p_data ? 'assignedTo' THEN v_requested:=to_jsonb(ARRAY[p_data->>'assignedTo']); v_primary:=p_data->>'assignedTo';
  ELSE v_requested:=to_jsonb(public.projectflow_assignee_usernames(v_subtask."assignedUsernames",v_subtask."assignedTo")); v_primary:=v_subtask."assignedTo"; END IF;
  v_names:=public.projectflow_resolve_assignee_usernames(v_requested,v_primary,v_task."projectId",ARRAY['technician','rnd','coordinator','project_manager','supervisor'],true);
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_update_subtask(p_id,v_payload);
  UPDATE projectflow_import."Subtasks" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=p_id;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_job_order_v2(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_names text[]; v_payload jsonb; v_result jsonb; v_id text; v_approver text;
BEGIN
  v_names:=public.projectflow_resolve_assignee_usernames(p_data->'assignedUsernames',p_data->>'assignedTo','',ARRAY['project_manager','supervisor','coordinator','technician','rnd'],false);
  v_approver:=lower(trim(coalesce(p_data->>'approverUsername','')));
  IF public.projectflow_user_is_assignee(v_approver,to_jsonb(v_names)::text,v_names[1]) THEN RAISE EXCEPTION 'PIC penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_create_job_order(v_payload); v_id:=v_result->'jobOrder'->>'id';
  UPDATE projectflow_import."JobOrders" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=v_id;
  IF v_result ? 'jobOrder' THEN v_result:=jsonb_set(v_result,'{jobOrder,assignedUsernames}',to_jsonb(v_names),true); END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order_v2(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_job record; v_names text[]; v_old_names text[]; v_requested jsonb; v_primary text; v_payload jsonb; v_result jsonb; v_list_changed boolean;
BEGIN
  SELECT * INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job Order tidak ditemukan.'; END IF;
  v_old_names:=public.projectflow_assignee_usernames(v_job."assignedUsernames",v_job."assignedTo");
  IF p_data ? 'assignedUsernames' THEN v_requested:=p_data->'assignedUsernames'; v_primary:=coalesce(p_data->>'assignedTo',v_job."assignedTo");
  ELSIF p_data ? 'assignedTo' THEN v_requested:=to_jsonb(ARRAY[p_data->>'assignedTo']); v_primary:=p_data->>'assignedTo';
  ELSE v_requested:=to_jsonb(v_old_names); v_primary:=v_job."assignedTo"; END IF;
  v_names:=public.projectflow_resolve_assignee_usernames(v_requested,v_primary,'',ARRAY['project_manager','supervisor','coordinator','technician','rnd'],false);
  v_list_changed:=public.projectflow_assignee_usernames(to_jsonb(v_names)::text,v_names[1]) IS DISTINCT FROM v_old_names;
  IF coalesce(nullif(v_job."progress",'')::numeric,0)>0 AND v_list_changed THEN RAISE EXCEPTION 'PIC penerima tidak dapat diganti setelah progres dimulai.'; END IF;
  IF public.projectflow_user_is_assignee(lower(trim(coalesce(p_data->>'approverUsername',v_job."approverUsername",''))),to_jsonb(v_names)::text,v_names[1]) THEN RAISE EXCEPTION 'PIC penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  v_payload:=p_data||jsonb_build_object('assignedTo',v_names[1]);
  v_result:=public.projectflow_update_job_order(p_id,v_payload);
  UPDATE projectflow_import."JobOrders" SET "assignedTo"=v_names[1],"assignedUsernames"=to_jsonb(v_names)::text WHERE "id"=p_id;
  IF v_list_changed THEN
    INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
    SELECT gen_random_uuid()::text,p_id,'edited',coalesce(v_job."progress",'0'),'Daftar PIC penerima diperbarui.',u.username,u.full_name,now()::text
    FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status='active';
    IF v_result->>'message'='Tidak ada perubahan pada Job Order.' THEN
      v_result:=jsonb_set(v_result,'{message}',to_jsonb('Daftar PIC penerima diperbarui.'::text),true);
    END IF;
  END IF;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_task_visible_to_user(p_user public.projectflow_app_users,p_task_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Tasks" t
    JOIN projectflow_import."Projects" p ON p."id"=t."projectId"
    WHERE t."id"=p_task_id
      AND (public.projectflow_user_menu_enabled(p_user.role,p_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(p_user.role,p_user.additional_roles,'projects'))
      AND (
        public.projectflow_role_list(p_user.role,p_user.additional_roles)&&ARRAY['admin','project_manager','director']
        OR (
          NOT EXISTS (
            SELECT 1 FROM public.projectflow_app_users assigned_user
            WHERE lower(assigned_user.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))
              AND 'project_manager'=ANY(public.projectflow_role_list(assigned_user.role,assigned_user.additional_roles))
          )
          AND public.projectflow_role_list(p_user.role,p_user.additional_roles)&&ARRAY['supervisor','coordinator','technician','rnd']
        )
      )
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_subtask_visible_to_user(p_user public.projectflow_app_users,p_subtask_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE s."id"=p_subtask_id AND public.projectflow_task_visible_to_user(p_user,t."id")
      AND (public.projectflow_role_list(p_user.role,p_user.additional_roles)&&ARRAY['admin','project_manager','director'] OR (
        NOT EXISTS (SELECT 1 FROM public.projectflow_app_users a WHERE lower(a.username)=ANY(public.projectflow_assignee_usernames(s."assignedUsernames",s."assignedTo")) AND 'project_manager'=ANY(public.projectflow_role_list(a.role,a.additional_roles)))
        AND NOT EXISTS (SELECT 1 FROM public.projectflow_app_users a WHERE lower(a.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo")) AND 'project_manager'=ANY(public.projectflow_role_list(a.role,a.additional_roles)))
      ))
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_view_job_order(
  p_username text,p_user_id text,p_email text,p_full_name text,p_roles text[],p_issued_by text,p_assigned_to text,p_approver text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(p_roles&&ARRAY['admin','director','project_manager','supervisor','coordinator'],false)
    OR lower(trim(coalesce(p_issued_by,'')))=lower(trim(coalesce(p_username,'')))
    OR public.projectflow_user_is_assignee(p_username,p_assigned_to,p_assigned_to)
    OR lower(trim(coalesce(p_approver,''))) IN (lower(trim(coalesce(p_username,''))),lower(trim(coalesce(p_user_id,''))),lower(trim(coalesce(p_email,''))))
    OR (lower(trim(coalesce(p_full_name,'')))=lower(trim(coalesce(p_approver,''))) AND (
      SELECT count(*)=1 FROM public.projectflow_app_users u WHERE lower(trim(u.full_name))=lower(trim(coalesce(p_approver,''))) AND u.status='active'
    ))
$$;

-- Refresh payload fields and personal task lists so every shared PIC sees one
-- shared work item and the management-only visibility rule still applies.
DO $$
DECLARE v_def text; v_old text; v_new text;
BEGIN
  v_def:=pg_get_functiondef('public.projectflow_get_workflow_data(jsonb)'::regprocedure);
  v_def:=replace(v_def,'''assignedTo'', t."assignedTo", ''status''','''assignedTo'', t."assignedTo", ''assignedUsernames'', t."assignedUsernames", ''status''');
  v_def:=replace(v_def,'''text'', s."text", ''assignedTo'', s."assignedTo", ''isCompleted''','''text'', s."text", ''assignedTo'', s."assignedTo", ''assignedUsernames'', s."assignedUsernames", ''isCompleted''');
  v_def:=replace(v_def,'t."assignedTo" = v_account.username','public.projectflow_user_is_assignee(v_account.username,t."assignedUsernames",t."assignedTo")');
  v_def:=replace(v_def,'delegated."assignedTo" = v_account.username','public.projectflow_user_is_assignee(v_account.username,delegated."assignedUsernames",delegated."assignedTo")');
  v_def:=replace(v_def,'s."assignedTo" = v_account.username','public.projectflow_user_is_assignee(v_account.username,s."assignedUsernames",s."assignedTo")');
  v_def:=replace(v_def,'lower(manager_user.username) = lower(trim(t."assignedTo"))','lower(manager_user.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))');
  v_def:=replace(v_def,'lower(m.username) = lower(trim(t."assignedTo"))','lower(m.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))');
  v_def:=replace(v_def,'lower(m.username) = lower(trim(s."assignedTo"))','lower(m.username)=ANY(public.projectflow_assignee_usernames(s."assignedUsernames",s."assignedTo"))');
  EXECUTE v_def;

  FOREACH v_old IN ARRAY ARRAY['projectflow_get_subtasks(text)','projectflow_get_subtasks_batch(text[])'] LOOP
    v_def:=pg_get_functiondef(('public.'||v_old)::regprocedure);
    v_def:=replace(v_def,'''assignedTo'', s."assignedTo", ''isCompleted''','''assignedTo'', s."assignedTo", ''assignedUsernames'', s."assignedUsernames", ''isCompleted''');
    v_def:=replace(v_def,'lower(manager_user.username) = lower(trim(t."assignedTo"))','lower(manager_user.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))');
    IF v_old='projectflow_get_subtasks(text)' THEN
      v_def:=replace(v_def,'WHERE s."taskId" = p_task_id','WHERE s."taskId" = p_task_id AND (v_portfolio OR NOT EXISTS (SELECT 1 FROM public.projectflow_app_users child_manager WHERE lower(child_manager.username)=ANY(public.projectflow_assignee_usernames(s."assignedUsernames",s."assignedTo")) AND ''project_manager''=ANY(public.projectflow_role_list(child_manager.role,child_manager.additional_roles))))');
    ELSE
      v_def:=replace(v_def,'WHERE s."taskId" = ANY(coalesce(p_task_ids, ARRAY[]::text[]))','WHERE s."taskId" = ANY(coalesce(p_task_ids, ARRAY[]::text[])) AND (v_portfolio OR NOT EXISTS (SELECT 1 FROM public.projectflow_app_users child_manager WHERE lower(child_manager.username)=ANY(public.projectflow_assignee_usernames(s."assignedUsernames",s."assignedTo")) AND ''project_manager''=ANY(public.projectflow_role_list(child_manager.role,child_manager.additional_roles))))');
    END IF;
    EXECUTE v_def;
  END LOOP;

  -- Membership checks on write/upload paths and task progress are shared by all PICs.
  v_def:=pg_get_functiondef('public.projectflow_submit_task_progress(jsonb)'::regprocedure);
  v_old:='lower(trim(v_task."assignedTo"))<>lower(v_user.username)';
  v_new:='NOT public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")';
  IF position(v_old in v_def)=0 THEN RAISE EXCEPTION 'Guard PIC task pada submit progres tidak ditemukan.'; END IF;
  v_def:=replace(v_def,v_old,v_new);
  v_old:='lower(trim(v_subtask."assignedTo"))<>lower(v_user.username)';
  v_new:='NOT public.projectflow_user_is_assignee(v_user.username,v_subtask."assignedUsernames",v_subtask."assignedTo")';
  IF position(v_old in v_def)=0 THEN RAISE EXCEPTION 'Guard PIC subtask pada submit progres tidak ditemukan.'; END IF;
  v_def:=replace(v_def,v_old,v_new); EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_get_task_progress_workflow(text)'::regprocedure);
  v_old:='lower(v_task."assignedTo")=lower(v_user.username)';
  v_new:='public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")';
  IF position(v_old in v_def)=0 THEN RAISE EXCEPTION 'Guard pembacaan progres task tidak ditemukan.'; END IF;
  v_def:=replace(v_def,v_old,v_new); EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_can_upload_task_progress_evidence(text,text)'::regprocedure);
  v_def:=replace(v_def,'lower(t."assignedTo")=lower(u.username)','public.projectflow_user_is_assignee(u.username,t."assignedUsernames",t."assignedTo")');
  v_def:=replace(v_def,'lower(s."assignedTo")=lower(u.username)','public.projectflow_user_is_assignee(u.username,s."assignedUsernames",s."assignedTo")');
  EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_get_job_orders(jsonb)'::regprocedure);
  v_def:=replace(v_def,'j."issuedBy",j."assignedTo",j."approverUsername"','j."issuedBy",coalesce(j."assignedUsernames",j."assignedTo"),j."approverUsername"');
  v_def:=replace(v_def,$old$j."issuedBy",j."assignedTo",issuer.full_name,pic.full_name$old$,$new$j."issuedBy",j."assignedTo",coalesce(j."assignedUsernames",''),issuer.full_name,pic.full_name$new$);
  EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_get_job_order_evidence(text,text)'::regprocedure);
  v_def:=replace(v_def,'v_job."issuedBy",v_job."assignedTo",v_job."approverUsername"','v_job."issuedBy",coalesce(v_job."assignedUsernames",v_job."assignedTo"),v_job."approverUsername"');
  EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_can_read_job_order_evidence(text)'::regprocedure);
  v_def:=replace(v_def,'j."issuedBy",j."assignedTo",j."approverUsername"','j."issuedBy",coalesce(j."assignedUsernames",j."assignedTo"),j."approverUsername"');
  EXECUTE v_def;

  v_def:=pg_get_functiondef('public.projectflow_get_notifications(jsonb)'::regprocedure);
  v_def:=replace(v_def,'lower(t."assignedTo")=lower(v_user.username)','public.projectflow_user_is_assignee(v_user.username,t."assignedUsernames",t."assignedTo")');
  v_def:=replace(v_def,'lower(j."assignedTo")=lower(v_user.username)','public.projectflow_user_is_assignee(v_user.username,j."assignedUsernames",j."assignedTo")');
  EXECUTE v_def;
END;
$$;

-- Keep adjacent features aware of shared assignments: comments, material
-- requests, weekly/work reports, and project/supporting-module visibility.
DO $$
DECLARE v_sig text; v_def text;
BEGIN
  FOREACH v_sig IN ARRAY ARRAY[
    'projectflow_material_can_access_project(public.projectflow_app_users,text)',
    'projectflow_material_request_visible(public.projectflow_app_users,projectflow_import."Materials")',
    'projectflow_get_materials(jsonb)',
    'projectflow_create_material_request(jsonb)',
    'projectflow_update_material_request(text,jsonb)',
    'projectflow_get_comments(text)',
    'projectflow_create_comment(jsonb)',
    'projectflow_weekly_work_items(text,public.projectflow_app_users,boolean,boolean)',
    'projectflow_get_weekly_report_data(jsonb)',
    'projectflow_save_weekly_report(jsonb)',
    'projectflow_get_task_work_report_snapshot(text)',
    'projectflow_get_task_work_report_data(jsonb)',
    'projectflow_save_task_work_report(jsonb)',
    'projectflow_transition_project_workflow(text,text,text)',
    'projectflow_get_supporting_module_data(jsonb)'
  ] LOOP
    v_def:=pg_get_functiondef(('public.'||v_sig)::regprocedure);
    v_def:=replace(v_def,$old$lower(t."assignedTo")=lower(p_user.username)$old$,$new$public.projectflow_user_is_assignee(p_user.username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(s."assignedTo")=lower(p_user.username)$old$,$new$public.projectflow_user_is_assignee(p_user.username,s."assignedUsernames",s."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(j."assignedTo")=lower(p_user.username)$old$,$new$public.projectflow_user_is_assignee(p_user.username,j."assignedUsernames",j."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(t."assignedTo")=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(s."assignedTo")=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,s."assignedUsernames",s."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(j."assignedTo")=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,j."assignedUsernames",j."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(t."assignedTo")=lower((p_user).username)$old$,$new$public.projectflow_user_is_assignee((p_user).username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(s."assignedTo")=lower((p_user).username)$old$,$new$public.projectflow_user_is_assignee((p_user).username,s."assignedUsernames",s."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(manager_user.username)=lower(t."assignedTo")$old$,$new$lower(manager_user.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))$new$);
    v_def:=replace(v_def,$old$lower(manager_user.username)=lower(s."assignedTo")$old$,$new$lower(manager_user.username)=ANY(public.projectflow_assignee_usernames(s."assignedUsernames",s."assignedTo"))$new$);
    v_def:=replace(v_def,$old$lower(u.username)=lower(trim(t."assignedTo"))$old$,$new$lower(u.username)=ANY(public.projectflow_assignee_usernames(t."assignedUsernames",t."assignedTo"))$new$);
    v_def:=replace(v_def,$old$lower(v_task."assignedTo")=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(v_task."assignedTo")<>lower(v_user.username)$old$,$new$NOT public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(v_subtask."assignedTo")=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,v_subtask."assignedUsernames",v_subtask."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(v_subtask."assignedTo")<>lower(v_user.username)$old$,$new$NOT public.projectflow_user_is_assignee(v_user.username,v_subtask."assignedUsernames",v_subtask."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(trim(v_task."assignedTo"))=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(trim(v_task."assignedTo"))<>lower(v_user.username)$old$,$new$NOT public.projectflow_user_is_assignee(v_user.username,v_task."assignedUsernames",v_task."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(trim(t."assignedTo"))=lower(v_user.username)$old$,$new$public.projectflow_user_is_assignee(v_user.username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(trim(t."assignedTo"))<>lower(v_user.username)$old$,$new$NOT public.projectflow_user_is_assignee(v_user.username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(trim(t."assignedTo"))=lower((p_user).username)$old$,$new$public.projectflow_user_is_assignee((p_user).username,t."assignedUsernames",t."assignedTo")$new$);
    v_def:=replace(v_def,$old$lower(p_user.username) IN (lower(coalesce(j."assignedTo",'')),lower(coalesce(j."issuedBy",'')),lower(coalesce(j."approverUsername",'')))$old$,
      $new$public.projectflow_user_is_assignee(p_user.username,j."assignedUsernames",j."assignedTo") OR lower(p_user.username)=lower(coalesce(j."issuedBy",'')) OR lower(p_user.username)=lower(coalesce(j."approverUsername",''))$new$);
    v_def:=replace(v_def,$old$'assignedTo',t."assignedTo"$old$,$new$'assignedTo',t."assignedTo",'assignedUsernames',t."assignedUsernames"$new$);
    v_def:=replace(v_def,$old$'assignedTo',s."assignedTo"$old$,$new$'assignedTo',s."assignedTo",'assignedUsernames',s."assignedUsernames"$new$);
    v_def:=replace(v_def,$old$'assignedTo',j."assignedTo"$old$,$new$'assignedTo',j."assignedTo",'assignedUsernames',j."assignedUsernames"$new$);
    EXECUTE v_def;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_upload_job_order_evidence(p_job_order_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u JOIN projectflow_import."JobOrders" j ON j."id"=p_job_order_id
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_is_assignee(u.username,j."assignedUsernames",j."assignedTo")
      AND lower(j."status") NOT IN ('done','awaiting-job-approval')
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'job-orders')
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order_progress_v2(
  p_id text,p_progress integer,p_note text,p_evidence jsonb,p_evidence_edits jsonb DEFAULT '[]'::jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_job record; v_status text; v_now text; v_file jsonb; v_file_id text; v_stage_size bigint;
  v_edit jsonb; v_edit_id text; v_caption text; v_new_count integer:=0; v_edit_count integer:=0; v_was_awaiting boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=p_id FOR UPDATE;
  IF NOT FOUND OR NOT public.projectflow_user_is_assignee(v_user.username,v_job."assignedUsernames",v_job."assignedTo") THEN RAISE EXCEPTION 'Hanya PIC penerima Job Order yang dapat memperbarui progres.' USING ERRCODE='42501'; END IF;
  IF lower(v_job."status")='done' OR coalesce(v_job."approvedBy",'')<>'' OR coalesce(v_job."approvedAt",'')<>'' THEN RAISE EXCEPTION 'Job Order yang sudah disetujui tidak dapat diedit.'; END IF;
  v_was_awaiting:=lower(v_job."status")='awaiting-job-approval';
  IF p_progress IS NULL OR p_progress NOT BETWEEN 0 AND 100 THEN RAISE EXCEPTION 'Progres harus berupa angka 0 sampai 100.'; END IF;
  IF length(coalesce(p_note,''))>2000 THEN RAISE EXCEPTION 'Catatan progres maksimal 2.000 karakter.'; END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar bukti pekerjaan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Maksimal 10 bukti baru per update.'; END IF;
  IF p_evidence_edits IS NULL OR jsonb_typeof(p_evidence_edits) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar keterangan bukti tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence_edits)>30 THEN RAISE EXCEPTION 'Maksimal 30 keterangan bukti per update.'; END IF;
  IF jsonb_array_length(p_evidence)=0 AND NOT EXISTS(SELECT 1 FROM projectflow_import."JobOrderEvidence" e WHERE e."jobOrderId"=p_id) THEN RAISE EXCEPTION 'Lampirkan minimal satu foto atau berkas bukti untuk mengirim progres.'; END IF;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId','');
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'job-order',p_id,left(v_file->>'fileName',255),lower(coalesce(v_file->>'mimeType','')));
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Bukti Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    ELSIF v_file_id NOT LIKE 'storage:'||p_id||'/%' OR v_file_id LIKE '%..%' THEN RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.'; END IF;
    IF coalesce(v_file->>'fileName','')='' OR length(v_file->>'fileName')>255 OR length(coalesce(v_file->>'caption',''))>300 THEN RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.'; END IF;
    INSERT INTO projectflow_import."JobOrderEvidence" ("id","jobOrderId","fileId","fileName","mimeType","fileUrl","previewUrl","uploadedBy","createdAt","caption")
    VALUES(gen_random_uuid()::text,p_id,v_file_id,v_file->>'fileName',coalesce(v_file->>'mimeType','application/octet-stream'),coalesce(v_file->>'fileUrl',''),coalesce(v_file->>'previewUrl',''),v_user.legacy_user_id,now()::text,coalesce(v_file->>'caption',''));
    v_new_count:=v_new_count+1;
  END LOOP;
  FOR v_edit IN SELECT value FROM jsonb_array_elements(p_evidence_edits) LOOP
    v_edit_id:=trim(coalesce(v_edit->>'id','')); v_caption:=trim(coalesce(v_edit->>'caption',''));
    IF v_edit_id='' OR length(v_caption)>300 OR NOT EXISTS(SELECT 1 FROM projectflow_import."JobOrderEvidence" e WHERE e."id"=v_edit_id AND e."jobOrderId"=p_id) THEN RAISE EXCEPTION 'Daftar bukti yang akan diperbarui tidak valid.'; END IF;
    IF (SELECT count(*) FROM jsonb_array_elements(p_evidence_edits) x WHERE x.value->>'id'=v_edit_id)>1 THEN RAISE EXCEPTION 'Bukti yang sama dipilih lebih dari sekali.'; END IF;
    UPDATE projectflow_import."JobOrderEvidence" SET "caption"=v_caption WHERE "id"=v_edit_id AND "jobOrderId"=p_id;
    v_edit_count:=v_edit_count+1;
  END LOOP;
  v_status:=CASE WHEN p_progress=100 THEN 'awaiting-job-approval' ELSE 'in-progress' END; v_now:=now()::text;
  UPDATE projectflow_import."JobOrders" SET "progress"=p_progress::text,"progressNote"=coalesce(p_note,''),"status"=v_status,"approvalNote"='',"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES(gen_random_uuid()::text,p_id,CASE WHEN p_progress=100 THEN CASE WHEN v_was_awaiting THEN 'approval-update-edited' ELSE 'submitted-for-approval' END ELSE 'progress-updated' END,
    p_progress::text,coalesce(p_note,'')||' · '||v_new_count||' bukti baru; '||v_edit_count||' keterangan bukti diperbarui.',v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'status',v_status,'message',CASE WHEN p_progress=100 THEN 'Hasil pekerjaan dikirim untuk persetujuan.' ELSE 'Progres Job Order berhasil diperbarui.' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_delivery_note_form(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_id text:=gen_random_uuid()::text; v_now text:=now()::text; v_date date;
  v_prefix text; v_form_no text; v_project_id text; v_project_name text:=''; v_site text; v_unit text; v_title text;
  v_sender text; v_recipient text; v_destination text; v_vehicle text; v_driver text; v_notes text; v_items jsonb; v_item jsonb; v_quantity numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN
    RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN RAISE EXCEPTION 'Data Surat Jalan tidak valid.'; END IF;
  IF coalesce(p_data->>'issueDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END IF;
  BEGIN v_date:=(p_data->>'issueDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END;
  v_form_no:=trim(coalesce(p_data->>'formNo','')); v_sender:=trim(coalesce(p_data->>'senderName','')); v_recipient:=trim(coalesce(p_data->>'recipientName',''));
  v_destination:=trim(coalesce(p_data->>'destination','')); v_vehicle:=trim(coalesce(p_data->>'vehicle','')); v_driver:=trim(coalesce(p_data->>'driverName','')); v_notes:=trim(coalesce(p_data->>'notes',''));
  IF length(v_form_no)>100 THEN RAISE EXCEPTION 'Nomor Surat Jalan maksimal 100 karakter.'; END IF;
  IF v_sender='' OR length(v_sender)>200 OR v_recipient='' OR length(v_recipient)>200 OR v_destination='' OR length(v_destination)>1000 OR length(v_vehicle)>160 OR length(v_driver)>160 OR length(v_notes)>2000 THEN
    RAISE EXCEPTION 'Lengkapi pengirim, penerima, tujuan, serta periksa panjang isian.';
  END IF;
  v_items:=coalesce(p_data->'items','[]'::jsonb);
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Tambahkan rincian barang yang valid.'; END IF;
  IF jsonb_array_length(v_items)<1 OR jsonb_array_length(v_items)>40 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 40 rincian barang.'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) LOOP
    BEGIN v_quantity:=(v_item->>'quantity')::numeric; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Jumlah barang harus angka lebih dari nol.'; END;
    IF trim(coalesce(v_item->>'description',''))='' OR length(v_item->>'description')>300 OR v_quantity<=0 OR trim(coalesce(v_item->>'unit',''))='' OR length(v_item->>'unit')>40 OR length(coalesce(v_item->>'condition',''))>160 THEN RAISE EXCEPTION 'Periksa nama, jumlah, satuan, dan kondisi barang.'; END IF;
  END LOOP;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id; IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF; END IF;
  v_prefix:='SJ-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  IF v_form_no='' THEN SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor Surat Jalan sudah digunakan. Kosongkan nomor agar dibuat otomatis.'; END IF;
  v_title:='Surat Jalan · '||v_recipient; v_site:=left(v_destination,200); v_unit:=v_vehicle;
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'delivery-note',v_title,v_project_id,v_project_name,v_site,v_unit,'',v_date::text,'[]','','[]','[]','[]',v_notes,'issued','',v_user.legacy_user_id,v_user.username,v_user.full_name,v_recipient,v_now,v_now,
    jsonb_build_object('senderName',v_sender,'recipientName',v_recipient,'destination',v_destination,'vehicle',v_vehicle,'driverName',v_driver,'notes',v_notes,'items',v_items)::text);
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Jalan '||v_form_no||' untuk '||v_recipient,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Jalan berhasil disimpan.');
END;
$$;

-- The latest Drive-backed Job Order progress function remains in use for old
-- clients; relax only its scalar-PIC check to the shared PIC helper.
DO $$
DECLARE v_def text; v_old text:='lower(trim(v_item."assignedTo"))<>lower(v_user.username)';
BEGIN
  v_def:=pg_get_functiondef('public.projectflow_update_job_order_progress(text,integer,text,jsonb)'::regprocedure);
  IF position(v_old in v_def)=0 THEN RAISE EXCEPTION 'Guard PIC Job Order tidak ditemukan.'; END IF;
  v_def:=replace(v_def,v_old,'NOT public.projectflow_user_is_assignee(v_user.username,v_item."assignedUsernames",v_item."assignedTo")');
  EXECUTE v_def;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_assignee_usernames(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_user_is_assignee(text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_resolve_assignee_usernames(jsonb,text,text,text[],boolean) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_create_task_v2(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_task_v2(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_add_subtask_v2(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_subtask_v2(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_job_order_v2(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order_v2(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order_progress_v2(text,integer,text,jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_delivery_note_form(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_create_task_v2(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_task_v2(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_add_subtask_v2(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_subtask_v2(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_job_order_v2(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order_v2(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order_progress_v2(text,integer,text,jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_delivery_note_form(jsonb) TO authenticated;

NOTIFY pgrst,'reload schema';
COMMIT;
