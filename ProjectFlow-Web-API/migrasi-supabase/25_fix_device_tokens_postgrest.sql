BEGIN;
GRANT ALL ON TABLE public.projectflow_device_tokens TO service_role;

CREATE OR REPLACE FUNCTION public.projectflow_list_device_tokens_for_users(p_usernames text[])
RETURNS TABLE(username text, token text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT lower(t.username) AS username, t.token
  FROM public.projectflow_device_tokens t
  WHERE lower(t.username) = ANY(SELECT lower(u) FROM unnest(coalesce(p_usernames, ARRAY[]::text[])) u);
$$;

REVOKE ALL ON FUNCTION public.projectflow_list_device_tokens_for_users(text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_list_device_tokens_for_users(text[]) TO service_role;
NOTIFY pgrst, 'reload schema';
COMMIT;
