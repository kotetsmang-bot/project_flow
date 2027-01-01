-- Private chat per Job Order. Reads and writes use RPCs that apply the same
-- Job Order visibility policy as the Job Order module.
CREATE TABLE IF NOT EXISTS projectflow_import."JobOrderMessages" (
  "id" text PRIMARY KEY,
  "jobOrderId" text NOT NULL,
  "userId" text NOT NULL DEFAULT '',
  "username" text NOT NULL DEFAULT '',
  "fullName" text NOT NULL DEFAULT '',
  "message" text NOT NULL,
  "createdAt" timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT projectflow_job_order_message_length CHECK (char_length("message") BETWEEN 1 AND 2000)
);

CREATE INDEX IF NOT EXISTS projectflow_job_order_messages_recent_idx
  ON projectflow_import."JobOrderMessages" ("jobOrderId", "createdAt" DESC, "id" DESC);

ALTER TABLE projectflow_import."JobOrderMessages" ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE projectflow_import."JobOrderMessages" FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.projectflow_get_job_order_messages(p_job_order_id text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_job record;
  v_messages jsonb;
BEGIN
  SELECT * INTO v_user
  FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
  END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders') THEN
    RAISE EXCEPTION 'Menu Job Order belum diaktifkan untuk role Anda.' USING ERRCODE = '42501';
  END IF;

  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  SELECT j.* INTO v_job
  FROM projectflow_import."JobOrders" j
  WHERE j."id" = p_job_order_id;
  IF NOT FOUND OR NOT public.projectflow_can_view_job_order(
    v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name, v_roles,
    v_job."issuedBy", coalesce(v_job."assignedUsernames", v_job."assignedTo"), v_job."approverUsername"
  ) THEN
    RAISE EXCEPTION 'Job Order tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE = '42501';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id', recent."id", 'jobOrderId', recent."jobOrderId", 'userId', recent."userId",
    'username', recent."username", 'fullName', recent."fullName", 'message', recent."message",
    'createdAt', recent."createdAt"
  ) ORDER BY recent."createdAt", recent."id"), '[]'::jsonb)
  INTO v_messages
  FROM (
    SELECT m."id", m."jobOrderId", m."userId", m."username", m."fullName", m."message", m."createdAt"
    FROM projectflow_import."JobOrderMessages" m
    WHERE m."jobOrderId" = p_job_order_id
    ORDER BY m."createdAt" DESC, m."id" DESC
    LIMIT 100
  ) recent;
  RETURN v_messages;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_job_order_message(p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_job record;
  v_job_order_id text;
  v_message text;
  v_id text;
  v_now timestamptz := now();
BEGIN
  SELECT * INTO v_user
  FROM public.projectflow_app_users
  WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
  END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders') THEN
    RAISE EXCEPTION 'Menu Job Order belum diaktifkan untuk role Anda.' USING ERRCODE = '42501';
  END IF;

  v_job_order_id := trim(coalesce(p_data->>'jobOrderId', ''));
  v_message := trim(coalesce(p_data->>'message', ''));
  IF v_job_order_id = '' THEN RAISE EXCEPTION 'Job Order wajib dipilih.'; END IF;
  IF v_message = '' THEN RAISE EXCEPTION 'Pesan tidak boleh kosong.'; END IF;
  IF char_length(v_message) > 2000 THEN RAISE EXCEPTION 'Pesan maksimal 2.000 karakter.'; END IF;

  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  SELECT j.* INTO v_job
  FROM projectflow_import."JobOrders" j
  WHERE j."id" = v_job_order_id;
  IF NOT FOUND OR NOT public.projectflow_can_view_job_order(
    v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name, v_roles,
    v_job."issuedBy", coalesce(v_job."assignedUsernames", v_job."assignedTo"), v_job."approverUsername"
  ) THEN
    RAISE EXCEPTION 'Job Order tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE = '42501';
  END IF;
  IF lower(coalesce(v_job."status", '')) = 'done' THEN
    RAISE EXCEPTION 'Diskusi Job Order yang sudah disetujui hanya dapat dibaca.';
  END IF;

  v_id := gen_random_uuid()::text;
  INSERT INTO projectflow_import."JobOrderMessages"
    ("id", "jobOrderId", "userId", "username", "fullName", "message", "createdAt")
  VALUES
    (v_id, v_job_order_id, coalesce(v_user.legacy_user_id, ''), coalesce(v_user.username, ''),
     coalesce(v_user.full_name, v_user.username, 'Pengguna'), v_message, v_now);

  RETURN jsonb_build_object(
    'success', true,
    'messageData', jsonb_build_object(
      'id', v_id, 'jobOrderId', v_job_order_id, 'userId', coalesce(v_user.legacy_user_id, ''),
      'username', coalesce(v_user.username, ''), 'fullName', coalesce(v_user.full_name, v_user.username, 'Pengguna'),
      'message', v_message, 'createdAt', v_now
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_job_order_messages(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_create_job_order_message(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_job_order_messages(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_job_order_message(jsonb) TO authenticated;
