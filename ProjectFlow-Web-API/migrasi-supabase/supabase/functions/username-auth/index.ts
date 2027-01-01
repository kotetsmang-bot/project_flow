// Username-based sign-in bridge for ProjectFlow.
// The service-role key stays in Supabase Edge Function secrets; it is never sent to the browser.
import { createClient } from "npm:@supabase/supabase-js@2";

const allowedOrigins = new Set([
  "https://dkotets.kotetsmang.workers.dev",
  "https://dkotets.aptek.workers.dev",
  "https://projectflow.aptek.workers.dev",
  "capacitor://localhost",
  "http://localhost",
  "https://localhost",
  "http://localhost:4173",
  "http://localhost:5173",
]);

function corsHeaders(origin: string | null): Record<string, string> {
  const allowedOrigin = origin && allowedOrigins.has(origin) ? origin : "null";
  return {
    "Access-Control-Allow-Origin": allowedOrigin,
    "Access-Control-Allow-Headers": "authorization, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Vary": "Origin",
  };
}

function jsonResponse(body: unknown, status: number, cors: Record<string, string>): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...cors, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

function additionalRoles(value: unknown): string[] {
  if (Array.isArray(value)) return value.map((item) => String(item).trim()).filter(Boolean);
  const text = String(value ?? "").trim();
  if (!text) return [];
  try {
    const parsed = JSON.parse(text);
    if (Array.isArray(parsed)) return parsed.map((item) => String(item).trim()).filter(Boolean);
  } catch (_error) {
    // Legacy rows may store a comma-separated list rather than JSON.
  }
  return text.split(/[;,|]/).map((item) => item.trim()).filter(Boolean);
}

const validRoles = ["admin", "director", "project_manager", "supervisor", "coordinator", "technician", "rnd", "warehouse"];
const roleAliases: Record<string, string> = {
  administrator: "admin", direksi: "director", direktur: "director", manager: "project_manager", pm: "project_manager",
  supervisi: "supervisor", spv: "supervisor", koordinator: "coordinator", cordinator: "coordinator",
  gudang: "warehouse", logistik: "warehouse", "r&d": "rnd", engineering: "rnd", engineer: "rnd",
  engineering_staff: "rnd", technician: "technician", teknisi: "technician", user: "technician", staff: "technician",
};

function normalizeRole(value: unknown): string {
  const role = String(value ?? "").trim().toLowerCase().replace(/\s+/g, "_");
  return roleAliases[role] || role;
}

function normalizedAdditionalRoles(value: unknown, primaryRole: string): string[] {
  if (primaryRole === "admin" || primaryRole === "director") return [];
  const allowed = ["project_manager", "supervisor", "coordinator", "technician", "rnd", "warehouse"];
  return additionalRoles(value).map(normalizeRole).filter((role, index, values) =>
    allowed.includes(role) && role !== primaryRole && values.indexOf(role) === index
  );
}

function validEmail(value: string): boolean {
  return /^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(value);
}

function defaultSupabaseKey(variableName: string): string {
  try {
    const keys = JSON.parse(Deno.env.get(variableName) || "{}") as Record<string, unknown>;
    return String(keys.default || "");
  } catch (_error) {
    return "";
  }
}

async function authorizeUserAdmin(directory: ReturnType<typeof createClient>, authClient: ReturnType<typeof createClient>, supabaseUrl: string, anonKey: string, accessToken: string, operation: string) {
  const { data: authData, error: authError } = await authClient.auth.getUser(accessToken);
  if (authError || !authData.user) return { error: "Sesi sudah berakhir. Silakan masuk kembali." };
  const { data: actor, error: actorError } = await directory.from("projectflow_app_users")
    .select("legacy_user_id, username, email, full_name, role, additional_roles, status, auth_user_id")
    .eq("auth_user_id", authData.user.id).maybeSingle();
  if (actorError || !actor || actor.status !== "active") return { error: "Akun tidak aktif atau profil tidak ditemukan." };
  const roles = [normalizeRole(actor.role), ...normalizedAdditionalRoles(actor.additional_roles, normalizeRole(actor.role))];
  const permissionClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: `Bearer ${accessToken}` } },
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
  const { data: canManage, error: permissionError } = await permissionClient.rpc("projectflow_can_manage_user_accounts", {
    p_admin_only: operation === "delete",
  });
  if (permissionError || canManage !== true) {
    return { error: operation === "delete" ? "Hanya Administrator yang dapat menghapus pengguna." : "Anda tidak memiliki izin mengelola pengguna atau menu belum diaktifkan." };
  }
  return { actor, roles };
}

function publicProfile(account: Record<string, unknown>): Record<string, unknown> {
  return {
    id: account.legacy_user_id,
    username: account.username,
    fullName: account.full_name,
    department: account.department,
    position: account.position,
    phone: account.phone,
    email: account.email,
    role: account.role,
    additionalRoles: additionalRoles(account.additional_roles),
    avatar: account.avatar,
    status: account.status,
    passwordResetRequired: account.password_reset_required === true,
  };
}

Deno.serve(async (request: Request) => {
  const origin = request.headers.get("origin");
  const cors = corsHeaders(origin);
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: cors });
  if (request.method !== "POST") return jsonResponse({ error: "Metode tidak didukung." }, 405, cors);
  if (origin && !allowedOrigins.has(origin)) return jsonResponse({ error: "Origin tidak diizinkan." }, 403, cors);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY") || defaultSupabaseKey("SUPABASE_PUBLISHABLE_KEYS");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || defaultSupabaseKey("SUPABASE_SECRET_KEYS");
  if (!supabaseUrl || !anonKey || !serviceKey) {
    return jsonResponse({ error: "Konfigurasi autentikasi server belum lengkap." }, 500, cors);
  }

  const directory = createClient(supabaseUrl, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const authClient = createClient(supabaseUrl, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });

  try {
    const body = await request.json();
    const action = String(body?.action || "");

    if (action === "request-password-reset") {
      const identifier = String(body?.identifier || "").trim().toLowerCase();
      const genericResult = {
        success: true,
        message: "Jika akun terdaftar dan memiliki email, tautan untuk membuat password baru akan dikirim ke email tersebut.",
      };
      if (!identifier || identifier.length > 120) return jsonResponse(genericResult, 200, cors);

      let account: { email?: string | null; status?: string } | null = null;
      const { data: byUsername } = await directory.from("projectflow_app_users")
        .select("email, status").eq("username", identifier).maybeSingle();
      account = byUsername;
      if (!account && identifier.includes("@")) {
        const { data: byEmail } = await directory.from("projectflow_app_users")
          .select("email, status").eq("email", identifier).maybeSingle();
        account = byEmail;
      }
      if (account?.status === "active" && account.email) {
        await authClient.auth.resetPasswordForEmail(account.email, {
          redirectTo: "https://projectflow.aptek.workers.dev/",
        }).catch(() => undefined);
      }
      return jsonResponse(genericResult, 200, cors);
    }

    if (action === "login") {
      const username = String(body?.username || "").trim().toLowerCase();
      const password = String(body?.password || "");
      if (!username || !password || username.length > 120 || password.length > 1024) {
        return jsonResponse({ error: "Username atau password salah." }, 401, cors);
      }

      const { data: account, error: lookupError } = await directory
        .from("projectflow_app_users")
        .select("legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status, password_reset_required, auth_user_id")
        .eq("username", username)
        .maybeSingle();

      if (lookupError || !account || account.status !== "active" || !account.email) {
        return jsonResponse({ error: "Username atau password salah." }, 401, cors);
      }

      const { data: signedIn, error: signInError } = await authClient.auth.signInWithPassword({
        email: account.email,
        password,
      });
      if (signInError || !signedIn.session || !signedIn.user) {
        return jsonResponse({ error: "Username atau password salah." }, 401, cors);
      }

      if (account.auth_user_id && account.auth_user_id !== signedIn.user.id) {
        await authClient.auth.signOut();
        return jsonResponse({ error: "Akun autentikasi tidak cocok. Hubungi administrator." }, 403, cors);
      }

      if (!account.auth_user_id) {
        const { error: linkError } = await directory
          .from("projectflow_app_users")
          .update({ auth_user_id: signedIn.user.id })
          .eq("legacy_user_id", account.legacy_user_id)
          .is("auth_user_id", null);
        if (linkError) {
          await authClient.auth.signOut();
          return jsonResponse({ error: "Profil akun belum dapat ditautkan. Hubungi administrator." }, 500, cors);
        }
      }

      return jsonResponse({
        success: true,
        token: signedIn.session.access_token,
        refreshToken: signedIn.session.refresh_token,
        session: signedIn.session,
        user: publicProfile(account),
      }, 200, cors);
    }

    if (action === "change-password") {
      const accessToken = String(body?.accessToken || "");
      const refreshToken = String(body?.refreshToken || "");
      const newPassword = String(body?.newPassword || "");
      if (!accessToken || !refreshToken) return jsonResponse({ error: "Sesi tidak ditemukan." }, 401, cors);
      if (newPassword.length < 8 || newPassword.length > 1024) {
        return jsonResponse({ error: "Password baru minimal 8 karakter." }, 400, cors);
      }

      const { data: sessionData, error: sessionError } = await authClient.auth.setSession({
        access_token: accessToken,
        refresh_token: refreshToken,
      });
      if (sessionError || !sessionData.user) return jsonResponse({ error: "Sesi sudah berakhir." }, 401, cors);

      const { error: passwordError } = await authClient.auth.updateUser({ password: newPassword });
      if (passwordError) return jsonResponse({ error: "Password belum dapat diperbarui." }, 400, cors);

      const { error: profileError } = await directory
        .from("projectflow_app_users")
        .update({ password_reset_required: false })
        .eq("auth_user_id", sessionData.user.id);
      if (profileError) return jsonResponse({ error: "Password berubah, tetapi status profil belum tersimpan." }, 500, cors);

      return jsonResponse({ success: true, passwordResetRequired: false }, 200, cors);
    }

    if (action === "update-profile") {
      const accessToken = String(body?.accessToken || "");
      const profileId = String(body?.profileId || "");
      const changes = body?.profile && typeof body.profile === "object" ? body.profile : {};
      if (!accessToken || !profileId) return jsonResponse({ error: "Sesi tidak ditemukan." }, 401, cors);
      const { data: authData, error: authError } = await authClient.auth.getUser(accessToken);
      if (authError || !authData.user) return jsonResponse({ error: "Sesi sudah berakhir. Silakan masuk kembali." }, 401, cors);
      const { data: account, error: accountError } = await directory.from("projectflow_app_users")
        .select("legacy_user_id, auth_user_id, email, password_reset_required")
        .eq("auth_user_id", authData.user.id).maybeSingle();
      if (accountError || !account || account.legacy_user_id !== profileId) return jsonResponse({ error: "Profil akun tidak cocok dengan sesi aktif." }, 403, cors);

      const patch: Record<string, unknown> = {};
      for (const key of ["fullName", "email", "department", "position", "phone"]) {
        if (changes[key] === undefined) continue;
        const value = String(changes[key] ?? "").trim();
        const max = key === "fullName" ? 100 : key === "email" ? 120 : 100;
        if (value.length > max) return jsonResponse({ error: "Nilai " + key + " terlalu panjang." }, 400, cors);
        if (key === "email" && value && !/^[^\s@<>"']+@[^\s@<>"']+\.[^\s@<>"']+$/.test(value)) {
          return jsonResponse({ error: "Format email tidak valid." }, 400, cors);
        }
        if (key === "email" && !value) return jsonResponse({ error: "Email wajib diisi untuk login dengan username." }, 400, cors);
        patch[key === "fullName" ? "full_name" : key] = value;
      }
      const newPassword = String(changes.password || "");
      if (newPassword && (newPassword.length < 8 || newPassword.length > 100)) {
        return jsonResponse({ error: "Password baru harus 8–100 karakter." }, 400, cors);
      }
      const newEmail = typeof patch.email === "string" ? patch.email.toLowerCase() : "";
      if (newEmail && newEmail !== String(account.email || "").toLowerCase()) {
        const { data: duplicate, error: duplicateError } = await directory.from("projectflow_app_users")
          .select("legacy_user_id").eq("email", newEmail).neq("legacy_user_id", profileId).limit(1);
        if (duplicateError || (duplicate && duplicate.length)) return jsonResponse({ error: "Email sudah dipakai akun lain atau belum dapat diperiksa." }, 409, cors);
        const { error: authUpdateError } = await directory.auth.admin.updateUserById(authData.user.id, { email: newEmail, email_confirm: true });
        if (authUpdateError) return jsonResponse({ error: "Email akun belum dapat diperbarui." }, 400, cors);
      }
      if (newPassword) {
        const { error: passwordError } = await directory.auth.admin.updateUserById(authData.user.id, { password: newPassword });
        if (passwordError) return jsonResponse({ error: "Password belum dapat diperbarui." }, 400, cors);
        patch.password_reset_required = false;
      }
      if (Object.keys(patch).length) {
        const { error: profileError } = await directory.from("projectflow_app_users").update(patch).eq("legacy_user_id", profileId);
        if (profileError) return jsonResponse({ error: "Profil belum dapat diperbarui." }, 500, cors);
      }
      return jsonResponse({ success: true, message: "Profil berhasil diperbarui." }, 200, cors);
    }

    if (action === "admin-user") {
      const accessToken = String(body?.accessToken || "");
      const operation = String(body?.operation || "");
      const input = body?.data && typeof body.data === "object" ? body.data as Record<string, unknown> : {};
      const profileId = String(body?.profileId || "");
      if (!accessToken || !["create", "update", "delete"].includes(operation)) {
        return jsonResponse({ error: "Permintaan pengelolaan pengguna tidak valid." }, 400, cors);
      }
      const authorization = await authorizeUserAdmin(directory, authClient, supabaseUrl, anonKey, accessToken, operation);
      if (authorization.error) return jsonResponse({ error: authorization.error }, 403, cors);
      const actor = authorization.actor!;
      const isAdmin = authorization.roles!.includes("admin");

      if (operation === "create") {
        const username = String(input.username || "").trim().toLowerCase();
        const fullName = String(input.fullName || "").trim();
        const email = String(input.email || "").trim().toLowerCase();
        const password = String(input.password || "");
        const role = normalizeRole(input.role || "technician");
        const status = String(input.status || "active");
        const extraRoles = normalizedAdditionalRoles(input.additionalRoles, role);
        if (!/^[a-z0-9._@-]{3,60}$/.test(username) || !fullName || fullName.length > 100) return jsonResponse({ error: "Nama dan username wajib diisi. Username harus 3–60 karakter." }, 400, cors);
        if (!validRoles.includes(role) || (!isAdmin && ["admin", "director"].includes(role))) return jsonResponse({ error: "Role pengguna tidak valid atau tidak dapat dibuat oleh akun Anda." }, 403, cors);
        if (!validEmail(email)) return jsonResponse({ error: "Email aktif wajib diisi untuk membuat akun login Supabase." }, 400, cors);
        if (password.length < 8 || password.length > 100) return jsonResponse({ error: "Password awal harus 8–100 karakter." }, 400, cors);
        if (!["active", "inactive"].includes(status)) return jsonResponse({ error: "Status pengguna tidak valid." }, 400, cors);
        const [{ data: usernameCollision, error: usernameCheckError }, { data: emailCollision, error: emailCheckError }] = await Promise.all([
          directory.from("projectflow_app_users").select("legacy_user_id").eq("username", username).limit(1),
          directory.from("projectflow_app_users").select("legacy_user_id").eq("email", email).limit(1),
        ]);
        if (usernameCheckError || emailCheckError) return jsonResponse({ error: "Username dan email belum dapat diperiksa." }, 500, cors);
        if (usernameCollision?.length) return jsonResponse({ success: false, message: "Username sudah digunakan." }, 200, cors);
        if (emailCollision?.length) return jsonResponse({ error: "Email sudah digunakan akun lain." }, 409, cors);
        const { data: createdAuth, error: createAuthError } = await directory.auth.admin.createUser({
          email, password, email_confirm: true, user_metadata: { username },
        });
        if (createAuthError || !createdAuth.user) return jsonResponse({ error: "Akun login belum dapat dibuat. Periksa email dan password." }, 400, cors);
        const legacyId = crypto.randomUUID();
        const now = new Date().toISOString();
        const profile = {
          legacy_user_id: legacyId, username, email, full_name: fullName,
          department: String(input.department || "").trim().slice(0, 100),
          position: String(input.position || "").trim().slice(0, 100),
          phone: String(input.phone || "").trim().slice(0, 100), role,
          additional_roles: JSON.stringify(extraRoles), avatar: String(input.avatar || ""),
          status, password_reset_required: false, auth_user_id: createdAuth.user.id, imported_at: now,
        };
        const { error: profileInsertError } = await directory.from("projectflow_app_users").insert(profile);
        if (profileInsertError) {
          await directory.auth.admin.deleteUser(createdAuth.user.id);
          return jsonResponse({ error: "Profil pengguna belum dapat disimpan. Username atau email mungkin sudah dipakai." }, 409, cors);
        }
        return jsonResponse({ success: true, id: legacyId, message: "User berhasil dibuat." }, 200, cors);
      }

      const { data: target, error: targetError } = await directory.from("projectflow_app_users")
        .select("legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status, auth_user_id")
        .eq("legacy_user_id", profileId).maybeSingle();
      if (targetError || !target) return jsonResponse({ success: false, message: "User tidak ditemukan." }, 200, cors);
      const targetRole = normalizeRole(target.role);
      if (!isAdmin && ["admin", "director"].includes(targetRole)) return jsonResponse({ error: "Project Manager tidak dapat mengubah akun Administrator atau Direksi." }, 403, cors);

      if (operation === "delete") {
        if (!profileId || actor.legacy_user_id === profileId) return jsonResponse({ success: false, message: "Akun yang sedang digunakan tidak dapat dihapus." }, 200, cors);
        if (targetRole === "admin") {
          const { count, error: countError } = await directory.from("projectflow_app_users")
            .select("legacy_user_id", { count: "exact", head: true }).eq("status", "active").eq("role", "admin").neq("legacy_user_id", profileId);
          if (countError) return jsonResponse({ error: "Jumlah Administrator aktif belum dapat diperiksa." }, 500, cors);
          if (!count) return jsonResponse({ success: false, message: "Minimal harus ada satu Administrator aktif." }, 200, cors);
        }
        if (target.auth_user_id) {
          const { error: deleteAuthError } = await directory.auth.admin.deleteUser(target.auth_user_id);
          if (deleteAuthError) return jsonResponse({ error: "Sesi akun belum dapat dicabut." }, 500, cors);
        }
        const { error: deleteProfileError } = await directory.from("projectflow_app_users").delete().eq("legacy_user_id", profileId);
        if (deleteProfileError) return jsonResponse({ error: "Profil pengguna belum dapat dihapus." }, 500, cors);
        return jsonResponse({ success: true, message: "User berhasil dihapus." }, 200, cors);
      }

      const patch: Record<string, unknown> = {};
      for (const key of ["fullName", "email", "department", "position", "phone", "avatar", "status"]) {
        if (input[key] === undefined) continue;
        const value = String(input[key] ?? "").trim();
        const max = key === "fullName" ? 100 : 100;
        if (value.length > max) return jsonResponse({ error: "Nilai " + key + " terlalu panjang." }, 400, cors);
        if (key === "fullName") patch.full_name = value;
        else if (key === "email") {
          const normalizedEmail = value.toLowerCase();
          if (!validEmail(normalizedEmail)) return jsonResponse({ error: "Email aktif wajib diisi untuk login Supabase." }, 400, cors);
          patch.email = normalizedEmail;
        } else if (key === "status") {
          if (!["active", "inactive"].includes(value)) return jsonResponse({ error: "Status pengguna tidak valid." }, 400, cors);
          patch.status = value;
        } else patch[key] = value;
      }
      if (input.role !== undefined) {
        const nextRole = normalizeRole(input.role);
        if (!validRoles.includes(nextRole) || (!isAdmin && ["admin", "director"].includes(nextRole))) return jsonResponse({ error: "Role pengguna tidak valid atau tidak dapat ditetapkan oleh akun Anda." }, 403, cors);
        patch.role = nextRole;
      }
      if (input.additionalRoles !== undefined) {
        const nextPrimary = String(patch.role || target.role);
        patch.additional_roles = JSON.stringify(normalizedAdditionalRoles(input.additionalRoles, nextPrimary));
      }
      if (actor.legacy_user_id === profileId && ((patch.status && patch.status !== "active") || (patch.role && patch.role !== targetRole))) {
        return jsonResponse({ error: "Anda tidak dapat menonaktifkan akun atau mengubah role akun Anda sendiri." }, 400, cors);
      }
      if (targetRole === "admin" && ((patch.status && patch.status !== "active") || (patch.role && patch.role !== "admin"))) {
        const { count, error: countError } = await directory.from("projectflow_app_users")
          .select("legacy_user_id", { count: "exact", head: true }).eq("status", "active").eq("role", "admin").neq("legacy_user_id", profileId);
        if (countError) return jsonResponse({ error: "Jumlah Administrator aktif belum dapat diperiksa." }, 500, cors);
        if (!count) return jsonResponse({ error: "Minimal harus ada satu Administrator aktif." }, 400, cors);
      }

      const newEmail = String(patch.email || target.email || "").toLowerCase();
      const password = String(input.password || "");
      if (password && (password.length < 8 || password.length > 100)) return jsonResponse({ error: "Password baru harus 8–100 karakter." }, 400, cors);
      if (newEmail !== String(target.email || "").toLowerCase()) {
        const { data: duplicate, error: duplicateError } = await directory.from("projectflow_app_users")
          .select("legacy_user_id").eq("email", newEmail).neq("legacy_user_id", profileId).limit(1);
        if (duplicateError || (duplicate && duplicate.length)) return jsonResponse({ error: "Email sudah dipakai akun lain atau belum dapat diperiksa." }, 409, cors);
      }
      let linkedAuthId = target.auth_user_id;
      if (linkedAuthId && (password || newEmail !== String(target.email || "").toLowerCase())) {
        const authUpdate: Record<string, unknown> = { email: newEmail, email_confirm: true };
        if (password) authUpdate.password = password;
        const { error: authUpdateError } = await directory.auth.admin.updateUserById(linkedAuthId, authUpdate);
        if (authUpdateError) return jsonResponse({ error: "Email atau password akun belum dapat diperbarui." }, 400, cors);
      } else if (!linkedAuthId && password) {
        const { data: newAuth, error: newAuthError } = await directory.auth.admin.createUser({ email: newEmail, password, email_confirm: true, user_metadata: { username: target.username } });
        if (newAuthError || !newAuth.user) return jsonResponse({ error: "Akun login Supabase belum dapat dibuat." }, 400, cors);
        linkedAuthId = newAuth.user.id;
        patch.auth_user_id = linkedAuthId;
      }
      if (password) patch.password_reset_required = false;
      if (Object.keys(patch).length) {
        const { error: updateError } = await directory.from("projectflow_app_users").update(patch).eq("legacy_user_id", profileId);
        if (updateError) return jsonResponse({ error: "Data pengguna belum dapat diperbarui." }, 500, cors);
      }
      return jsonResponse({ success: true, message: "User berhasil diupdate." }, 200, cors);
    }

    if (action === "session") {
      const token = String(body?.accessToken || "");
      if (!token) return jsonResponse({ error: "Sesi tidak ditemukan." }, 401, cors);
      const { data: authData, error: authError } = await authClient.auth.getUser(token);
      if (authError || !authData.user) return jsonResponse({ error: "Sesi sudah berakhir." }, 401, cors);

      let { data: account, error: profileError } = await directory
        .from("projectflow_app_users")
        .select("legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status, password_reset_required")
        .eq("auth_user_id", authData.user.id)
        .maybeSingle();
      if (!account && authData.user.email && authData.user.email_confirmed_at) {
        const { data: unlinked, error: lookupError } = await directory.from("projectflow_app_users")
          .select("legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status, password_reset_required")
          .eq("email", authData.user.email.toLowerCase()).eq("status", "active").maybeSingle();
        if (!lookupError && unlinked) {
          const { error: linkError } = await directory.from("projectflow_app_users")
            .update({ auth_user_id: authData.user.id }).eq("legacy_user_id", unlinked.legacy_user_id).is("auth_user_id", null);
          if (!linkError) {
            const { data: linked, error: linkedError } = await directory.from("projectflow_app_users")
              .select("legacy_user_id, username, email, full_name, department, position, phone, role, additional_roles, avatar, status, password_reset_required")
              .eq("auth_user_id", authData.user.id).maybeSingle();
            if (!linkedError && linked) { account = linked; profileError = null; }
          }
        }
      }
      if (profileError || !account || account.status !== "active") {
        return jsonResponse({ error: "Profil pengguna tidak ditemukan atau tidak aktif." }, 403, cors);
      }

      return jsonResponse({
        user: publicProfile(account),
      }, 200, cors);
    }

    return jsonResponse({ error: "Aksi autentikasi tidak dikenal." }, 400, cors);
  } catch (_error) {
    return jsonResponse({ error: "Permintaan autentikasi tidak dapat diproses." }, 400, cors);
  }
});
