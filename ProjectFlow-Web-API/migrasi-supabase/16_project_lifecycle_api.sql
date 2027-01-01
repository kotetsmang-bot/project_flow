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
