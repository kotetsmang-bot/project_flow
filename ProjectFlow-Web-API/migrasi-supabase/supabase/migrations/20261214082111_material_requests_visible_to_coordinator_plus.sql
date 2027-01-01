-- Allow Coordinator and higher roles to monitor all material/tool requests,
-- including requests that are still waiting for Warehouse review.
-- This changes visibility only; approval and warehouse actions keep their
-- existing role, status, and workflow checks.
CREATE OR REPLACE FUNCTION public.projectflow_material_request_visible(
  p_user public.projectflow_app_users,
  p_material projectflow_import."Materials"
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group_id text;
  v_roles text[];
BEGIN
  IF p_user.auth_user_id IS NULL OR coalesce(p_material."id", '') = '' THEN
    RETURN false;
  END IF;

  v_roles := public.projectflow_role_list(p_user.role, p_user.additional_roles);
  IF v_roles && ARRAY['coordinator', 'supervisor', 'project_manager', 'director', 'admin'] THEN
    RETURN true;
  END IF;

  IF public.projectflow_material_request_line_visible(p_user, p_material) THEN
    RETURN true;
  END IF;

  v_group_id := coalesce(nullif(p_material."requestGroupId", ''), p_material."id");
  RETURN EXISTS (
    SELECT 1
    FROM projectflow_import."Materials" sibling
    WHERE coalesce(nullif(sibling."requestGroupId", ''), sibling."id") = v_group_id
      AND public.projectflow_material_request_line_visible(p_user, sibling)
  );
END;
$$;
