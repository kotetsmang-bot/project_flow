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
