-- Migration 34: 24/7 System Health Monitor, Anti-Suspend Keep-Alive & RLS Security Audit

CREATE TABLE IF NOT EXISTS public.projectflow_health_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  checked_at timestamptz NOT NULL DEFAULT now(),
  trigger_source text NOT NULL DEFAULT 'cron',
  status text NOT NULL DEFAULT 'healthy',
  db_bytes bigint NOT NULL DEFAULT 0,
  db_quota_bytes bigint NOT NULL DEFAULT 524288000,
  db_percent numeric(5,2) NOT NULL DEFAULT 0,
  storage_bytes bigint NOT NULL DEFAULT 0,
  active_users integer NOT NULL DEFAULT 0,
  rls_disabled_tables integer NOT NULL DEFAULT 0,
  cloudflare_ok boolean NOT NULL DEFAULT true,
  push_sent integer NOT NULL DEFAULT 0,
  email_sent boolean NOT NULL DEFAULT false,
  summary text NOT NULL DEFAULT '',
  details jsonb NOT NULL DEFAULT '{}'::jsonb
);

CREATE INDEX IF NOT EXISTS idx_pf_health_logs_checked_at
  ON public.projectflow_health_logs (checked_at DESC);

ALTER TABLE public.projectflow_health_logs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.projectflow_health_logs FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.projectflow_collect_system_health(
  p_trigger_source text DEFAULT 'manual'::text,
  p_cloudflare jsonb DEFAULT '{}'::jsonb
)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_is_service boolean := false;
  v_db_bytes bigint := 0;
  v_db_pretty text := '';
  v_quota_bytes bigint := 524288000; -- 500 MB Supabase Free Tier
  v_db_percent numeric(5,2) := 0;
  v_storage_bytes bigint := 0;
  v_storage_files bigint := 0;
  v_storage_pretty text := '0 bytes';
  v_active_users integer := 0;
  v_total_auth_users integer := 0;
  v_fcm_tokens integer := 0;
  v_webpush_tokens integer := 0;
  v_rls_disabled_count integer := 0;
  v_rls_disabled_list jsonb := '[]'::jsonb;
  v_top_tables jsonb := '[]'::jsonb;
  v_cleaned_staging integer := 0;
  v_cf jsonb := coalesce(p_cloudflare, '{}'::jsonb);
  v_cf_ok boolean := true;
  v_cf_headers_ok boolean := true;
  v_status text := 'healthy';
  v_summary text := '';
  v_log_id uuid;
  v_checked_at timestamptz;
  v_recent_logs jsonb := '[]'::jsonb;
  v_source text := left(coalesce(nullif(trim(p_trigger_source), ''), 'manual'), 32);
BEGIN
  IF coalesce(current_setting('request.jwt.claim.role', true), '') = 'service_role'
     OR current_user IN ('postgres', 'service_role') THEN
    v_is_service := true;
  ELSE
    SELECT * INTO v_user
      FROM public.projectflow_app_users
     WHERE auth_user_id = auth.uid() AND status = 'active';
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
    END IF;
    v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
    IF NOT (v_roles && ARRAY['admin', 'project_manager']) THEN
      RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat memeriksa kesehatan sistem.' USING ERRCODE = '42501';
    END IF;
  END IF;

  -- 1. Database & Storage capacity
  v_db_bytes := pg_database_size(current_database());
  v_db_pretty := pg_size_pretty(v_db_bytes);
  v_db_percent := round((v_db_bytes::numeric / v_quota_bytes::numeric) * 100.0, 2);

  BEGIN
    SELECT coalesce(sum(coalesce((metadata->>'size')::bigint, 0)), 0),
           count(*)
      INTO v_storage_bytes, v_storage_files
      FROM storage.objects;
  EXCEPTION WHEN others THEN
    v_storage_bytes := 0;
    v_storage_files := 0;
  END;
  v_storage_pretty := pg_size_pretty(v_storage_bytes);

  -- 2. Users & Device Tokens
  SELECT count(*)::integer INTO v_active_users FROM public.projectflow_app_users WHERE status = 'active';
  BEGIN
    SELECT count(*)::integer INTO v_total_auth_users FROM auth.users;
  EXCEPTION WHEN others THEN
    v_total_auth_users := v_active_users;
  END;
  SELECT count(*) FILTER (WHERE platform <> 'webpush' AND left(token, 1) <> '{')::integer,
         count(*) FILTER (WHERE platform = 'webpush' OR left(token, 1) = '{')::integer
    INTO v_fcm_tokens, v_webpush_tokens
    FROM public.projectflow_device_tokens;

  -- 3. Top 6 largest tables
  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'name', t.tbl,
           'size', pg_size_pretty(t.sz),
           'bytes', t.sz
         ) ORDER BY t.sz DESC), '[]'::jsonb)
    INTO v_top_tables
    FROM (
      SELECT n.nspname || '.' || c.relname AS tbl,
             pg_total_relation_size(c.oid) AS sz
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname IN ('public', 'projectflow_import')
         AND c.relkind = 'r'
       ORDER BY pg_total_relation_size(c.oid) DESC
       LIMIT 6
    ) t;

  -- 4. RLS security check
  SELECT count(*)::integer,
         coalesce(jsonb_agg(n.nspname || '.' || c.relname ORDER BY n.nspname, c.relname), '[]'::jsonb)
    INTO v_rls_disabled_count, v_rls_disabled_list
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname IN ('public', 'projectflow_import')
     AND c.relkind = 'r'
     AND NOT c.relrowsecurity;

  -- 5. Safe housekeeping cleanup (also acts as active DB write keep-alive!)
  DELETE FROM public.projectflow_drive_evidence_staging WHERE expires_at < now();
  GET DIAGNOSTICS v_cleaned_staging = ROW_COUNT;

  DELETE FROM public.projectflow_notification_reads WHERE read_at < now() - interval '90 days';
  DELETE FROM public.projectflow_health_logs WHERE checked_at < now() - interval '60 days';

  -- 6. Evaluate overall health status
  IF v_cf ? 'ok' THEN
    v_cf_ok := lower(coalesce(v_cf->>'ok', 'true')) <> 'false';
  END IF;
  IF v_cf ? 'securityHeadersOk' THEN
    v_cf_headers_ok := lower(coalesce(v_cf->>'securityHeadersOk', 'true')) <> 'false';
  END IF;

  IF v_db_percent >= 85 OR v_rls_disabled_count > 0 OR NOT v_cf_ok THEN
    v_status := 'critical';
  ELSIF v_db_percent >= 70 OR v_storage_bytes >= 838860800 OR NOT v_cf_headers_ok THEN
    v_status := 'warning';
  ELSE
    v_status := 'healthy';
  END IF;

  v_summary := CASE v_status
    WHEN 'critical' THEN 'Perlu tindakan segera: DB ' || v_db_pretty || ' (' || v_db_percent || '%), RLS terbuka: ' || v_rls_disabled_count || ', Cloudflare: ' || CASE WHEN v_cf_ok THEN 'OK' ELSE 'DOWN' END
    WHEN 'warning' THEN 'Peringatan dini: DB ' || v_db_pretty || ' (' || v_db_percent || '%), Header Keamanan CF: ' || CASE WHEN v_cf_headers_ok THEN 'OK' ELSE 'Kurang' END
    ELSE 'Semua sehat · DB ' || v_db_pretty || ' (' || v_db_percent || '%), RLS aman, Cloudflare aktif.'
  END;

  INSERT INTO public.projectflow_health_logs (
    trigger_source, status, db_bytes, db_quota_bytes, db_percent,
    storage_bytes, active_users, rls_disabled_tables, cloudflare_ok, summary, details
  ) VALUES (
    v_source, v_status, v_db_bytes, v_quota_bytes, v_db_percent,
    v_storage_bytes, v_active_users, v_rls_disabled_count, v_cf_ok, v_summary,
    jsonb_build_object(
      'dbPretty', v_db_pretty,
      'storagePretty', v_storage_pretty,
      'storageFiles', v_storage_files,
      'totalAuthUsers', v_total_auth_users,
      'fcmTokens', v_fcm_tokens,
      'webpushTokens', v_webpush_tokens,
      'rlsDisabledList', v_rls_disabled_list,
      'expiredStagingCleaned', v_cleaned_staging,
      'cloudflare', v_cf,
      'topTables', v_top_tables
    )
  )
  RETURNING id, checked_at INTO v_log_id, v_checked_at;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id,
           'checkedAt', l.checked_at,
           'triggerSource', l.trigger_source,
           'status', l.status,
           'dbBytes', l.db_bytes,
           'dbPretty', coalesce(l.details->>'dbPretty', pg_size_pretty(l.db_bytes)),
           'dbPercent', l.db_percent,
           'rlsDisabledTables', l.rls_disabled_tables,
           'cloudflareOk', l.cloudflare_ok,
           'pushSent', l.push_sent,
           'emailSent', l.email_sent,
           'summary', l.summary
         ) ORDER BY l.checked_at DESC), '[]'::jsonb)
    INTO v_recent_logs
    FROM (
      SELECT * FROM public.projectflow_health_logs ORDER BY checked_at DESC LIMIT 7
    ) l;

  RETURN jsonb_build_object(
    'logId', v_log_id,
    'checkedAt', v_checked_at,
    'triggerSource', v_source,
    'status', v_status,
    'dbBytes', v_db_bytes,
    'dbPretty', v_db_pretty,
    'dbQuotaBytes', v_quota_bytes,
    'dbPercent', v_db_percent,
    'storageBytes', v_storage_bytes,
    'storagePretty', v_storage_pretty,
    'storageFiles', v_storage_files,
    'activeUsers', v_active_users,
    'totalAuthUsers', v_total_auth_users,
    'fcmTokens', v_fcm_tokens,
    'webpushTokens', v_webpush_tokens,
    'rlsDisabledTables', v_rls_disabled_count,
    'rlsDisabledList', v_rls_disabled_list,
    'expiredStagingCleaned', v_cleaned_staging,
    'cloudflare', v_cf,
    'topTables', v_top_tables,
    'summary', v_summary,
    'recentLogs', v_recent_logs
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_get_system_health()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_db_bytes bigint := 0;
  v_db_pretty text := '';
  v_quota_bytes bigint := 524288000;
  v_db_percent numeric(5,2) := 0;
  v_storage_bytes bigint := 0;
  v_storage_files bigint := 0;
  v_active_users integer := 0;
  v_total_auth_users integer := 0;
  v_fcm_tokens integer := 0;
  v_webpush_tokens integer := 0;
  v_rls_disabled_count integer := 0;
  v_rls_disabled_list jsonb := '[]'::jsonb;
  v_top_tables jsonb := '[]'::jsonb;
  v_latest jsonb := NULL;
  v_recent_logs jsonb := '[]'::jsonb;
  v_status text := 'healthy';
BEGIN
  SELECT * INTO v_user
    FROM public.projectflow_app_users
   WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501';
  END IF;
  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin', 'project_manager']) THEN
    RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat melihat status sistem.' USING ERRCODE = '42501';
  END IF;

  v_db_bytes := pg_database_size(current_database());
  v_db_pretty := pg_size_pretty(v_db_bytes);
  v_db_percent := round((v_db_bytes::numeric / v_quota_bytes::numeric) * 100.0, 2);

  BEGIN
    SELECT coalesce(sum(coalesce((metadata->>'size')::bigint, 0)), 0),
           count(*)
      INTO v_storage_bytes, v_storage_files
      FROM storage.objects;
  EXCEPTION WHEN others THEN
    v_storage_bytes := 0;
    v_storage_files := 0;
  END;

  SELECT count(*)::integer INTO v_active_users FROM public.projectflow_app_users WHERE status = 'active';
  BEGIN
    SELECT count(*)::integer INTO v_total_auth_users FROM auth.users;
  EXCEPTION WHEN others THEN
    v_total_auth_users := v_active_users;
  END;
  SELECT count(*) FILTER (WHERE platform <> 'webpush' AND left(token, 1) <> '{')::integer,
         count(*) FILTER (WHERE platform = 'webpush' OR left(token, 1) = '{')::integer
    INTO v_fcm_tokens, v_webpush_tokens
    FROM public.projectflow_device_tokens;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'name', t.tbl,
           'size', pg_size_pretty(t.sz),
           'bytes', t.sz
         ) ORDER BY t.sz DESC), '[]'::jsonb)
    INTO v_top_tables
    FROM (
      SELECT n.nspname || '.' || c.relname AS tbl,
             pg_total_relation_size(c.oid) AS sz
        FROM pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
       WHERE n.nspname IN ('public', 'projectflow_import')
         AND c.relkind = 'r'
       ORDER BY pg_total_relation_size(c.oid) DESC
       LIMIT 6
    ) t;

  SELECT count(*)::integer,
         coalesce(jsonb_agg(n.nspname || '.' || c.relname ORDER BY n.nspname, c.relname), '[]'::jsonb)
    INTO v_rls_disabled_count, v_rls_disabled_list
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
   WHERE n.nspname IN ('public', 'projectflow_import')
     AND c.relkind = 'r'
     AND NOT c.relrowsecurity;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'id', l.id,
           'checkedAt', l.checked_at,
           'triggerSource', l.trigger_source,
           'status', l.status,
           'dbBytes', l.db_bytes,
           'dbPretty', coalesce(l.details->>'dbPretty', pg_size_pretty(l.db_bytes)),
           'dbPercent', l.db_percent,
           'rlsDisabledTables', l.rls_disabled_tables,
           'cloudflareOk', l.cloudflare_ok,
           'pushSent', l.push_sent,
           'emailSent', l.email_sent,
           'summary', l.summary,
           'cloudflare', coalesce(l.details->'cloudflare', '{}'::jsonb)
         ) ORDER BY l.checked_at DESC), '[]'::jsonb)
    INTO v_recent_logs
    FROM (
      SELECT * FROM public.projectflow_health_logs ORDER BY checked_at DESC LIMIT 7
    ) l;

  IF jsonb_array_length(v_recent_logs) > 0 THEN
    v_latest := v_recent_logs->0;
  END IF;

  IF v_db_percent >= 85 OR v_rls_disabled_count > 0 OR coalesce((v_latest->>'cloudflareOk')::boolean, true) = false THEN
    v_status := 'critical';
  ELSIF v_db_percent >= 70 OR v_storage_bytes >= 838860800 THEN
    v_status := 'warning';
  ELSE
    v_status := 'healthy';
  END IF;

  RETURN jsonb_build_object(
    'status', v_status,
    'dbBytes', v_db_bytes,
    'dbPretty', v_db_pretty,
    'dbQuotaBytes', v_quota_bytes,
    'dbPercent', v_db_percent,
    'storageBytes', v_storage_bytes,
    'storagePretty', pg_size_pretty(v_storage_bytes),
    'storageFiles', v_storage_files,
    'activeUsers', v_active_users,
    'totalAuthUsers', v_total_auth_users,
    'fcmTokens', v_fcm_tokens,
    'webpushTokens', v_webpush_tokens,
    'rlsDisabledTables', v_rls_disabled_count,
    'rlsDisabledList', v_rls_disabled_list,
    'topTables', v_top_tables,
    'latestLog', v_latest,
    'recentLogs', v_recent_logs
  );
END;
$function$;

GRANT EXECUTE ON FUNCTION public.projectflow_collect_system_health(text, jsonb) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.projectflow_get_system_health() TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
