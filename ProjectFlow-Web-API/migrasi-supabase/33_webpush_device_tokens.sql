-- Migration 33: Allow Web Push subscription JSON tokens in projectflow_device_tokens
-- so PWA (Android Chrome, iPhone Safari 16.4+, Desktop) can receive real-time push notifications
-- alongside existing Android APK FCM tokens.

CREATE OR REPLACE FUNCTION public.projectflow_register_device_token(
  p_token text,
  p_platform text DEFAULT 'android'::text,
  p_device_label text DEFAULT ''::text
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_token text := trim(coalesce(p_token, ''));
  v_platform text := lower(trim(coalesce(p_platform, 'android')));
  v_label text := left(trim(coalesce(p_device_label, '')), 120);
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501'; END IF;
  IF length(v_token) < 20 OR length(v_token) > 2048 THEN RAISE EXCEPTION 'Token perangkat tidak valid.'; END IF;
  IF v_platform NOT IN ('android', 'web', 'ios', 'webpush') THEN v_platform := 'android'; END IF;

  INSERT INTO public.projectflow_device_tokens (auth_user_id, legacy_user_id, username, token, platform, device_label, updated_at)
  VALUES (v_user.auth_user_id, coalesce(v_user.legacy_user_id, ''), coalesce(v_user.username, ''), v_token, v_platform, v_label, now())
  ON CONFLICT (token) DO UPDATE SET
    auth_user_id = EXCLUDED.auth_user_id,
    legacy_user_id = EXCLUDED.legacy_user_id,
    username = EXCLUDED.username,
    platform = EXCLUDED.platform,
    device_label = EXCLUDED.device_label,
    updated_at = now();

  RETURN jsonb_build_object('success', true);
END;
$function$;

NOTIFY pgrst, 'reload schema';
