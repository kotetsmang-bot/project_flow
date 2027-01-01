-- Profil autentikasi ProjectFlow.
-- Tabel ini menyimpan direktori akun hasil impor di sisi server saja.
-- Jalankan setelah impor projectflow_import selesai dan sebelum 02_monitor.sql.
BEGIN;

CREATE TABLE IF NOT EXISTS public.projectflow_app_users (
  legacy_user_id text PRIMARY KEY,
  username text NOT NULL,
  email text,
  full_name text NOT NULL DEFAULT '',
  department text NOT NULL DEFAULT '',
  position text NOT NULL DEFAULT '',
  phone text NOT NULL DEFAULT '',
  role text NOT NULL DEFAULT '',
  additional_roles text NOT NULL DEFAULT '[]',
  avatar text NOT NULL DEFAULT '',
  status text NOT NULL DEFAULT 'inactive',
  password_reset_required boolean NOT NULL DEFAULT true,
  auth_user_id uuid UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL,
  imported_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT projectflow_app_users_username_nonempty CHECK (length(trim(username)) > 0)
);

ALTER TABLE public.projectflow_app_users
  ADD COLUMN IF NOT EXISTS password_reset_required boolean NOT NULL DEFAULT true;
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS department text NOT NULL DEFAULT '';
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS position text NOT NULL DEFAULT '';
ALTER TABLE public.projectflow_app_users ADD COLUMN IF NOT EXISTS phone text NOT NULL DEFAULT '';

CREATE UNIQUE INDEX IF NOT EXISTS projectflow_app_users_username_ci
  ON public.projectflow_app_users (lower(username));

ALTER TABLE public.projectflow_app_users ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.projectflow_app_users FROM PUBLIC, anon, authenticated;
GRANT SELECT, UPDATE ON TABLE public.projectflow_app_users TO service_role;

INSERT INTO public.projectflow_app_users (
  legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status
)
SELECT
  trim(u."id"),
  lower(trim(u."username")),
  nullif(lower(trim(u."email")), ''),
  coalesce(u."fullName", ''),
  coalesce(u."department", ''),
  coalesce(u."position", ''),
  coalesce(u."phone", ''),
  lower(trim(coalesce(u."role", ''))),
  coalesce(nullif(trim(u."additionalRoles"), ''), '[]'),
  coalesce(u."avatar", ''),
  lower(trim(coalesce(u."status", 'inactive')))
FROM projectflow_import."Users" AS u
WHERE nullif(trim(u."id"), '') IS NOT NULL
  AND nullif(trim(u."username"), '') IS NOT NULL
ON CONFLICT (legacy_user_id) DO UPDATE SET
  username = EXCLUDED.username,
  email = EXCLUDED.email,
  full_name = EXCLUDED.full_name,
  department = EXCLUDED.department,
  position = EXCLUDED.position,
  phone = EXCLUDED.phone,
  role = EXCLUDED.role,
  additional_roles = EXCLUDED.additional_roles,
  avatar = EXCLUDED.avatar,
  status = EXCLUDED.status,
  imported_at = now();

-- Nonaktifkan profil lama yang sudah tidak ada lagi pada snapshot Users terbaru.
UPDATE public.projectflow_app_users AS profile
SET status = 'inactive', imported_at = now()
WHERE NOT EXISTS (
  SELECT 1 FROM projectflow_import."Users" AS source
  WHERE trim(source."id") = profile.legacy_user_id
);

NOTIFY pgrst, 'reload schema';
COMMIT;

-- Pemeriksaan aman: hanya jumlah akun dan jumlah akun aktif tanpa data identitas.
SELECT count(*) AS akun_terimpor,
       count(*) FILTER (WHERE status = 'active') AS akun_aktif,
       count(*) FILTER (WHERE email IS NULL) AS akun_tanpa_email,
       count(*) FILTER (WHERE password_reset_required) AS perlu_password_baru
FROM public.projectflow_app_users;
