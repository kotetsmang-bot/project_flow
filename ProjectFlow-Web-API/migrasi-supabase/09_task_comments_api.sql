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
