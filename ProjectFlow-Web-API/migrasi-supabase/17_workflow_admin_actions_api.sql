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
