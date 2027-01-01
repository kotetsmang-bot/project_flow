// Allowlisted RPC bridge used by the static ProjectFlow UI.
// Each operation validates the user's Supabase JWT and executes with that user's JWT.
import { createClient } from "npm:@supabase/supabase-js@2";
import webpush from "npm:web-push@3.6.7";

let webPushConfigured = false;
function configureWebPush(): boolean {
  if (webPushConfigured) return true;
  const pub = String(Deno.env.get("WEBPUSH_VAPID_PUBLIC_KEY") || "").trim();
  const priv = String(Deno.env.get("WEBPUSH_VAPID_PRIVATE_KEY") || "").trim();
  const subject = String(Deno.env.get("WEBPUSH_SUBJECT") || "mailto:admin@atap.co.id").trim();
  if (!pub || !priv) return false;
  try {
    webpush.setVapidDetails(subject, pub, priv);
    webPushConfigured = true;
    return true;
  } catch (err) {
    console.error("[WebPush] Invalid VAPID config:", err instanceof Error ? err.message : String(err));
    return false;
  }
}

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

function normalizeMime(value: unknown): string {
  const clean = String(value || "").toLowerCase().split(";")[0].trim();
  if (clean === "image/jpg" || clean === "image/pjpeg") return "image/jpeg";
  return clean;
}

const rpcRoutes: Record<string, (args: unknown[]) => { name: string; params: Record<string, unknown> }> = {
  getWorkflowData: (args) => ({ name: "projectflow_get_workflow_data", params: { p_options: args[1] || {} } }),
  getBackupDataForSession: () => ({ name: "projectflow_get_backup_data", params: {} }),
  getSubtasksForSession: (args) => ({ name: "projectflow_get_subtasks", params: { p_task_id: String(args[1] || "") } }),
  getSubtasksForTasksSession: (args) => ({ name: "projectflow_get_subtasks_batch", params: { p_task_ids: Array.isArray(args[1]) ? args[1] : [] } }),
  createProjectRequest: (args) => ({ name: "projectflow_create_project", params: { p_data: args[1] || {} } }),
  updateProjectSecure: (args) => ({ name: "projectflow_update_project", params: { p_id: String(args[1] || ""), p_data: args[2] || {} } }),
  updateProject: (args) => ({ name: "projectflow_set_project_archive_status", params: { p_id: String(args[0] || ""), p_status: String((args[1] || {}).status || "") } }),
  deleteProject: (args) => ({ name: "projectflow_delete_project", params: { p_id: String(args[0] || "") } }),
  transitionProjectWorkflow: (args) => ({ name: "projectflow_transition_project_workflow", params: { p_project_id: String(args[1] || ""), p_next_status: String(args[2] || ""), p_comment: String(args[3] || "") } }),
  setWorkPostponeState: (args) => ({
    name: "projectflow_set_postpone_state",
    params: {
      p_entity_type: String(args[1] || ""),
      p_id: String(args[2] || ""),
      p_action: String(args[3] || ""),
      p_reason: String(args[4] || ""),
      p_resume_date: String(args[5] || ""),
      p_evidence: Array.isArray(args[6]) ? args[6] : [],
    },
  }),
  saveRoleMenuPermissions: (args) => ({ name: "projectflow_save_role_menu_permissions", params: { p_role: String(args[1] || ""), p_modules: Array.isArray(args[2]) ? args[2] : [] } }),
  reviewRnDIntake: (args) => ({ name: "projectflow_review_rnd_intake", params: { p_id: String(args[1] || ""), p_decision: String(args[2] || ""), p_comment: String(args[3] || "") } }),
  saveWorkflowDocument: (args) => ({ name: "projectflow_save_workflow_document", params: { p_id: String(args[1] || ""), p_data: args[2] || {}, p_file: args[3] || null } }),
  createTask: (args) => ({ name: "projectflow_create_task_v2", params: { p_data: args[0] || {} } }),
  updateTask: (args) => ({ name: "projectflow_update_task_v2", params: { p_id: String(args[0] || ""), p_data: args[1] || {} } }),
  deleteTask: (args) => ({ name: "projectflow_delete_task", params: { p_id: String(args[0] || "") } }),
  addSubtask: (args) => ({ name: "projectflow_add_subtask_v2", params: { p_data: args[0] || {} } }),
  updateSubtask: (args) => ({ name: "projectflow_update_subtask_v2", params: { p_id: String(args[0] || ""), p_data: args[1] || {} } }),
  deleteSubtask: (args) => ({ name: "projectflow_delete_subtask", params: { p_id: String(args[0] || "") } }),
  createJobOrder: (args) => ({ name: "projectflow_create_job_order_v2", params: { p_data: args[1] || {} } }),
  updateJobOrder: (args) => ({ name: "projectflow_update_job_order_v2", params: { p_id: String(args[1] || ""), p_data: args[2] || {} } }),
  updateJobOrderProgress: (args) => ({ name: "projectflow_update_job_order_progress_v2", params: {
    p_id: String(args[1] || ""), p_progress: Number(args[2]), p_note: String(args[3] || ""), p_evidence: Array.isArray(args[4]) ? args[4] : [],
    p_evidence_edits: Array.isArray(args[5]) ? args[5] : [],
  } }),
  reviewJobOrder: (args) => ({ name: "projectflow_review_job_order", params: {
    p_id: String(args[1] || ""), p_decision: String(args[2] || ""), p_comment: String(args[3] || ""),
  } }),
  getTaskProgressWorkflowForSession: (args) => ({ name: "projectflow_get_task_progress_workflow", params: { p_task_id: String(args[1] || "") } }),
  submitTaskProgressUpdate: (args) => ({ name: "projectflow_submit_task_progress", params: { p_data: args[0] || {} } }),
  reviewTaskProgressUpdate: (args) => ({ name: "projectflow_review_task_progress", params: { p_data: args[0] || {} } }),
  getNotificationsForSession: (args) => ({ name: "projectflow_get_notifications", params: { p_options: args[1] || {} } }),
  markNotificationsReadForSession: (args) => ({ name: "projectflow_mark_notifications_read", params: { p_keys: Array.isArray(args[1]) ? args[1] : [] } }),
  getTaskDetailSectionsForSession: (args) => ({ name: "projectflow_get_task_detail_sections", params: { p_task_id: String(args[1] || "") } }),
  getCommentsForSession: (args) => ({ name: "projectflow_get_comments", params: { p_task_id: String(args[1] || "") } }),
  addComment: (args) => ({ name: "projectflow_create_comment", params: { p_data: args[0] || {} } }),
  getJobOrderChatForSession: (args) => ({ name: "projectflow_get_job_order_messages", params: { p_job_order_id: String(args[1] || "") } }),
  addJobOrderChatMessage: (args) => ({ name: "projectflow_create_job_order_message", params: { p_data: args[0] || {} } }),
  getProjectTimelineProgressDatesForSession: (args) => ({ name: "projectflow_get_timeline_progress_dates", params: { p_task_ids: Array.isArray(args[1]) ? args[1] : [] } }),
  getWeeklyReportModuleDataForSession: (args) => ({ name: "projectflow_get_weekly_report_data", params: { p_options: {} } }),
  saveWeeklyReportForSession: (args) => ({ name: "projectflow_save_weekly_report", params: { p_data: args[1] || {} } }),
  getTaskWorkReportModuleDataForSession: (args) => ({ name: "projectflow_get_task_work_report_data", params: { p_options: args[1] || {} } }),
  saveTaskWorkReportForSession: (args) => ({ name: "projectflow_save_task_work_report", params: { p_data: args[1] || {} } }),
  saveTaskWorkReportLetterheadForSession: (args) => ({ name: "projectflow_save_task_work_report_letterhead", params: { p_data: args[1] || {}, p_file: args[2] || {} } }),
  saveTaskWorkReportTemplateForSession: (args) => ({ name: "projectflow_save_task_work_report_template", params: { p_data: args[1] || {} } }),
  getTaskWorkReportLogoForSession: (args) => ({ name: "projectflow_get_task_work_report_logo", params: { p_letterhead_id: String(args[1] || ""), p_report_id: String(args[2] || "") } }),
  saveFieldForm: (args) => {
    const data = (args[1] || {}) as Record<string, unknown>;
    return data.id
      ? { name: "projectflow_update_field_form", params: { p_form_id: String(data.id), p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } }
      : { name: "projectflow_save_field_form", params: { p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } };
  },
  saveDeliveryNoteForm: (args) => {
    const data = (args[1] || {}) as Record<string, unknown>;
    return data.id
      ? { name: "projectflow_update_delivery_note_form", params: { p_form_id: String(data.id), p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } }
      : { name: "projectflow_save_delivery_note_form", params: { p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } };
  },
  saveWorkPermitForm: (args) => {
    const data = (args[1] || {}) as Record<string, unknown>;
    return data.id
      ? { name: "projectflow_update_field_form", params: { p_form_id: String(data.id), p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } }
      : { name: "projectflow_save_work_permit_form", params: { p_data: data, p_evidence: Array.isArray(args[2]) ? args[2] : [] } };
  },
  deleteFieldForm: (args) => ({ name: "projectflow_delete_field_form", params: { p_form_id: String(args[1] || "") } }),
  getFieldFormEvidenceImageForSession: (args) => ({ name: "projectflow_get_field_form_evidence", params: { p_form_id: String(args[1] || ""), p_file_id: String(args[2] || "") } }),
  createWorkflowRecord: (args) => {
    const moduleName = String(args[1] || "");
    if (moduleName === "materials") return { name: "projectflow_create_material_request", params: { p_data: args[2] || {} } };
    if (moduleName === "issues" || moduleName === "rnd") return { name: "projectflow_create_workflow_record", params: { p_module: moduleName, p_data: args[2] || {} } };
    throw new Error("Modul " + (moduleName || "ini") + " belum dipindahkan ke API Supabase.");
  },
  updateWorkflowRecord: (args) => {
    const moduleName = String(args[1] || "");
    if (moduleName === "materials") return { name: "projectflow_update_material_request", params: { p_id: String(args[2] || ""), p_data: args[3] || {} } };
    if (moduleName === "issues") return { name: "projectflow_update_workflow_record", params: { p_module: moduleName, p_id: String(args[2] || ""), p_data: args[3] || {} } };
    throw new Error("Modul " + (moduleName || "ini") + " belum dipindahkan ke API Supabase.");
  },
  deleteMaterialRequest: (args) => ({ name: "projectflow_delete_material_request", params: { p_id: String(args[1] || "") } }),
  confirmMaterialAvailability: (args) => ({ name: "projectflow_material_action", params: { p_action: "confirmMaterialAvailability", p_args: args.slice(1) } }),
  reviewMaterialRequest: (args) => ({ name: "projectflow_material_action", params: { p_action: "reviewMaterialRequest", p_args: args.slice(1) } }),
  reviewMaterialRequestsBulk: (args) => ({ name: "projectflow_bulk_review_material_requests", params: { p_group_ids: Array.isArray(args[1]) ? args[1] : [], p_note: String(args[2] || "") } }),
  verifyMaterialPurchase: (args) => ({ name: "projectflow_material_action", params: { p_action: "verifyMaterialPurchase", p_args: args.slice(1) } }),
  createMaterialPurchaseOrder: (args) => ({ name: "projectflow_material_action", params: { p_action: "createMaterialPurchaseOrder", p_args: args.slice(1) } }),
  approveMaterialPurchaseRequest: (args) => ({ name: "projectflow_material_action", params: { p_action: "approveMaterialPurchaseRequest", p_args: args.slice(1) } }),
  markMaterialReceived: (args) => ({ name: "projectflow_material_action", params: { p_action: "markMaterialReceived", p_args: args.slice(1) } }),
  resolveMaterialReceiptIssue: (args) => ({ name: "projectflow_material_action", params: { p_action: "resolveMaterialReceiptIssue", p_args: args.slice(1) } }),
  recordMaterialHandover: (args) => ({ name: "projectflow_material_action", params: { p_action: "recordMaterialHandover", p_args: args.slice(1) } }),
  recordToolIssue: (args) => ({ name: "projectflow_material_action", params: { p_action: "recordToolIssue", p_args: args.slice(1) } }),
  recordToolReturn: (args) => ({ name: "projectflow_material_action", params: { p_action: "recordToolReturn", p_args: args.slice(1) } }),
  registerDeviceToken: (args) => ({ name: "projectflow_register_device_token", params: { p_token: String(args[1] || ""), p_platform: String(args[2] || "android"), p_device_label: String(args[3] || "") } }),
  unregisterDeviceToken: (args) => ({ name: "projectflow_unregister_device_token", params: { p_token: String(args[1] || "") } }),
};

const PUSH_TRIGGER_METHODS = new Set([
  "createTask",
  "updateTask",
  "addSubtask",
  "updateSubtask",
  "submitTaskProgressUpdate",
  "reviewTaskProgressUpdate",
  "createJobOrder",
  "updateJobOrder",
  "updateJobOrderProgress",
  "reviewJobOrder",
  "createWorkflowRecord",
  "confirmMaterialAvailability",
  "reviewMaterialRequest",
  "reviewMaterialRequestsBulk",
  "approveMaterialPurchaseRequest",
  "createMaterialPurchaseOrder",
  "markMaterialReceived",
  "resolveMaterialReceiptIssue",
  "recordMaterialHandover",
  "recordToolIssue",
  "addComment",
  "addJobOrderChatMessage",
  "setWorkPostponeState",
]);

function errorMessage(error: { code?: string; message?: string }): string {
  const msg = String(error.message || "").trim();
  if (error.code === "42501") {
    return msg && !/^permission denied|^new row violates row-level security|^must be owner/i.test(msg)
      ? msg
      : "Akses tidak diizinkan untuk akun ini.";
  }
  return error.code === "P0001" ? (msg || "Permintaan belum dapat diproses.") :
    "Permintaan belum dapat diproses di Supabase.";
}

function cors(origin: string | null): Record<string, string> {
  return {
    "Access-Control-Allow-Origin": origin && allowedOrigins.has(origin) ? origin : "null",
    "Access-Control-Allow-Headers": "authorization, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Max-Age": "86400",
    "Vary": "Origin",
  };
}

function respond(body: unknown, status: number, headers: Record<string, string>): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...headers, "Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store" },
  });
}

function defaultSupabaseKey(variableName: string): string {
  try {
    const keys = JSON.parse(Deno.env.get(variableName) || "{}") as Record<string, unknown>;
    return String(keys.default || "");
  } catch (_error) {
    return "";
  }
}

function defaultSupabaseSecretKey(): string {
  return Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || defaultSupabaseKey("SUPABASE_SECRET_KEYS");
}

let cachedDriveAccessToken: { token: string; expiresAt: number } | null = null;
let cachedFcmAccessToken: { token: string; expiresAt: number; projectId: string } | null = null;
const driveFileDownloadCache = new Map<string, { payload: Record<string, unknown>; expiresAt: number }>();

function base64UrlEncode(input: Uint8Array | string): string {
  const bytes = typeof input === "string" ? new TextEncoder().encode(input) : input;
  let binary = "";
  for (let i = 0; i < bytes.length; i++) binary += String.fromCharCode(bytes[i]);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function pemToArrayBuffer(pem: string): ArrayBuffer {
  const clean = pem
    .replace(/-----BEGIN PRIVATE KEY-----/g, "")
    .replace(/-----END PRIVATE KEY-----/g, "")
    .replace(/\s+/g, "");
  const binary = atob(clean);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes.buffer;
}

async function getFcmAccessToken(): Promise<{ token: string; projectId: string; error?: string }> {
  const b64 = (Deno.env.get("FCM_SERVICE_ACCOUNT_B64") || "").trim();
  const rawJson = (Deno.env.get("FCM_SERVICE_ACCOUNT_JSON") || "").replace(/^\uFEFF/, "").trim();
  let raw = "";
  if (b64) {
    try {
      raw = new TextDecoder().decode(base64ToUint8Array(b64)).replace(/^\uFEFF/, "").trim();
    } catch (err) {
      const msg = "Decode FCM_SERVICE_ACCOUNT_B64 gagal: " + (err instanceof Error ? err.message : String(err));
      console.error("[FCM]", msg);
      return { token: "", projectId: "", error: msg };
    }
  } else {
    raw = rawJson;
  }
  if (!raw) {
    const msg = "Secret FCM_SERVICE_ACCOUNT_B64 / JSON kosong.";
    console.error("[FCM]", msg);
    return { token: "", projectId: "", error: msg };
  }
  if (cachedFcmAccessToken && cachedFcmAccessToken.expiresAt > Date.now()) {
    return { token: cachedFcmAccessToken.token, projectId: cachedFcmAccessToken.projectId };
  }
  let sa: {
    project_id?: string;
    client_email?: string;
    private_key?: string;
    token_uri?: string;
  };
  try {
    sa = JSON.parse(raw);
  } catch (err) {
    const msg = "Parse JSON service account gagal: " + (err instanceof Error ? err.message : String(err));
    console.error("[FCM]", msg);
    return { token: "", projectId: "", error: msg };
  }
  const projectId = String(sa.project_id || "").trim();
  const clientEmail = String(sa.client_email || "").trim();
  const privateKeyPem = String(sa.private_key || "").replace(/\\n/g, "\n").trim();
  const tokenUri = String(sa.token_uri || "https://oauth2.googleapis.com/token").trim();
  if (!projectId || !clientEmail || !privateKeyPem) {
    const msg = "Field project_id/client_email/private_key tidak lengkap.";
    console.error("[FCM]", msg);
    return { token: "", projectId, error: msg };
  }

  const nowSec = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = base64UrlEncode(JSON.stringify({
    iss: clientEmail,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: tokenUri,
    iat: nowSec,
    exp: nowSec + 3600,
  }));
  const signingInput = `${header}.${claim}`;
  let signature: ArrayBuffer;
  try {
    const cryptoKey = await crypto.subtle.importKey(
      "pkcs8",
      pemToArrayBuffer(privateKeyPem),
      { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
      false,
      ["sign"],
    );
    signature = await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      cryptoKey,
      new TextEncoder().encode(signingInput),
    );
  } catch (err) {
    const msg = "Sign private key gagal: " + (err instanceof Error ? err.message : String(err));
    console.error("[FCM]", msg);
    return { token: "", projectId, error: msg };
  }
  const assertion = `${signingInput}.${base64UrlEncode(new Uint8Array(signature))}`;

  const tokenRes = await fetch(tokenUri, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion,
    }),
  });
  if (!tokenRes.ok) {
    const errBody = await tokenRes.text().catch(() => "");
    const msg = `OAuth2 HTTP ${tokenRes.status}: ${errBody.slice(0, 180)}`;
    console.error("[FCM]", msg);
    return { token: "", projectId, error: msg };
  }
  const tokenJson = await tokenRes.json() as { access_token?: string };
  if (!tokenJson.access_token) {
    const msg = "OAuth2 tidak mengembalikan access_token.";
    console.error("[FCM]", msg);
    return { token: "", projectId, error: msg };
  }
  cachedFcmAccessToken = {
    token: tokenJson.access_token,
    projectId,
    expiresAt: Date.now() + 50 * 60 * 1000,
  };
  return { token: cachedFcmAccessToken.token, projectId };
}

interface PushTarget {
  username?: string;
  title?: string;
  body?: string;
  route?: string;
  targetId?: string;
}

interface PushDispatchSummary {
  projectId: string;
  tokenCount: number;
  attempted: number;
  sent: number;
  failed: number;
  lastError: string;
}

async function dispatchFcmTargets(projectUrl: string, targets: PushTarget[]): Promise<PushDispatchSummary> {
  const summary: PushDispatchSummary = { projectId: "", tokenCount: 0, attempted: 0, sent: 0, failed: 0, lastError: "" };
  if (!Array.isArray(targets) || !targets.length) return summary;
  const secretKey = defaultSupabaseSecretKey();
  if (!secretKey) {
    summary.lastError = "Kunci server Supabase belum tersedia.";
    console.error("[FCM] Missing secret key");
    return summary;
  }
  const usernames = Array.from(new Set(targets.map((t) => String(t.username || "").toLowerCase().trim()).filter(Boolean)));
  if (!usernames.length) return summary;

  const adminClient = createClient(projectUrl, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
  let tokenRows: Array<{ username?: string; token?: string }> = [];
  const rpcRes = await adminClient.rpc("projectflow_list_device_tokens_for_users", { p_usernames: usernames });
  if (!rpcRes.error && Array.isArray(rpcRes.data)) {
    tokenRows = rpcRes.data as Array<{ username?: string; token?: string }>;
  } else {
    const tableRes = await adminClient
      .from("projectflow_device_tokens")
      .select("username, token")
      .in("username", usernames);
    if (tableRes.error) {
      summary.lastError = tableRes.error.message || rpcRes.error?.message || "Gagal membaca daftar token perangkat.";
      console.error("[FCM] Token lookup error:", summary.lastError);
      return summary;
    }
    tokenRows = (Array.isArray(tableRes.data) ? tableRes.data : []) as Array<{ username?: string; token?: string }>;
  }
  if (!tokenRows.length) {
    console.log("[FCM] No device tokens found for users:", usernames.join(","));
    return summary;
  }
  summary.tokenCount = tokenRows.length;

  const hasFcmTokens = tokenRows.some((row) => {
    const tok = String((row as { token?: string }).token || "").trim();
    return tok.length > 0 && !tok.startsWith("{");
  });
  const hasWebPushTokens = tokenRows.some((row) => {
    const tok = String((row as { token?: string }).token || "").trim();
    return tok.startsWith("{");
  });

  let authInfo: { token: string; projectId: string; error?: string } = { token: "", projectId: "" };
  if (hasFcmTokens) {
    authInfo = await getFcmAccessToken().catch((err) => ({
      token: "",
      projectId: "",
      error: err instanceof Error ? err.message : String(err),
    }));
    summary.projectId = authInfo.projectId || "";
    if ((authInfo.error || !authInfo.token) && !hasWebPushTokens) {
      summary.lastError = authInfo.error || "Gagal membuat token OAuth2 Firebase.";
      return summary;
    }
  }
  const webPushReady = hasWebPushTokens ? configureWebPush() : false;
  if (hasWebPushTokens && !webPushReady && !authInfo.token) {
    summary.lastError = authInfo.error || "Konfigurasi VAPID Web Push belum lengkap.";
    return summary;
  }

  const tokensByUser = new Map<string, string[]>();
  for (const row of tokenRows) {
    const uname = String((row as { username?: string }).username || "").toLowerCase().trim();
    const tok = String((row as { token?: string }).token || "").trim();
    if (!uname || !tok) continue;
    const list = tokensByUser.get(uname) || [];
    list.push(tok);
    tokensByUser.set(uname, list);
  }

  const endpoint = authInfo.projectId
    ? `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(authInfo.projectId)}/messages:send`
    : "";
  const staleTokens: string[] = [];

  await Promise.all(targets.map(async (target) => {
    const uname = String(target.username || "").toLowerCase().trim();
    const deviceTokens = tokensByUser.get(uname) || [];
    if (!deviceTokens.length) return;
    const title = String(target.title || "ProjectFlow").slice(0, 120);
    const body = String(target.body || "").slice(0, 300);
    const route = String(target.route || "dashboard");
    const targetId = String(target.targetId || "");

    await Promise.all(deviceTokens.map(async (deviceToken) => {
      if (deviceToken.startsWith("{")) {
        summary.attempted += 1;
        if (!webPushReady) {
          summary.failed += 1;
          summary.lastError = "Konfigurasi VAPID Web Push belum lengkap.";
          return;
        }
        let sub: { endpoint?: string; keys?: { p256dh?: string; auth?: string } } | null = null;
        try {
          sub = JSON.parse(deviceToken);
        } catch (_parseErr) {
          summary.failed += 1;
          summary.lastError = "Subscription Web Push tidak valid.";
          staleTokens.push(deviceToken);
          return;
        }
        if (!sub || !sub.endpoint || !sub.keys?.p256dh || !sub.keys?.auth) {
          summary.failed += 1;
          summary.lastError = "Subscription Web Push tidak lengkap.";
          staleTokens.push(deviceToken);
          return;
        }
        try {
          await webpush.sendNotification(
            sub as webpush.PushSubscription,
            JSON.stringify({
              title,
              body,
              route,
              targetId,
              tag: `pf-${route}-${targetId || Date.now()}`,
            }),
            { TTL: 86400, urgency: "high" },
          );
          summary.sent += 1;
        } catch (wpErr) {
          summary.failed += 1;
          const statusCode = Number((wpErr as { statusCode?: number })?.statusCode || 0);
          const msg = wpErr instanceof Error ? wpErr.message : String(wpErr);
          summary.lastError = statusCode ? `WebPush HTTP ${statusCode}: ${msg.slice(0, 160)}` : msg.slice(0, 180);
          console.error("[WebPush] Send failed:", summary.lastError);
          if (statusCode === 404 || statusCode === 410) {
            staleTokens.push(deviceToken);
          }
        }
        return;
      }

      if (!authInfo.token || !endpoint) {
        summary.attempted += 1;
        summary.failed += 1;
        summary.lastError = authInfo.error || "Token OAuth2 Firebase tidak tersedia.";
        return;
      }

      summary.attempted += 1;
      try {
        const res = await fetch(endpoint, {
          method: "POST",
          headers: {
            "Authorization": `Bearer ${authInfo.token}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            message: {
              token: deviceToken,
              notification: { title, body },
              android: {
                priority: "HIGH",
                notification: {
                  channel_id: "projectflow_alerts",
                  sound: "default",
                },
              },
              data: { route, targetId },
            },
          }),
        });
        if (res.ok) {
          summary.sent += 1;
        } else {
          summary.failed += 1;
          const errText = await res.text().catch(() => "");
          let errCode = `HTTP ${res.status}`;
          try {
            const errJson = JSON.parse(errText) as { error?: { status?: string; message?: string } };
            if (errJson?.error?.message) errCode = `${errJson.error.status || res.status}: ${errJson.error.message}`;
          } catch (_e) {
            if (errText) errCode = `HTTP ${res.status}: ${errText.slice(0, 180)}`;
          }
          summary.lastError = errCode;
          console.error("[FCM] Send failed:", errCode);
          if (res.status === 404 || /UNREGISTERED|INVALID_ARGUMENT/i.test(errText)) {
            staleTokens.push(deviceToken);
          }
        }
      } catch (err) {
        summary.failed += 1;
        summary.lastError = err instanceof Error ? err.message : String(err);
        console.error("[FCM] Fetch error:", summary.lastError);
      }
    }));
  }));

  console.log(`[PUSH] fcmProject=${summary.projectId || "none"} attempted=${summary.attempted} sent=${summary.sent} failed=${summary.failed}`);

  if (staleTokens.length) {
    try {
      await adminClient
        .from("projectflow_device_tokens")
        .delete()
        .in("token", Array.from(new Set(staleTokens)));
    } catch (_cleanupErr) {
      // Non-fatal stale token cleanup
    }
  }
  return summary;
}

function base64ToUint8Array(b64: string): Uint8Array {
  const binary = atob(b64);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}

function uint8ArrayToBase64(bytes: Uint8Array): string {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, Math.min(i + chunk, bytes.length)));
  }
  return btoa(binary);
}

async function getDirectDriveAccessToken(): Promise<string | null> {
  const clientId = String(Deno.env.get("GOOGLE_DRIVE_CLIENT_ID") || "").trim();
  const clientSecret = String(Deno.env.get("GOOGLE_DRIVE_CLIENT_SECRET") || "").trim();
  const refreshToken = String(Deno.env.get("GOOGLE_DRIVE_REFRESH_TOKEN") || "").trim();
  if (!clientId || !clientSecret || !refreshToken) return null;

  if (cachedDriveAccessToken && cachedDriveAccessToken.expiresAt > Date.now() + 60_000) {
    return cachedDriveAccessToken.token;
  }
  const res = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      client_id: clientId,
      client_secret: clientSecret,
      refresh_token: refreshToken,
      grant_type: "refresh_token",
    }).toString(),
  });
  const data = (await res.json().catch(() => ({}))) as Record<string, unknown>;
  if (!res.ok || !data.access_token) {
    throw new Error("Token Google Drive OAuth2 gagal diperbarui.");
  }
  const expiresIn = Number(data.expires_in || 3500);
  cachedDriveAccessToken = {
    token: String(data.access_token),
    expiresAt: Date.now() + expiresIn * 1000,
  };
  return cachedDriveAccessToken.token;
}

async function callDirectGoogleDrive(
  accessToken: string,
  action: string,
  values: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const rootFolderId = String(Deno.env.get("GOOGLE_DRIVE_FOLDER_ID") || "").trim();
  if (action === "upload") {
    const file = (values.file || {}) as Record<string, unknown>;
    const name = String(file.name || "berkas");
    const mimeType = normalizeMime(file.mimeType || "application/octet-stream");
    const bytes = base64ToUint8Array(String(file.data || ""));
    const boundary = "pf_" + crypto.randomUUID().replace(/-/g, "");
    const meta: Record<string, unknown> = { name, mimeType };
    if (rootFolderId) meta.parents = [rootFolderId];
    const enc = new TextEncoder();
    const head = enc.encode(
      `--${boundary}\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n${JSON.stringify(meta)}\r\n--${boundary}\r\nContent-Type: ${mimeType}\r\n\r\n`,
    );
    const tail = enc.encode(`\r\n--${boundary}--`);
    const body = new Uint8Array(head.length + bytes.length + tail.length);
    body.set(head, 0);
    body.set(bytes, head.length);
    body.set(tail, head.length + bytes.length);

    const res = await fetch(
      "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,size,mimeType,name",
      {
        method: "POST",
        headers: {
          Authorization: "Bearer " + accessToken,
          "Content-Type": `multipart/related; boundary=${boundary}`,
        },
        body,
      },
    );
    const saved = (await res.json().catch(() => ({}))) as Record<string, unknown>;
    if (!res.ok || !saved.id) throw new Error("Upload langsung ke Google Drive gagal.");
    return {
      fileId: String(saved.id),
      sizeBytes: Number(saved.size || bytes.byteLength),
      mimeType: normalizeMime(saved.mimeType || mimeType),
      fileName: String(saved.name || name),
    };
  }

  if (action === "download") {
    const fileId = String(values.fileId || "");
    const cached = driveFileDownloadCache.get(fileId);
    if (cached && cached.expiresAt > Date.now()) return cached.payload;

    const [metaRes, mediaRes] = await Promise.all([
      fetch(`https://www.googleapis.com/drive/v3/files/${encodeURIComponent(fileId)}?fields=id,name,mimeType`, {
        headers: { Authorization: "Bearer " + accessToken },
      }),
      fetch(`https://www.googleapis.com/drive/v3/files/${encodeURIComponent(fileId)}?alt=media`, {
        headers: { Authorization: "Bearer " + accessToken },
      }),
    ]);
    if (!metaRes.ok || !mediaRes.ok) {
      throw new Error("Berkas tidak ditemukan di Google Drive.");
    }
    const meta = (await metaRes.json().catch(() => ({}))) as Record<string, unknown>;
    const buf = new Uint8Array(await mediaRes.arrayBuffer());
    const payload: Record<string, unknown> = {
      fileId: String(meta.id || fileId),
      fileName: String(meta.name || "Berkas"),
      mimeType: normalizeMime(meta.mimeType || mediaRes.headers.get("content-type") || "application/octet-stream"),
      data: uint8ArrayToBase64(buf),
    };
    if (buf.byteLength <= 4 * 1024 * 1024) {
      driveFileDownloadCache.set(fileId, { payload, expiresAt: Date.now() + 5 * 60 * 1000 });
    }
    return payload;
  }

  if (action === "delete") {
    const fileId = String(values.fileId || "");
    driveFileDownloadCache.delete(fileId);
    await fetch(`https://www.googleapis.com/drive/v3/files/${encodeURIComponent(fileId)}`, {
      method: "DELETE",
      headers: { Authorization: "Bearer " + accessToken },
    }).catch(() => undefined);
    return { deleted: true };
  }

  throw new Error("Aksi Google Drive tidak dikenal.");
}

async function callDriveBridge(action: string, values: Record<string, unknown>): Promise<Record<string, unknown>> {
  const directToken = await getDirectDriveAccessToken();
  if (directToken) {
    return callDirectGoogleDrive(directToken, action, values);
  }
  const endpoint = String(Deno.env.get("PROJECTFLOW_DRIVE_BRIDGE_URL") || "").trim();
  const secret = String(Deno.env.get("PROJECTFLOW_DRIVE_BRIDGE_SECRET") || "");
  if (!endpoint || !secret) throw new Error("Jembatan Google Drive belum dikonfigurasi.");
  const response = await fetch(endpoint, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ action, secret, ...values }),
    redirect: "follow",
  });
  const payload = await response.json().catch(() => ({})) as Record<string, unknown>;
  if (!response.ok || payload.error) throw new Error(String(payload.error || "Google Drive belum dapat memproses berkas."));
  return payload;
}

function encodedFileSize(value: unknown): number {
  const data = String(value || "");
  if (!data || data.length > 14 * 1024 * 1024 || !/^[A-Za-z0-9+/]+={0,2}$/.test(data)) return 0;
  const padding = data.endsWith("==") ? 2 : data.endsWith("=") ? 1 : 0;
  return Math.max(0, Math.floor(data.length * 3 / 4) - padding);
}

const ALLOWED_EVIDENCE_DOC_MIME_RE =
  /^(image\/(?!svg\+xml)[a-z0-9.+-]+|application\/(pdf|msword|rtf|zip|x-zip-compressed|x-rar-compressed|x-7z-compressed|json|xml|vnd\.[a-z0-9.+-]+)|text\/(plain|csv|rtf|xml))$/;

const EVIDENCE_EXT_MIME_MAP: Record<string, string> = {
  pdf: "application/pdf",
  doc: "application/msword",
  docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
  xls: "application/vnd.ms-excel",
  xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  ppt: "application/vnd.ms-powerpoint",
  pptx: "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  txt: "text/plain",
  csv: "text/csv",
  rtf: "application/rtf",
  odt: "application/vnd.oasis.opendocument.text",
  ods: "application/vnd.oasis.opendocument.spreadsheet",
  odp: "application/vnd.oasis.opendocument.presentation",
  zip: "application/zip",
  rar: "application/vnd.rar",
  "7z": "application/x-7z-compressed",
  json: "application/json",
  xml: "application/xml",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  png: "image/png",
  webp: "image/webp",
  gif: "image/gif",
  bmp: "image/bmp",
  heic: "image/heic",
  heif: "image/heif",
};

const COMPATIBLE_EVIDENCE_MIME_FAMILIES: string[][] = [
  ["text/csv", "text/plain", "application/vnd.ms-excel"],
  [
    "application/zip",
    "application/x-zip-compressed",
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation",
  ],
  ["application/vnd.rar", "application/x-rar-compressed"],
  ["application/rtf", "text/rtf"],
  ["application/xml", "text/xml"],
  ["image/jpeg", "image/jpg"],
];

function inferEvidenceMimeType(fileName: string, rawMime: unknown): string {
  const normalized = normalizeMime(rawMime);
  if (normalized && normalized !== "application/octet-stream") return normalized;
  const match = /\.([a-z0-9]+)$/i.exec(String(fileName || "").trim());
  if (match) {
    const ext = match[1].toLowerCase();
    if (EVIDENCE_EXT_MIME_MAP[ext]) return EVIDENCE_EXT_MIME_MAP[ext];
  }
  return normalized || "application/octet-stream";
}

function areCompatibleEvidenceMimes(recordedMime: unknown, driveMime: unknown): boolean {
  const a = normalizeMime(recordedMime);
  const b = normalizeMime(driveMime);
  if (!a || !b || a === b || a === "application/octet-stream" || b === "application/octet-stream") return true;
  return COMPATIBLE_EVIDENCE_MIME_FAMILIES.some((family) => family.includes(a) && family.includes(b));
}

async function uploadDriveEvidenceSet(
  admin: ReturnType<typeof createClient>,
  userId: string,
  scope: string,
  targetId: string,
  files: Array<Record<string, unknown>>,
  allowEmpty = false,
): Promise<{ files: Array<Record<string, unknown>>; uploaded: Array<Record<string, unknown>> }> {
  if (!files.length) {
    if (allowEmpty) return { files: [], uploaded: [] };
    throw new Error("Lampirkan 1 sampai 10 file bukti.");
  }
  if (files.length > 10) throw new Error("Lampirkan 1 sampai 10 file bukti.");
  const totalBytes = files.reduce((sum, file) => sum + encodedFileSize(file.data), 0);
  if (totalBytes <= 0 || totalBytes > 25 * 1024 * 1024 || files.some((file) => encodedFileSize(file.data) <= 0 || encodedFileSize(file.data) > 10 * 1024 * 1024)) {
    throw new Error("Jumlah ukuran bukti maksimal 25 MB dan setiap file maksimal 10 MB.");
  }
  const category = scope === "task-progress" || scope === "postpone-evidence" || scope === "project-document" ? "task-progress" : scope === "job-order" ? "job-order" : "field-form";
  const prepared = files.map((file) => {
    const maxNameLength = scope === "project-document" ? 180 : scope === "job-order" ? 255 : 200;
    const name = String(file.name || file.fileName || "bukti").slice(0, maxNameLength);
    const mimeType = inferEvidenceMimeType(name, file.mimeType);
    if (category === "field-form" && !["image/jpeg", "image/png", "image/webp", "image/gif"].includes(mimeType)) {
      throw new Error("Lampiran Form Lapangan harus berupa foto JPG, PNG, WEBP, atau GIF.");
    }
    if (category !== "field-form" && !ALLOWED_EVIDENCE_DOC_MIME_RE.test(mimeType)) {
      throw new Error("Format berkas bukti tidak didukung. Gunakan foto, PDF, Word, Excel, PowerPoint, TXT, CSV, atau ZIP/RAR.");
    }
    return { source: file, name, mimeType };
  });
  type UploadResult = {
    uploaded: Record<string, unknown>;
    record: Record<string, unknown>;
    metadata: Record<string, unknown>;
  };
  const completed: UploadResult[] = [];
  try {
    // Keep four Drive uploads active without waiting for fixed-size waves. Preserve
    // input order for the metadata returned to forms and progress histories.
    const results: Array<UploadResult | null> = new Array(prepared.length).fill(null);
    let nextIndex = 0;
    let hasUploadError = false;
    let firstUploadError: unknown;
    const uploadWorker = async () => {
      while (!hasUploadError) {
        const index = nextIndex++;
        if (index >= prepared.length) return;
        const { source, name, mimeType } = prepared[index];
        try {
          const saved = await callDriveBridge("upload", {
            category,
            targetId,
            file: { name, mimeType, data: String(source.data || "") },
          });
          const driveFileId = String(saved.fileId || "");
          const sizeBytes = Number(saved.sizeBytes || 0);
          if (!/^[A-Za-z0-9_-]{15,200}$/.test(driveFileId) || sizeBytes <= 0 || sizeBytes > 10 * 1024 * 1024) {
            if (/^[A-Za-z0-9_-]{15,200}$/.test(driveFileId)) await callDriveBridge("delete", { fileId: driveFileId }).catch(() => ({}));
            throw new Error("Google Drive mengembalikan metadata file yang tidak valid.");
          }
          const fileId = "drive:" + driveFileId;
          const record: Record<string, unknown> = {
            drive_file_id: fileId,
            auth_user_id: userId,
            scope,
            target_id: targetId,
            file_name: name,
            mime_type: mimeType,
            size_bytes: sizeBytes,
            expires_at: new Date(Date.now() + 30 * 60 * 1000).toISOString(),
          };
          const metadata: Record<string, unknown> = {
            fileId,
            fileName: name,
            mimeType,
            fileUrl: "",
            previewUrl: "",
            caption: String(source.caption || ""),
          };
          if (source.photoDate !== undefined) metadata.photoDate = String(source.photoDate || "");
          if (source.memberIndex !== undefined) metadata.memberIndex = source.memberIndex;
          results[index] = { uploaded: { driveFileId, fileId }, record, metadata };
        } catch (error) {
          if (!hasUploadError) {
            hasUploadError = true;
            firstUploadError = error;
          }
          return;
        }
      }
    };
    await Promise.all(Array.from({ length: Math.min(4, prepared.length) }, () => uploadWorker()));
    results.forEach((item) => { if (item) completed.push(item); });
    if (hasUploadError) throw firstUploadError;
    const { error: stageError } = await admin.from("projectflow_drive_evidence_staging").insert(completed.map((item) => item.record));
    if (stageError) throw new Error("Metadata bukti Drive tidak dapat dicatat dengan aman.");
    return { files: completed.map((item) => item.metadata), uploaded: completed.map((item) => item.uploaded) };
  } catch (error) {
    await cleanupDriveEvidenceUploads(admin, completed.map((item) => item.uploaded));
    throw error;
  }
}

async function uploadDriveFieldFormIdentityData(
  admin: ReturnType<typeof createClient>,
  userId: string,
  batchId: string,
  team: Array<Record<string, unknown>>,
): Promise<{ fileId: string; uploaded: Record<string, unknown> }> {
  if (!/^[0-9a-f-]{36}$/i.test(batchId) || team.length < 2 || team.length > 10) {
    throw new Error("Data anggota Surat Izin Kerja tidak valid.");
  }
  const cleanTeam = team.map((person, index) => {
    const name = String(person.name || "").trim();
    const nik = String(person.nik || "").trim();
    const phone = String(person.phone || "").trim();
    const role = String(person.role || "").trim();
    if (!name || name.length > 160 || !/^\d{16}$/.test(nik) || !phone || phone.length > 30 || !role || role.length > 120 ||
        (index === 0 && !role.toLowerCase().includes("koordinator"))) {
      throw new Error("Lengkapi nama, NIK 16 digit, telepon, dan fungsi tim. Anggota pertama harus koordinator.");
    }
    return { name, nik, phone, role };
  });
  const payloadBytes = new TextEncoder().encode(JSON.stringify({ team: cleanTeam }));
  let payloadBinary = "";
  payloadBytes.forEach((value) => { payloadBinary += String.fromCharCode(value); });
  const payload = btoa(payloadBinary);
  const fileName = "sik-team.json";
  const saved = await callDriveBridge("upload", {
    category: "field-form",
    targetId: batchId,
    file: { name: fileName, mimeType: "application/json", data: payload },
  });
  const driveId = String(saved.fileId || "");
  const sizeBytes = Number(saved.sizeBytes || 0);
  if (!/^[A-Za-z0-9_-]{15,200}$/.test(driveId) || sizeBytes <= 0 || sizeBytes > 256 * 1024) {
    if (/^[A-Za-z0-9_-]{15,200}$/.test(driveId)) await callDriveBridge("delete", { fileId: driveId }).catch(() => ({}));
    throw new Error("Berkas identitas tim di Drive tidak valid atau terlalu besar.");
  }
  const stagedId = "drive:" + driveId;
  const { error } = await admin.from("projectflow_drive_evidence_staging").insert({
    drive_file_id: stagedId,
    auth_user_id: userId,
    scope: "field-form",
    target_id: batchId,
    file_name: fileName,
    mime_type: "application/json",
    size_bytes: sizeBytes,
    expires_at: new Date(Date.now() + 30 * 60 * 1000).toISOString(),
  });
  if (error) {
    await callDriveBridge("delete", { fileId: driveId }).catch(() => ({}));
    throw new Error("Metadata identitas tim tidak dapat dicatat dengan aman.");
  }
  return { fileId: stagedId, uploaded: { driveFileId: driveId, fileId: stagedId } };
}

const sikJsonCache = new Map<string, { value: Record<string, unknown>; expiresAt: number }>();

async function downloadDriveJson(fileId: string): Promise<Record<string, unknown>> {
  const cached = sikJsonCache.get(fileId);
  if (cached && cached.expiresAt > Date.now()) return cached.value;
  const driveId = fileId.startsWith("drive:") ? fileId.slice("drive:".length) : "";
  if (!/^[A-Za-z0-9_-]{15,200}$/.test(driveId)) throw new Error("ID data identitas Drive tidak valid.");
  const file = await callDriveBridge("download", { fileId: driveId });
  if (String(file.fileId || "") !== driveId || String(file.mimeType || "").toLowerCase().split(";")[0] !== "application/json" || !file.data) {
    throw new Error("Data identitas tidak ditemukan di Google Drive.");
  }
  const encoded = String(file.data);
  if (encoded.length > 350 * 1024 || !/^[A-Za-z0-9+/]+={0,2}$/.test(encoded)) throw new Error("Ukuran data identitas tidak valid.");
  const bytes = Uint8Array.from(atob(encoded), (character) => character.charCodeAt(0));
  const payload = JSON.parse(new TextDecoder().decode(bytes)) as Record<string, unknown>;
  if (!Array.isArray(payload.team)) throw new Error("Format data tim di Google Drive tidak valid.");
  const team = (payload.team as Array<Record<string, unknown>>).map((person) => {
    const value = person && typeof person === "object" ? person : {};
    const phone = value.phone || value.phoneNumber || value.mobilePhone || value.mobile || value.noHp || value.noHP || value.telephone || value.telp || "";
    return Object.assign({}, value, { phone: String(phone).trim() });
  });
  const result = Object.assign({}, payload, { team });
  sikJsonCache.set(fileId, { value: result, expiresAt: Date.now() + 5 * 60 * 1000 });
  return result;
}

async function cleanupDriveEvidenceUploads(
  admin: ReturnType<typeof createClient>,
  uploaded: Array<Record<string, unknown>>,
): Promise<void> {
  await Promise.all(uploaded.map(async (item) => {
    await callDriveBridge("delete", { fileId: item.driveFileId }).catch(() => ({}));
    await admin.from("projectflow_drive_evidence_staging").delete().eq("drive_file_id", item.fileId);
  }));
}

// Older Apps Script rows store bare Drive IDs; callers allow those only after an access-checked evidence lookup.
function driveEvidenceId(fileId: string, allowLegacyId = false): string {
  const driveId = fileId.startsWith("drive:")
    ? fileId.slice("drive:".length)
    : allowLegacyId && !fileId.startsWith("storage:") ? fileId : "";
  if (!/^[A-Za-z0-9_-]{15,200}$/.test(driveId)) throw new Error("ID bukti Drive tidak valid.");
  return driveId;
}

async function downloadDriveEvidenceById(
  driveId: string,
  fallbackMime = "",
  fallbackName = "",
): Promise<Record<string, unknown>> {
  if (!/^[A-Za-z0-9_-]{15,200}$/.test(driveId)) throw new Error("ID bukti Drive tidak valid.");
  const file = await callDriveBridge("download", { fileId: driveId });
  if (String(file.fileId || "") !== driveId || !file.data) {
    throw new Error("Berkas bukti tidak dapat diambil dari Google Drive.");
  }
  const fileName = String(file.fileName || fallbackName || "Berkas bukti");
  const rawDriveMime = normalizeMime(file.mimeType || "");
  const resolvedMime = (rawDriveMime && rawDriveMime !== "application/octet-stream")
    ? rawDriveMime
    : inferEvidenceMimeType(fileName, fallbackMime);
  if (!ALLOWED_EVIDENCE_DOC_MIME_RE.test(resolvedMime)) {
    throw new Error("Jenis berkas Drive tidak didukung untuk preview.");
  }
  return {
    dataUrl: "data:" + resolvedMime + ";base64," + String(file.data),
    fileUrl: "data:" + resolvedMime + ";base64," + String(file.data),
    mimeType: resolvedMime,
    fileName,
  };
}

async function downloadDriveEvidence(fileId: string): Promise<Record<string, unknown>> {
  return downloadDriveEvidenceById(driveEvidenceId(fileId));
}

function xmlEscape(value: unknown): string {
  return String(value ?? "").replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, "")
    .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;").replace(/'/g, "&apos;");
}

function wordParagraph(value: unknown, bold = false, align = "left"): string {
  const text = xmlEscape(value).replace(/\r\n?/g, "\n");
  const paragraphs = text.split("\n").map((line) =>
    `<w:p><w:pPr><w:jc w:val="${align}"/><w:spacing w:after="100"/></w:pPr><w:r><w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial"/><w:sz w:val="20"/>${bold ? "<w:b/>" : ""}</w:rPr><w:t xml:space="preserve">${line || " "}</w:t></w:r></w:p>`
  );
  return paragraphs.join("");
}

function wordCell(value: unknown, width: number, fill = "FFFFFF", align = "left", bold = false, fontSize = 16): string {
  const lines = String(value ?? "").split(/\r?\n/).map((line) => {
    const run = `<w:rPr><w:rFonts w:ascii="Arial" w:hAnsi="Arial"/><w:sz w:val="${fontSize}"/>${bold ? "<w:b/>" : ""}</w:rPr>`;
    return `<w:p><w:pPr><w:jc w:val="${align}"/><w:spacing w:after="0" w:before="0"/></w:pPr><w:r>${run}<w:t xml:space="preserve">${xmlEscape(line)}</w:t></w:r></w:p>`;
  }).join("");
  const borders = "<w:tcBorders><w:top w:val=\"single\" w:sz=\"4\" w:color=\"B9DCE3\"/><w:left w:val=\"single\" w:sz=\"4\" w:color=\"B9DCE3\"/><w:bottom w:val=\"single\" w:sz=\"4\" w:color=\"B9DCE3\"/><w:right w:val=\"single\" w:sz=\"4\" w:color=\"B9DCE3\"/></w:tcBorders>";
  return `<w:tc><w:tcPr><w:tcW w:w="${Math.max(80, Math.round(width))}" w:type="dxa"/><w:shd w:val="clear" w:color="auto" w:fill="${fill}"/>${borders}<w:vAlign w:val="center"/></w:tcPr>${lines}</w:tc>`;
}

function crc32(bytes: Uint8Array): number {
  let crc = 0xffffffff;
  for (const value of bytes) {
    crc ^= value;
    for (let bit = 0; bit < 8; bit++) crc = (crc >>> 1) ^ (0xedb88320 & -(crc & 1));
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function concatBytes(parts: Uint8Array[]): Uint8Array {
  const size = parts.reduce((sum, part) => sum + part.length, 0);
  const result = new Uint8Array(size);
  let offset = 0;
  for (const part of parts) { result.set(part, offset); offset += part.length; }
  return result;
}

function docxBase64(documentXml: string): string {
  const encoder = new TextEncoder();
  const files = [
    { name: "[Content_Types].xml", data: encoder.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>') },
    { name: "_rels/.rels", data: encoder.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>') },
    { name: "word/document.xml", data: encoder.encode(documentXml) },
  ];
  const localParts: Uint8Array[] = [];
  const centralParts: Uint8Array[] = [];
  let offset = 0;
  const viewBuffer = (length: number, fill: (view: DataView) => void) => {
    const buffer = new ArrayBuffer(length); fill(new DataView(buffer)); return new Uint8Array(buffer);
  };
  for (const file of files) {
    const name = encoder.encode(file.name); const checksum = crc32(file.data);
    const localHeader = viewBuffer(30, (v) => {
      v.setUint32(0, 0x04034b50, true); v.setUint16(4, 20, true); v.setUint16(6, 0, true); v.setUint16(8, 0, true);
      v.setUint16(10, 0, true); v.setUint16(12, 0, true); v.setUint32(14, checksum, true);
      v.setUint32(18, file.data.length, true); v.setUint32(22, file.data.length, true); v.setUint16(26, name.length, true); v.setUint16(28, 0, true);
    });
    localParts.push(localHeader, name, file.data);
    const centralHeader = viewBuffer(46, (v) => {
      v.setUint32(0, 0x02014b50, true); v.setUint16(4, 20, true); v.setUint16(6, 20, true); v.setUint16(8, 0, true);
      v.setUint16(10, 0, true); v.setUint16(12, 0, true); v.setUint32(16, checksum, true);
      v.setUint32(20, file.data.length, true); v.setUint32(24, file.data.length, true); v.setUint16(28, name.length, true);
      v.setUint16(30, 0, true); v.setUint16(32, 0, true); v.setUint16(34, 0, true); v.setUint16(36, 0, true);
      v.setUint32(38, 0, true); v.setUint32(42, offset, true);
    });
    centralParts.push(centralHeader, name);
    offset += localHeader.length + name.length + file.data.length;
  }
  const central = concatBytes(centralParts);
  const end = viewBuffer(22, (v) => {
    v.setUint32(0, 0x06054b50, true); v.setUint16(4, 0, true); v.setUint16(6, 0, true);
    v.setUint16(8, files.length, true); v.setUint16(10, files.length, true);
    v.setUint32(12, central.length, true); v.setUint32(16, offset, true); v.setUint16(20, 0, true);
  });
  const zip = concatBytes([...localParts, central, end]);
  let binary = "";
  const chunkSize = 0x8000;
  for (let start = 0; start < zip.length; start += chunkSize) {
    binary += String.fromCharCode(...zip.subarray(start, Math.min(start + chunkSize, zip.length)));
  }
  return btoa(binary);
}

function makeWeeklyReportDocx(report: Record<string, unknown>): string {
  const paragraphs: string[] = [
    wordParagraph("PROJECTFLOW  /  OPERATIONS REPORT", true),
    wordParagraph("LAPORAN MINGGUAN", true),
    wordParagraph(report.projectName || "Project", true),
    wordParagraph(`Periode: ${report.reportWeekStart || "—"} s.d. ${report.reportWeekEnd || "—"}  |  Status: ${report.status === "submitted" ? "Terkirim" : "Draft"}`),
    wordParagraph(`PIC: ${report.reporterName || "—"}  |  Project Manager: ${report.projectManagerSnapshot || "—"}  |  Supervisor: ${report.projectSupervisorSnapshot || "—"}`),
    wordParagraph(`Status proyek: ${report.projectStatusSnapshot || "—"}  |  Progres: ${Number(report.projectProgressSnapshot || 0)}%  |  Timeline: ${report.projectStartDateSnapshot || "—"} s.d. ${report.projectEndDateSnapshot || "—"}`),
    wordParagraph("PEKERJAAN MINGGU INI", true), wordParagraph(report.completedThisWeek || "Belum diisi"),
    wordParagraph("SNAPSHOT TASK DAN SUBTASK", true),
  ];
  const workItems = Array.isArray(report.workItems) ? report.workItems as Array<Record<string, unknown>> : [];
  for (const item of workItems) {
    const label = item.targetType === "subtask" ? "Subtask" : "Task";
    const weight = item.targetType === "subtask" ? ` | Bobot: ${Number(item.weight || 1)}` : "";
    paragraphs.push(wordParagraph(`${label}: ${item.title || "Pekerjaan"}${item.parentTitle ? " (Task: " + item.parentTitle + ")" : ""} | PIC: ${item.assignee || "—"} | Progres: ${Number(item.progress || 0)}% | Status: ${item.status || "—"}${weight} | Jadwal: ${item.startDate || "—"} s.d. ${item.dueDate || "—"}`));
  }
  if (!workItems.length) paragraphs.push(wordParagraph("Tidak ada task/subtask pada snapshot."));
  paragraphs.push(wordParagraph("KENDALA DAN DAMPAK", true), wordParagraph(report.blockers || "Tidak ada kendala yang dicatat."));
  paragraphs.push(wordParagraph("HAL YANG PERLU DIEVALUASI ATAU DIPUTUSKAN", true), wordParagraph(report.evaluationNeeds || "Tidak ada."));
  paragraphs.push(wordParagraph("PERUBAHAN SKEMA, PIC, DAN TROUBLESHOOTING", true), wordParagraph(report.changesAndTroubleshooting || "Tidak ada perubahan atau troubleshooting yang dicatat."));
  paragraphs.push(wordParagraph("RENCANA MINGGU DEPAN", true), wordParagraph(report.nextWeekPlan || "Belum diisi"));
  const xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' + paragraphs.join("") + '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="850" w:right="900" w:bottom="850" w:left="900"/></w:sectPr></w:body></w:document>';
  return docxBase64(xml);
}

function makeTimelineDocx(payload: Record<string, unknown>): string {
  const groups = Array.isArray(payload.groups) ? payload.groups as Array<Record<string, unknown>> : [];
  if (!groups.length || groups.length > 180) throw new Error("Data timeline tidak valid atau terlalu panjang untuk DOCX.");
  const paragraphs = [wordParagraph(payload.title || "Timeline Proyek", true, "center"),
    wordParagraph(`${payload.projectPeriod || "—"} | Dicetak ${payload.printedAt || ""}`),
    wordParagraph("Rentang pekerjaan: cyan muda · progres hingga update terakhir: cyan")];
  const allRows: string[] = [];
  for (let groupIndex = 0; groupIndex < groups.length; groupIndex++) {
    const group = groups[groupIndex];
    const days = Array.isArray(group.days) ? group.days as string[] : [];
    const rows = Array.isArray(group.rows) ? group.rows as Array<Record<string, unknown>> : [];
    if (days.length > 31 || rows.length > 4000) throw new Error("Bagian timeline tidak valid untuk DOCX.");
    if (groupIndex) paragraphs.push('<w:p><w:pPr><w:pageBreakBefore/></w:pPr><w:r><w:t></w:t></w:r></w:p>');
    paragraphs.push(wordParagraph(group.label || "Timeline", true));
    const baseWidths = [4800, 1100, 1100, 800]; const scheduleWidth = Math.max(1000, 22811 - baseWidths.reduce((a,b)=>a+b,0));
    const dayWidth = days.length ? Math.max(80, Math.floor(scheduleWidth / days.length)) : scheduleWidth;
    const widths = baseWidths.concat(days.length ? days.map(() => dayWidth) : [scheduleWidth]);
    const headers = [wordCell("Uraian Pekerjaan",baseWidths[0],"D9F0F4","center",true,16),wordCell("Start Date",baseWidths[1],"D9F0F4","center",true,14),wordCell("Due Date",baseWidths[2],"D9F0F4","center",true,14),wordCell("Progress",baseWidths[3],"D9F0F4","center",true,14)];
    if (days.length) days.forEach((date,index)=>headers.push(wordCell(String(date).slice(8,10),widths[index+4],"D9F0F4","center",true,11)));
    else headers.push(wordCell("Timeline",scheduleWidth,"D9F0F4","center",true,14));
    allRows.push('<w:tr><w:trPr><w:tblHeader/><w:trHeight w:val="440" w:hRule="atLeast"/></w:trPr>'+headers.join("")+'</w:tr>');
    for (const row of rows) {
      const kind = ["project","task","subtask"].includes(String(row.kind)) ? String(row.kind) : "task";
      const fill = kind === "project" ? "EFF8FA" : (kind === "subtask" ? "F8FBFC" : "FFFFFF");
      const label = `${row.title || "Pekerjaan"}\n${row.ownerLabel || "PIC"}: ${row.owner || "—"}${kind === "subtask" ? "\nBobot relatif: " + Number(row.weight || 1) : ""}`;
      const cells = [wordCell(label,baseWidths[0],fill,"left",kind==="project",14),wordCell(row.startDate||"—",baseWidths[1],fill,"center",false,13),wordCell(row.dueDate||"—",baseWidths[2],fill,"center",false,13),wordCell(Math.round(Number(row.progress||0))+"%",baseWidths[3],fill,"center",true,14)];
      if (days.length) days.forEach((date,index)=>{ const planned=!!row.startDate&&!!row.dueDate&&date>=String(row.startDate)&&date<=String(row.dueDate); const progressed=planned&&!!row.progressMarker&&date<=String(row.progressMarker); const color=progressed?"0891B2":(planned?"DFF4F7":"FFFFFF"); cells.push(wordCell(row.lastUpdateLabel&&date===row.progressMarker?"●":"",widths[index+4],color,"center",true,8)); });
      else cells.push(wordCell("—",scheduleWidth,fill,"center",false,13));
      allRows.push('<w:tr><w:trPr><w:trHeight w:val="500" w:hRule="atLeast"/></w:trPr>'+cells.join("")+'</w:tr>');
    }
    const borders='<w:tblBorders><w:top w:val="single" w:sz="6" w:color="8BCBD6"/><w:left w:val="single" w:sz="4" w:color="B9DCE3"/><w:bottom w:val="single" w:sz="4" w:color="B9DCE3"/><w:right w:val="single" w:sz="4" w:color="B9DCE3"/><w:insideH w:val="single" w:sz="4" w:color="B9DCE3"/><w:insideV w:val="single" w:sz="4" w:color="B9DCE3"/></w:tblBorders>';
    const grid='<w:tblGrid>'+widths.map((width)=>'<w:gridCol w:w="'+width+'"/>').join("")+'</w:tblGrid>';
    paragraphs.push('<w:tbl><w:tblPr><w:tblW w:w="0" w:type="auto"/><w:tblLayout w:type="fixed"/>'+borders+'</w:tblPr>'+grid+allRows.splice(0).join("")+'</w:tbl>');
  }
  const xml='<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>'+paragraphs.join("")+'<w:sectPr><w:pgSz w:w="23811" w:h="16838" w:orient="landscape"/><w:pgMar w:top="510" w:right="510" w:bottom="510" w:left="510"/></w:sectPr></w:body></w:document>';
  return docxBase64(xml);
}

const MONITOR_SITE_URL = "https://projectflow.aptek.workers.dev";

function getEmailProviderConfig(): { configured: boolean; provider: "resend" | "smtp" | "none" } {
  const resendKey = String(Deno.env.get("RESEND_API_KEY") || "").trim();
  if (resendKey) return { configured: true, provider: "resend" };
  const smtpUser = String(Deno.env.get("SMTP_USER") || "").trim();
  const smtpPass = String(Deno.env.get("SMTP_PASS") || "").trim();
  if (smtpUser && smtpPass) return { configured: true, provider: "smtp" };
  return { configured: false, provider: "none" };
}

function escapeHtmlBasic(value: unknown): string {
  return String(value ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");
}

async function checkCloudflareSiteHealth(provided?: Record<string, unknown>): Promise<Record<string, unknown>> {
  if (provided && typeof provided === "object" && "ok" in provided) {
    return provided;
  }
  const url = MONITOR_SITE_URL + "/manifest.webmanifest";
  const started = Date.now();
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 8000);
  try {
    const res = await fetch(url, {
      method: "GET",
      signal: controller.signal,
      headers: { "User-Agent": "ProjectFlow-HealthMonitor/1.0" },
    });
    const hasNoSniff = (res.headers.get("x-content-type-options") || "").toLowerCase() === "nosniff";
    const hasFrame = Boolean(res.headers.get("x-frame-options"));
    return {
      ok: res.ok,
      status: res.status,
      latencyMs: Date.now() - started,
      securityHeadersOk: hasNoSniff && hasFrame,
      url,
    };
  } catch (err) {
    return {
      ok: false,
      status: 0,
      latencyMs: Date.now() - started,
      securityHeadersOk: false,
      url,
      error: err instanceof Error ? err.message : String(err),
    };
  } finally {
    clearTimeout(timer);
  }
}

async function sendHealthEmail(
  to: string,
  subject: string,
  html: string,
  text: string,
): Promise<{ configured: boolean; sent: boolean; provider: string; error?: string }> {
  const recipient = String(to || "").trim();
  if (!recipient) {
    return { configured: false, sent: false, provider: "none", error: "Alamat email penerima belum diatur." };
  }
  const resendKey = String(Deno.env.get("RESEND_API_KEY") || "").trim();
  if (resendKey) {
    const from = String(Deno.env.get("HEALTH_EMAIL_FROM") || "ProjectFlow Monitor <onboarding@resend.dev>").trim();
    try {
      const res = await fetch("https://api.resend.com/emails", {
        method: "POST",
        headers: {
          Authorization: "Bearer " + resendKey,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({ from, to: [recipient], subject, html, text }),
      });
      if (!res.ok) {
        const bodyText = await res.text().catch(() => "");
        return { configured: true, sent: false, provider: "resend", error: `Resend HTTP ${res.status}: ${bodyText.slice(0, 180)}` };
      }
      return { configured: true, sent: true, provider: "resend" };
    } catch (err) {
      return { configured: true, sent: false, provider: "resend", error: err instanceof Error ? err.message : String(err) };
    }
  }

  const smtpUser = String(Deno.env.get("SMTP_USER") || "").trim();
  const smtpPass = String(Deno.env.get("SMTP_PASS") || "").trim();
  if (smtpUser && smtpPass) {
    const host = String(Deno.env.get("SMTP_HOST") || "smtp.gmail.com").trim();
    const port = Number(Deno.env.get("SMTP_PORT") || 465);
    const from = String(Deno.env.get("HEALTH_EMAIL_FROM") || `ProjectFlow Monitor <${smtpUser}>`).trim();
    try {
      const mod = await import("npm:nodemailer@6.9.16");
      const nodemailer = (mod.default || mod) as {
        createTransport: (opts: Record<string, unknown>) => {
          sendMail: (msg: Record<string, unknown>) => Promise<unknown>;
        };
      };
      const transporter = nodemailer.createTransport({
        host,
        port,
        secure: port === 465,
        auth: { user: smtpUser, pass: smtpPass },
      });
      await transporter.sendMail({ from, to: recipient, subject, html, text });
      return { configured: true, sent: true, provider: "smtp" };
    } catch (err) {
      return { configured: true, sent: false, provider: "smtp", error: err instanceof Error ? err.message : String(err) };
    }
  }

  return {
    configured: false,
    sent: false,
    provider: "none",
    error: "Kredensial email (SMTP_USER+SMTP_PASS atau RESEND_API_KEY) belum dipasang.",
  };
}

function buildHealthEmailContent(report: Record<string, unknown>): { subject: string; html: string; text: string } {
  const status = String(report.status || "healthy");
  const statusLabel = status === "critical" ? "KRITIS" : status === "warning" ? "PERINGATAN" : "SEHAT";
  const statusColor = status === "critical" ? "#dc2626" : status === "warning" ? "#d97706" : "#059669";
  const dbPretty = String(report.dbPretty || "—");
  const dbPercent = Number(report.dbPercent || 0);
  const storagePretty = String(report.storagePretty || "0 bytes");
  const activeUsers = Number(report.activeUsers || 0);
  const rlsDisabled = Number(report.rlsDisabledTables || 0);
  const cf = (report.cloudflare || {}) as Record<string, unknown>;
  const cfOk = cf.ok !== false;
  const cfHeadersOk = cf.securityHeadersOk !== false;
  const cfLatency = Number(cf.latencyMs || 0);
  const topTables = Array.isArray(report.topTables) ? report.topTables as Array<Record<string, unknown>> : [];
  const checkedAtWib = new Date(String(report.checkedAt || new Date().toISOString()))
    .toLocaleString("id-ID", { timeZone: "Asia/Jakarta", dateStyle: "full", timeStyle: "short" }) + " WIB";

  const subject = `[ProjectFlow · ${statusLabel}] Laporan Kesehatan Supabase & Cloudflare (${dbPretty} / ${dbPercent}%)`;
  const rowsHtml = topTables.map((t) =>
    `<tr><td style="padding:6px 10px;border-bottom:1px solid #e2e8f0;font-family:monospace;font-size:12px;">${escapeHtmlBasic(t.name)}</td><td style="padding:6px 10px;border-bottom:1px solid #e2e8f0;text-align:right;font-size:12px;">${escapeHtmlBasic(t.size)}</td></tr>`
  ).join("");
  const html = `
  <div style="font-family:Arial,sans-serif;max-width:620px;margin:0 auto;border:1px solid #cbd5e1;border-radius:12px;overflow:hidden;background:#ffffff;color:#0f172a;">
    <div style="background:#071229;color:#ffffff;padding:18px 22px;">
      <div style="font-size:12px;letter-spacing:1.2px;color:#38bdf8;font-weight:700;">PROJECTFLOW · SISTEM MONITORING OTOMATIS</div>
      <h2 style="margin:6px 0 0;font-size:20px;">Status Sistem: <span style="color:${statusColor};background:#ffffff;padding:2px 10px;border-radius:999px;font-size:13px;vertical-align:middle;">${statusLabel}</span></h2>
      <div style="font-size:12px;color:#cbd5e1;margin-top:6px;">Diperiksa: ${escapeHtmlBasic(checkedAtWib)}</div>
    </div>
    <div style="padding:20px 22px;">
      <p style="margin:0 0 14px;font-size:14px;">${escapeHtmlBasic(report.summary || "")}</p>
      <table style="width:100%;border-collapse:collapse;margin-bottom:16px;font-size:13px;">
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;width:44%;">Database Supabase</td><td style="padding:8px;border:1px solid #e2e8f0;"><strong>${escapeHtmlBasic(dbPretty)}</strong> / 500 MB (${dbPercent}%)</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">Anti-Suspend Keep-Alive</td><td style="padding:8px;border:1px solid #e2e8f0;color:#059669;font-weight:700;">Aktif (ping harian 07:30 WIB)</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">Supabase Storage</td><td style="padding:8px;border:1px solid #e2e8f0;">${escapeHtmlBasic(storagePretty)} (${Number(report.storageFiles || 0)} file)</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">Keamanan RLS Tabel</td><td style="padding:8px;border:1px solid #e2e8f0;color:${rlsDisabled === 0 ? "#059669" : "#dc2626"};font-weight:700;">${rlsDisabled === 0 ? "Semua tabel terlindungi (0 terbuka)" : `${rlsDisabled} tabel belum aktif RLS!`}</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">Cloudflare Website</td><td style="padding:8px;border:1px solid #e2e8f0;color:${cfOk ? "#059669" : "#dc2626"};">${cfOk ? `Online (HTTP ${Number(cf.status || 200)}, ${cfLatency} ms)` : `Gangguan (${escapeHtmlBasic(cf.error || cf.status || "error")})`}</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">Header Keamanan CF</td><td style="padding:8px;border:1px solid #e2e8f0;">${cfHeadersOk ? "Aktif (nosniff + frame-options)" : "Perlu dicek"}</td></tr>
        <tr><td style="padding:8px;border:1px solid #e2e8f0;background:#f8fafc;font-weight:700;">User Aktif</td><td style="padding:8px;border:1px solid #e2e8f0;">${activeUsers} akun aktif</td></tr>
      </table>
      ${rowsHtml ? `<h4 style="margin:14px 0 6px;font-size:13px;">Tabel Terbesar di Supabase</h4><table style="width:100%;border-collapse:collapse;border:1px solid #e2e8f0;">${rowsHtml}</table>` : ""}
      <p style="margin:18px 0 0;font-size:12px;color:#64748b;">Laporan ini dikirim otomatis oleh monitoring ProjectFlow (<a href="${MONITOR_SITE_URL}" style="color:#0284c7;">buka aplikasi</a>).</p>
    </div>
  </div>`;
  const text = [
    `[ProjectFlow · ${statusLabel}] Laporan Kesehatan Sistem`,
    `Waktu: ${checkedAtWib}`,
    String(report.summary || ""),
    `Database: ${dbPretty} / 500 MB (${dbPercent}%)`,
    `Storage: ${storagePretty} (${Number(report.storageFiles || 0)} file)`,
    `RLS terbuka: ${rlsDisabled}`,
    `Cloudflare: ${cfOk ? `OK (${cfLatency} ms)` : "DOWN"} · Security Headers: ${cfHeadersOk ? "OK" : "Kurang"}`,
    `User aktif: ${activeUsers}`,
    `URL: ${MONITOR_SITE_URL}`,
  ].join("\n");
  return { subject, html, text };
}

Deno.serve(async (request: Request) => {
  const origin = request.headers.get("origin");
  const headers = cors(origin);
  if (request.method === "OPTIONS") return new Response(null, { status: 204, headers });
  if (request.method !== "POST") return respond({ error: "Metode tidak didukung." }, 405, headers);
  if (origin && !allowedOrigins.has(origin)) return respond({ error: "Origin tidak diizinkan." }, 403, headers);

  const projectUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || Deno.env.get("SUPABASE_PUBLISHABLE_KEY") || defaultSupabaseKey("SUPABASE_PUBLISHABLE_KEYS");
  if (!projectUrl || !anonKey) return respond({ error: "Konfigurasi API belum lengkap." }, 500, headers);

  try {
    const body = await request.json();
    const method = String(body?.method || "");

    // Server-to-server scheduled cron endpoint (Cloudflare Worker Cron -> Supabase Edge Function)
    if (method === "cronSystemHealthCheck") {
      const expectedSecret = String(Deno.env.get("HEALTH_CRON_SECRET") || "").trim();
      const providedSecret = String(request.headers.get("x-cron-secret") || "").trim();
      if (!expectedSecret || providedSecret !== expectedSecret) {
        return respond({ error: "Akses cron tidak diizinkan." }, 401, headers);
      }
      const secretKey = defaultSupabaseSecretKey();
      if (!secretKey) return respond({ error: "Kunci server Supabase belum tersedia." }, 500, headers);
      const adminClient = createClient(projectUrl, secretKey, {
        auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      });
      const cfCheck = await checkCloudflareSiteHealth(
        body?.cloudflare && typeof body.cloudflare === "object" ? body.cloudflare as Record<string, unknown> : undefined,
      );
      const { data: reportRaw, error: reportError } = await adminClient.rpc("projectflow_collect_system_health", {
        p_trigger_source: "cron",
        p_cloudflare: cfCheck,
      });
      if (reportError) return respond({ error: errorMessage(reportError) }, 500, headers);
      const report = (reportRaw || {}) as Record<string, unknown>;
      const status = String(report.status || "healthy");
      const frequency = String(Deno.env.get("HEALTH_REPORT_FREQUENCY") || "weekly").toLowerCase();
      const reportUsername = String(Deno.env.get("HEALTH_REPORT_USERNAME") || "dedikotets").trim();
      const reportEmail = String(Deno.env.get("HEALTH_REPORT_EMAIL") || "kotetsmang@gmail.com").trim();
      const jakartaDay = new Date(Date.now() + 7 * 3600 * 1000).getUTCDay(); // 1 = Monday
      const shouldNotify = status !== "healthy" || frequency === "daily" || jakartaDay === 1 || Boolean(body?.forceNotify);

      let pushSent = 0;
      let emailRes: { configured: boolean; sent: boolean; provider: string; error?: string } = {
        configured: getEmailProviderConfig().configured,
        sent: false,
        provider: getEmailProviderConfig().provider,
      };
      if (shouldNotify) {
        const statusTag = status === "critical" ? "KRITIS" : status === "warning" ? "Peringatan" : "Sehat";
        const pushSummary = await dispatchFcmTargets(projectUrl, [{
          username: reportUsername,
          title: `ProjectFlow · Sistem ${statusTag}`,
          body: String(report.summary || `DB ${report.dbPretty || ""} (${report.dbPercent || 0}%)`),
          route: "settings",
          targetId: "",
        }]);
        pushSent = pushSummary.sent;
        const emailContent = buildHealthEmailContent(report);
        emailRes = await sendHealthEmail(reportEmail, emailContent.subject, emailContent.html, emailContent.text);
        if (report.logId) {
          await adminClient.from("projectflow_health_logs").update({
            push_sent: pushSent,
            email_sent: emailRes.sent,
          }).eq("id", String(report.logId));
        }
      }

      return respond({
        success: true,
        status,
        shouldNotify,
        pushSent,
        emailResult: emailRes,
        dbPretty: report.dbPretty,
        dbPercent: report.dbPercent,
        rlsDisabledTables: report.rlsDisabledTables,
        cloudflareOk: cfCheck.ok,
        logId: report.logId,
      }, 200, headers);
    }

    const route = rpcRoutes[method];
    if (!route && method !== "getJobOrderEvidenceImageForSession" && method !== "getTaskProgressEvidenceImageForSession" && method !== "getMaterialReferenceImageForSession" &&
        method !== "getProjectTimelineDocxBase64ForSession" && method !== "getWeeklyReportDocxBase64ForSession" &&
        method !== "getWorkflowDocumentFileForSession" && method !== "getPostponeEvidenceFileForSession" &&
        method !== "testPushNotification" && method !== "getSystemHealthForSession" && method !== "runSystemHealthCheckForSession") {
      return respond({ error: "API " + (method || "tidak dikenal") + " belum dipindahkan ke Supabase." }, 501, headers);
    }

    const accessToken = String(body?.accessToken || request.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
    if (!accessToken) return respond({ error: "Sesi tidak ditemukan. Silakan masuk kembali." }, 401, headers);

    const supabase = createClient(projectUrl, anonKey, {
      global: { headers: { Authorization: "Bearer " + accessToken } },
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    });
    const { data: authData, error: authError } = await supabase.auth.getUser(accessToken);
    if (authError || !authData.user) return respond({ error: "Sesi sudah berakhir. Silakan masuk kembali." }, 401, headers);

    let args = Array.isArray(body?.args) ? body.args : [];
    if (method === "getSystemHealthForSession") {
      const { data, error } = await supabase.rpc("projectflow_get_system_health");
      if (error) return respond({ error: errorMessage(error) }, error.code === "42501" ? 403 : 400, headers);
      const emailCfg = getEmailProviderConfig();
      return respond(Object.assign({}, data || {}, {
        emailConfigured: emailCfg.configured,
        emailProvider: emailCfg.provider,
        reportEmail: String(Deno.env.get("HEALTH_REPORT_EMAIL") || "kotetsmang@gmail.com").trim(),
        reportUsername: String(Deno.env.get("HEALTH_REPORT_USERNAME") || "dedikotets").trim(),
        reportFrequency: String(Deno.env.get("HEALTH_REPORT_FREQUENCY") || "weekly").toLowerCase(),
      }), 200, headers);
    }

    if (method === "runSystemHealthCheckForSession") {
      const sendNotify = Boolean(args[1]);
      const cfCheck = await checkCloudflareSiteHealth();
      const { data: reportRaw, error: reportError } = await supabase.rpc("projectflow_collect_system_health", {
        p_trigger_source: sendNotify ? "manual_test" : "manual",
        p_cloudflare: cfCheck,
      });
      if (reportError) return respond({ error: errorMessage(reportError) }, reportError.code === "42501" ? 403 : 400, headers);
      const report = (reportRaw || {}) as Record<string, unknown>;
      const emailCfg = getEmailProviderConfig();
      const reportEmail = String(Deno.env.get("HEALTH_REPORT_EMAIL") || "kotetsmang@gmail.com").trim();
      const reportUsername = String(Deno.env.get("HEALTH_REPORT_USERNAME") || "dedikotets").trim();
      let pushResult: Record<string, unknown> | null = null;
      let emailResult: Record<string, unknown> | null = null;

      if (sendNotify) {
        const status = String(report.status || "healthy");
        const statusTag = status === "critical" ? "KRITIS" : status === "warning" ? "Peringatan" : "Sehat";
        const pushSummary = await dispatchFcmTargets(projectUrl, [{
          username: reportUsername,
          title: `ProjectFlow · Laporan Sistem (${statusTag})`,
          body: String(report.summary || `DB ${report.dbPretty || ""} (${report.dbPercent || 0}%)`),
          route: "settings",
          targetId: "",
        }]);
        pushResult = Object.assign({}, pushSummary);
        const emailContent = buildHealthEmailContent(report);
        emailResult = await sendHealthEmail(reportEmail, emailContent.subject, emailContent.html, emailContent.text);

        const secretKey = defaultSupabaseSecretKey();
        if (secretKey && report.logId) {
          const adminClient = createClient(projectUrl, secretKey, {
            auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
          });
          await adminClient.from("projectflow_health_logs").update({
            push_sent: pushSummary.sent,
            email_sent: Boolean(emailResult.sent),
          }).eq("id", String(report.logId));
        }
      }

      return respond(Object.assign({}, report, {
        emailConfigured: emailCfg.configured,
        emailProvider: emailCfg.provider,
        reportEmail,
        reportUsername,
        reportFrequency: String(Deno.env.get("HEALTH_REPORT_FREQUENCY") || "weekly").toLowerCase(),
        pushResult,
        emailResult,
      }), 200, headers);
    }

    if (method === "testPushNotification") {
      const secretKey = defaultSupabaseSecretKey();
      if (!secretKey) return respond({ success: false, error: "Kunci server Supabase belum tersedia." }, 500, headers);
      const adminClient = createClient(projectUrl, secretKey, {
        auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
      });
      const { data: actor, error: actorErr } = await adminClient
        .from("projectflow_app_users")
        .select("username, full_name, role, additional_roles, status")
        .eq("auth_user_id", authData.user.id)
        .eq("status", "active")
        .maybeSingle();
      if (actorErr || !actor) return respond({ error: "Akun tidak aktif." }, 403, headers);
      const roleSet = new Set<string>([String(actor.role || "").toLowerCase()]);
      const extraRoles = Array.isArray(actor.additional_roles) ? actor.additional_roles : [];
      extraRoles.forEach((r) => roleSet.add(String(r || "").toLowerCase()));
      const requestedTarget = String(args[1] || "").toLowerCase().trim();
      let targetUsername = String(actor.username || "").toLowerCase().trim();
      if (requestedTarget && requestedTarget !== targetUsername) {
        if (!roleSet.has("admin") && !roleSet.has("project_manager")) {
          return respond({ error: "Hanya Admin atau Manager yang dapat mengirim tes push ke akun lain." }, 403, headers);
        }
        targetUsername = requestedTarget;
      }
      const summary = await dispatchFcmTargets(projectUrl, [{
        username: targetUsername,
        title: "ProjectFlow · Tes Notifikasi HP",
        body: `Halo ${targetUsername}, push notifikasi real-time dari ${actor.full_name || actor.username} berhasil masuk!`,
        route: "job-orders",
        targetId: "",
      }]);
      return respond({
        success: summary.sent > 0,
        targetUsername,
        projectId: summary.projectId,
        tokenCount: summary.tokenCount,
        sent: summary.sent,
        failed: summary.failed,
        lastError: summary.lastError,
      }, 200, headers);
    }
    if (method === "submitTaskProgressUpdate") {
      const progressData = (args[0] && typeof args[0] === "object" ? args[0] : {}) as Record<string, unknown>;
      const requestedProgress = Math.round(Number(progressData.progress));
      if (!Number.isFinite(requestedProgress) || requestedProgress < 1 || requestedProgress > 100) {
        return respond({ error: "Progres harus lebih dari nol persen. Pilih progres sebelum dikirim untuk persetujuan." }, 400, headers);
      }
    }
    let driveAdmin: ReturnType<typeof createClient> | null = null;
    let driveUploads: Array<Record<string, unknown>> = [];

    const materialPayload = method === "createWorkflowRecord" && String(args[1] || "") === "materials"
      ? (args[2] as Record<string, unknown> | undefined)
      : method === "updateWorkflowRecord" && String(args[1] || "") === "materials"
      ? (args[3] as Record<string, unknown> | undefined) : undefined;
    const materialItems = Array.isArray(materialPayload?.items) ? materialPayload.items as Array<Record<string, unknown>> : [];
    const hasMaterialReferencePhotos = materialItems.some((item) => Boolean((item.referencePhoto as Record<string, unknown> | undefined)?.data));
    const hasPostponeEvidence = method === "setWorkPostponeState" && String(args[3] || "").toLowerCase() === "postpone" && Array.isArray(args[6]) && args[6].length > 0;
    const needsDriveUpload = hasMaterialReferencePhotos || hasPostponeEvidence || (["updateJobOrderProgress", "submitTaskProgressUpdate", "saveWorkPermitForm"].includes(method) &&
      !(method === "updateJobOrderProgress" && (!Array.isArray(args[4]) || args[4].length === 0))) ||
      ((method === "saveFieldForm" || method === "saveDeliveryNoteForm") && Array.isArray(args[2]) && args[2].length > 0) ||
      (method === "saveWorkflowDocument" && Boolean((args[3] as Record<string, unknown> | undefined)?.data));
    if (needsDriveUpload) {
      const secretKey = defaultSupabaseSecretKey();
      if (!secretKey) return respond({ error: "Konfigurasi penyimpanan Drive belum lengkap." }, 500, headers);
      driveAdmin = createClient(projectUrl, secretKey, { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });
      let scope = "";
      let targetId = "";
      let evidenceFiles: Array<Record<string, unknown>> = [];
      if (method === "updateJobOrderProgress") {
        scope = "job-order";
        targetId = String(args[1] || "");
        evidenceFiles = Array.isArray(args[4]) ? args[4] as Array<Record<string, unknown>> : [];
      } else if (method === "submitTaskProgressUpdate") {
        const progressData = Object.assign({}, args[0] || {}) as Record<string, unknown>;
        const targetType = String(progressData.targetType || "");
        const targetKey = String(progressData.targetId || "");
        if (!["task", "subtask"].includes(targetType) || !targetKey) return respond({ error: "Tujuan bukti pekerjaan tidak valid." }, 400, headers);
        scope = "task-progress";
        targetId = targetType + ":" + targetKey;
        evidenceFiles = Array.isArray(progressData.evidenceFiles) ? progressData.evidenceFiles as Array<Record<string, unknown>> : [];
      } else if (method === "saveWorkflowDocument") {
        scope = "project-document";
        const documentData = Object.assign({}, args[2] || {}) as Record<string, unknown>;
        targetId = String(documentData.projectId || "");
        evidenceFiles = args[3] && typeof args[3] === "object" ? [args[3] as Record<string, unknown>] : [];
        if (!/^[A-Za-z0-9._-]{1,120}$/.test(targetId) || targetId.includes("..")) return respond({ error: "Proyek dokumen tidak valid." }, 400, headers);
      } else if (hasMaterialReferencePhotos) {
        scope = "material-reference";
        targetId = "material-reference-" + crypto.randomUUID();
        evidenceFiles = materialItems.map((item, itemIndex) => Object.assign({}, item.referencePhoto || {}, { memberIndex:itemIndex }))
          .filter((file) => Boolean(file.data)) as Array<Record<string, unknown>>;
      } else if (hasPostponeEvidence) {
        const entityRaw = String(args[1] || "").trim().toLowerCase();
        const entityNorm = ["job-order", "joborder", "job_order"].includes(entityRaw) ? "job_order" : entityRaw;
        const itemId = String(args[2] || "").trim();
        if (!["project", "task", "subtask", "job_order"].includes(entityNorm) || !itemId) {
          return respond({ error: "Tujuan bukti penundaan tidak valid." }, 400, headers);
        }
        scope = "postpone-evidence";
        targetId = entityNorm + ":" + itemId;
        evidenceFiles = (args[6] as Array<Record<string, unknown>>).slice(0, 5);
      } else {
        scope = "field-form";
        const formData = Object.assign({}, args[1] || {}) as Record<string, unknown>;
        targetId = String(formData.evidenceBatchId || "");
        if (!/^[0-9a-f-]{36}$/i.test(targetId)) {
          if (method === "saveDeliveryNoteForm") {
            targetId = crypto.randomUUID();
            formData.evidenceBatchId = targetId;
            args = args.slice();
            args[1] = formData;
          } else {
            return respond({ error: "Batch lampiran Form Lapangan tidak valid." }, 400, headers);
          }
        }
        evidenceFiles = Array.isArray(args[2]) ? args[2] as Array<Record<string, unknown>> : [];
      }
      try {
        if (method === "saveWorkPermitForm") {
          const formPayload = Object.assign({}, args[1] || {}) as Record<string, unknown>;
          const formData = Object.assign({}, formPayload.formData || {}) as Record<string, unknown>;
          const team = Array.isArray(formData.team) ? formData.team as Array<Record<string, unknown>> : [];
          const isEditing = Boolean(formPayload.id);
          const memberIndexes = evidenceFiles.map((file) => Number(file.memberIndex));
          const invalidEvidenceIndexes = memberIndexes.some((index, position) => !Number.isInteger(index) || index < 0 || index >= team.length || memberIndexes.indexOf(index) !== position);
          if ((!isEditing && (team.length !== evidenceFiles.length || evidenceFiles.some((file, index) => Number(file.memberIndex) !== index))) ||
              team.length < 2 || team.length > 10 || invalidEvidenceIndexes) {
            return respond({ error: "Foto identitas harus tersedia untuk setiap anggota tim; saat mengedit, hanya foto yang baru dipilih yang diunggah." }, 400, headers);
          }

          // Bukti foto dan data identitas tim tidak saling bergantung. Jalankan keduanya
          // bersamaan supaya satu perjalanan ke Drive tidak perlu menunggu yang lain.
          const [evidenceResult, identityResult] = await Promise.allSettled([
            uploadDriveEvidenceSet(driveAdmin, authData.user.id, scope, targetId, evidenceFiles, true),
            uploadDriveFieldFormIdentityData(driveAdmin, authData.user.id, targetId, team),
          ]);
          const successfulUploads: Array<Record<string, unknown>> = [];
          if (evidenceResult.status === "fulfilled") successfulUploads.push(...evidenceResult.value.uploaded);
          if (identityResult.status === "fulfilled") successfulUploads.push(identityResult.value.uploaded);
          if (evidenceResult.status === "rejected" || identityResult.status === "rejected") {
            await cleanupDriveEvidenceUploads(driveAdmin, successfulUploads);
            const uploadError = evidenceResult.status === "rejected" ? evidenceResult.reason : identityResult.status === "rejected" ? identityResult.reason : null;
            throw uploadError || new Error("Dokumen tidak dapat disimpan ke Google Drive.");
          }

          const uploaded = evidenceResult.value;
          const identity = identityResult.value;
          driveUploads = [...uploaded.uploaded, identity.uploaded];
          delete formData.team;
          formData.identityDataFileId = identity.fileId;
          formData.identityMemberCount = team.length;
          formPayload.formData = formData;
          args = args.slice();
          args[1] = formPayload;
          args[2] = uploaded.files;
        } else {
          const uploaded = await uploadDriveEvidenceSet(driveAdmin, authData.user.id, scope, targetId, evidenceFiles);
          driveUploads = uploaded.uploaded;
          if (method === "updateJobOrderProgress") {
            args = args.slice();
            args[4] = uploaded.files;
          } else if (method === "submitTaskProgressUpdate") {
            const progressData = Object.assign({}, args[0] || {}) as Record<string, unknown>;
            progressData.evidenceFiles = uploaded.files;
            args = [progressData];
          } else if (method === "saveWorkflowDocument") {
            args = args.slice();
            args[3] = uploaded.files[0];
          } else if (hasMaterialReferencePhotos) {
            const nextData = Object.assign({}, materialPayload || {});
            nextData.items = materialItems.map((item, itemIndex) => {
              const photo = uploaded.files.find((file) => Number(file.memberIndex) === itemIndex);
              const nextItem = Object.assign({}, item);
              delete nextItem.referencePhoto;
              if (photo) {
                nextItem.referencePhotoFileId = String(photo.fileId || "");
                nextItem.referencePhotoFileName = String(photo.fileName || "");
                nextItem.referencePhotoMimeType = String(photo.mimeType || "");
                nextItem.referencePhotoFileUrl = "";
              }
              return nextItem;
            });
            nextData.referencePhotoBatchId = targetId;
            args = args.slice();
            if (method === "createWorkflowRecord") args[2] = nextData;
            else args[3] = nextData;
          } else if (hasPostponeEvidence) {
            args = args.slice();
            args[6] = uploaded.files;
          } else {
            args = args.slice();
            args[2] = uploaded.files;
          }
        }
      } catch (uploadError) {
        const message = uploadError instanceof Error ? uploadError.message : "Lampiran tidak dapat disimpan ke Google Drive.";
        return respond({ error: message }, 400, headers);
      }
    }

    if (method === "getJobOrderEvidenceImageForSession") {
      const jobOrderId = String(args[1] || "");
      const fileId = String(args[2] || "");
      const { data: file, error: fileError } = await supabase.rpc("projectflow_get_job_order_evidence", {
        p_job_order_id: jobOrderId,
        p_file_id: fileId,
      });
      if (fileError || !file) return respond({ error: fileError ? errorMessage(fileError) : "Bukti tidak ditemukan." }, fileError?.code === "42501" ? 403 : 404, headers);
      const fileRecord = file as Record<string, unknown>;
      if (fileId.startsWith("drive:") || (!fileId.startsWith("storage:") && /^[A-Za-z0-9_-]{15,200}$/.test(fileId))) {
        try {
          const driveId = driveEvidenceId(fileId, true);
          const driveFile = await downloadDriveEvidenceById(
            driveId,
            String(fileRecord.mimeType || ""),
            String(fileRecord.fileName || ""),
          );
          if (!areCompatibleEvidenceMimes(fileRecord.mimeType, driveFile.mimeType)) return respond({ error: "Jenis berkas Drive tidak sesuai dengan metadata bukti." }, 404, headers);
          return respond(Object.assign({}, driveFile, {
            fileName: String(fileRecord.fileName || driveFile.fileName || "Bukti pekerjaan"),
          }), 200, headers);
        } catch (driveError) {
          const message = driveError instanceof Error ? driveError.message : "Bukti tidak dapat diambil dari Google Drive.";
          return respond({ error: message }, 404, headers);
        }
      }
      const filePath = fileId.startsWith("storage:") ? fileId.slice("storage:".length) : "";
      if (filePath) {
        if (!filePath.startsWith(jobOrderId + "/")) return respond({ error: "Lokasi bukti tidak sesuai dengan Job Order." }, 403, headers);
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(filePath, 3600);
        if (signedError || !signed?.signedUrl) return respond({ error: "Bukti foto tidak dapat diambil dari penyimpanan." }, 404, headers);
        return respond({ dataUrl: "", fileUrl: signed.signedUrl, mimeType: String(fileRecord.mimeType || "") }, 200, headers);
      }
      return respond({ dataUrl: "", mimeType: String(fileRecord.mimeType || ""), fileUrl: String(fileRecord.fileUrl || fileRecord.previewUrl || "") }, 200, headers);
    }

    if (method === "getTaskProgressEvidenceImageForSession") {
      const taskId = String(args[1] || "");
      const fileId = String(args[2] || "");
      const { data: file, error: fileError } = await supabase.rpc("projectflow_get_task_progress_evidence", {
        p_task_id: taskId,
        p_file_id: fileId,
      });
      if (fileError || !file) return respond({ error: fileError ? errorMessage(fileError) : "Bukti tidak ditemukan." }, fileError?.code === "42501" ? 403 : 404, headers);
      const fileRecord = file as Record<string, unknown>;
      if (fileId.startsWith("drive:") || (!fileId.startsWith("storage:") && /^[A-Za-z0-9_-]{15,200}$/.test(fileId))) {
        try {
          const driveId = driveEvidenceId(fileId, true);
          const driveFile = await downloadDriveEvidenceById(
            driveId,
            String(fileRecord.mimeType || ""),
            String(fileRecord.fileName || ""),
          );
          if (!areCompatibleEvidenceMimes(fileRecord.mimeType, driveFile.mimeType)) return respond({ error: "Jenis berkas Drive tidak sesuai dengan metadata bukti." }, 404, headers);
          return respond(Object.assign({}, driveFile, {
            fileName: String(fileRecord.fileName || driveFile.fileName || "Bukti pekerjaan"),
          }), 200, headers);
        } catch (driveError) {
          const message = driveError instanceof Error ? driveError.message : "Bukti tidak dapat diambil dari Google Drive.";
          return respond({ error: message }, 404, headers);
        }
      }
      const filePath = fileId.startsWith("storage:") ? fileId.slice("storage:".length) : "";
      if (filePath) {
        if (!filePath.startsWith(taskId + "/")) return respond({ error: "Lokasi bukti tidak sesuai dengan task." }, 403, headers);
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(filePath, 3600);
        if (signedError || !signed?.signedUrl) return respond({ error: "Bukti foto tidak dapat diambil dari penyimpanan." }, 404, headers);
        return respond({ dataUrl: "", fileUrl: signed.signedUrl, mimeType: String(fileRecord.mimeType || "") }, 200, headers);
      }
      return respond({ dataUrl: "", mimeType: String(fileRecord.mimeType || ""), fileUrl: String(fileRecord.fileUrl || fileRecord.previewUrl || "") }, 200, headers);
    }

    if (method === "getFieldFormEvidenceImageForSession") {
      const formId = String(args[1] || "");
      const fileId = String(args[2] || "");
      const { data: file, error: fileError } = await supabase.rpc("projectflow_get_field_form_evidence", {
        p_form_id: formId,
        p_file_id: fileId,
      });
      if (fileError || !file) return respond({ error: fileError ? errorMessage(fileError) : "Foto tidak ditemukan." }, fileError?.code === "42501" ? 403 : 404, headers);
      const fileRecord = file as Record<string, unknown>;
      if (fileId.startsWith("drive:") || (!fileId.startsWith("storage:") && /^[A-Za-z0-9_-]{15,200}$/.test(fileId))) {
        try {
          const driveId = driveEvidenceId(fileId, true);
          const driveFile = await downloadDriveEvidenceById(driveId);
          if (normalizeMime(fileRecord.mimeType) !== normalizeMime(driveFile.mimeType)) return respond({ error: "Jenis berkas Drive tidak sesuai dengan metadata bukti." }, 404, headers);
          return respond(driveFile, 200, headers);
        } catch (driveError) {
          const message = driveError instanceof Error ? driveError.message : "Foto tidak dapat diambil dari Google Drive.";
          return respond({ error: message }, 404, headers);
        }
      }
      const filePath = fileId.startsWith("storage:") ? fileId.slice("storage:".length) : "";
      if (filePath) {
        if (!filePath.startsWith("field-forms/") || filePath.includes("..")) return respond({ error: "Lokasi bukti Form Lapangan tidak valid." }, 403, headers);
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(filePath, 3600);
        if (signedError || !signed?.signedUrl) return respond({ error: "Foto Form Lapangan tidak dapat diambil dari penyimpanan." }, 404, headers);
        return respond({ dataUrl: "", fileUrl: signed.signedUrl, mimeType: String(fileRecord.mimeType || "") }, 200, headers);
      }
      return respond({ dataUrl: "", fileUrl: String(fileRecord.fileUrl || fileRecord.previewUrl || ""), mimeType: String(fileRecord.mimeType || "") }, 200, headers);
    }

    if (method === "getMaterialReferenceImageForSession") {
      const groupId = String(args[1] || "");
      const itemId = String(args[2] || "");
      const { data: file, error: fileError } = await supabase.rpc("projectflow_get_material_reference_image", {
        p_group_id: groupId,
        p_item_id: itemId,
      });
      if (fileError || !file) return respond({ error: fileError ? errorMessage(fileError) : "Foto referensi tidak ditemukan." }, fileError?.code === "42501" ? 403 : 404, headers);
      try {
        const fileRecord = file as Record<string, unknown>;
        const driveId = driveEvidenceId(String(fileRecord.fileId || ""), true);
        const driveFile = await downloadDriveEvidenceById(driveId);
        if (normalizeMime(fileRecord.mimeType) !== normalizeMime(driveFile.mimeType)) return respond({ error: "Jenis foto Drive tidak sesuai dengan metadata." }, 404, headers);
        return respond(driveFile, 200, headers);
      } catch (driveError) {
        const message = driveError instanceof Error ? driveError.message : "Foto referensi tidak dapat diambil dari Google Drive.";
        return respond({ error: message }, 404, headers);
      }
    }

    if (method === "getWorkflowDocumentFileForSession") {
      const documentId = String(args[1] || "");
      const { data: documentData, error: documentError } = await supabase.rpc("projectflow_get_supporting_module_data", {
        p_options: { module: "documents" },
      });
      if (documentError || !documentData) return respond({ error: documentError ? errorMessage(documentError) : "Dokumen tidak ditemukan." }, documentError?.code === "42501" ? 403 : 404, headers);
      const documents = Array.isArray((documentData as Record<string, unknown>).documents)
        ? (documentData as Record<string, unknown>).documents as Array<Record<string, unknown>> : [];
      const document = documents.find((item) => String(item.id || "") === documentId);
      if (!document || !String(document.fileId || "").startsWith("drive:")) return respond({ error: "Dokumen tidak ditemukan atau Anda tidak memiliki akses." }, 404, headers);
      try {
        const downloaded = await downloadDriveEvidence(String(document.fileId));
        return respond(downloaded, 200, headers);
      } catch (driveError) {
        const message = driveError instanceof Error ? driveError.message : "Dokumen tidak dapat diambil dari Google Drive.";
        return respond({ error: message }, 404, headers);
      }
    }

    if (method === "getPostponeEvidenceFileForSession") {
      const entityType = String(args[1] || "");
      const entityId = String(args[2] || "");
      const fileId = String(args[3] || "");
      const { data: file, error: fileError } = await supabase.rpc("projectflow_get_postpone_evidence", {
        p_entity_type: entityType,
        p_id: entityId,
        p_file_id: fileId,
      });
      if (fileError || !file) return respond({ error: fileError ? errorMessage(fileError) : "Bukti penundaan tidak ditemukan." }, fileError?.code === "42501" ? 403 : 404, headers);
      const fileRecord = file as Record<string, unknown>;
      if (!String(fileRecord.fileId || "").startsWith("drive:")) return respond({ error: "Berkas bukti tidak valid." }, 404, headers);
      try {
        const downloaded = await downloadDriveEvidence(String(fileRecord.fileId));
        return respond(downloaded, 200, headers);
      } catch (driveError) {
        const message = driveError instanceof Error ? driveError.message : "Bukti penundaan tidak dapat diambil dari Google Drive.";
        return respond({ error: message }, 404, headers);
      }
    }

    if (method === "getWeeklyReportDocxBase64ForSession") {
      const { data: reportData, error: reportError } = await supabase.rpc("projectflow_get_weekly_report_data", { p_options: {} });
      if (reportError) return respond({ error: errorMessage(reportError) }, reportError.code === "42501" ? 403 : 400, headers);
      const reportId = String(args[1] || "");
      const reports = Array.isArray((reportData as Record<string, unknown> | null)?.reports)
        ? (reportData as Record<string, unknown>).reports as Array<Record<string, unknown>> : [];
      const report = reports.find((item) => String(item.id || "") === reportId);
      if (!report) return respond({ error: "Laporan tidak ditemukan atau Anda tidak memiliki akses." }, 404, headers);
      return respond(makeWeeklyReportDocx(report), 200, headers);
    }

    if (method === "getProjectTimelineDocxBase64ForSession") {
      const { data: accessData, error: accessError } = await supabase.rpc("projectflow_get_workflow_data", { p_options: {} });
      if (accessError) return respond({ error: errorMessage(accessError) }, accessError.code === "42501" ? 403 : 400, headers);
      const accessRecord = (accessData || {}) as Record<string, unknown>;
      const permissions = Array.isArray(accessRecord.menuPermissions) ? accessRecord.menuPermissions as string[] : [];
      if (!permissions.includes("projects") && !permissions.includes("my-tasks")) return respond({ error: "Menu Timeline tidak diaktifkan untuk role Anda." }, 403, headers);
      try {
        return respond(makeTimelineDocx((args[1] || {}) as Record<string, unknown>), 200, headers);
      } catch (error) {
        const message = error instanceof Error ? error.message : "Data timeline tidak valid untuk DOCX.";
        return respond({ error: message }, 400, headers);
      }
    }

    if (method === "getWorkflowData") {
      const options = (args[1] || {}) as Record<string, unknown>;
      const moduleName = String(options.module || "");
      const secondaryRpc =
        moduleName === "job-orders"
          ? supabase.rpc("projectflow_get_job_orders", { p_filters: options })
          : moduleName === "materials"
            ? supabase.rpc("projectflow_get_materials", { p_options: options })
            : moduleName === "field-forms"
              ? supabase.rpc("projectflow_get_field_forms", { p_options: options })
              : supabase.rpc("projectflow_get_supporting_module_data", { p_options: options });

      const [primaryRes, secondaryRes] = await Promise.all([
        supabase.rpc("projectflow_get_workflow_data", { p_options: options }),
        secondaryRpc,
      ]);
      if (primaryRes.error) return respond({ error: errorMessage(primaryRes.error) }, primaryRes.error.code === "42501" ? 403 : 400, headers);
      if (secondaryRes.error) return respond({ error: errorMessage(secondaryRes.error) }, secondaryRes.error.code === "42501" ? 403 : 400, headers);

      const merged = Object.assign({}, primaryRes.data || {}, secondaryRes.data || {}) as Record<string, unknown>;

      if (moduleName === "job-orders") {
        const evidence = Array.isArray(merged.jobOrderEvidence) ? merged.jobOrderEvidence as Array<Record<string, unknown>> : [];
        await Promise.all(evidence.map(async (record) => {
          const fileId = String(record.fileId || "");
          if (!fileId.startsWith("storage:")) return;
          const path = fileId.slice("storage:".length);
          if (!path.startsWith(String(record.jobOrderId || "") + "/")) return;
          const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(path, 3600);
          if (!signedError && signed?.signedUrl) {
            record.fileUrl = signed.signedUrl;
            record.previewUrl = signed.signedUrl;
          }
        }));
      } else if (moduleName === "field-forms") {
        const forms = Array.isArray(merged.fieldForms) ? merged.fieldForms as Array<Record<string, unknown>> : [];
        await Promise.all(forms.map(async (form) => {
          if (String(form.formType || "") !== "work-permit") return;
          let formData: Record<string, unknown> = {};
          try {
            formData = typeof form.formDataJson === "string" ? JSON.parse(form.formDataJson) : Object.assign({}, form.formDataJson || {});
          } catch (_error) { formData = {}; }
          const identityFileId = String(formData.identityDataFileId || "");
          if (!identityFileId) return;
          try {
            const identity = await downloadDriveJson(identityFileId);
            form.formDataJson = JSON.stringify(Object.assign({}, formData, { team: identity.team }));
          } catch (_error) {
            form.formDataJson = JSON.stringify(Object.assign({}, formData, { team: [], identityDataUnavailable: true }));
          }
        }));
      } else if (moduleName !== "materials") {
        const documents = Array.isArray(merged.documents) ? merged.documents as Array<Record<string, unknown>> : [];
        await Promise.all(documents.map(async (record) => {
          const fileId = String(record.fileId || "");
          const filePath = fileId.startsWith("storage:") ? fileId.slice("storage:".length) : "";
          const projectId = String(record.projectId || "");
          if (!filePath || !projectId || !filePath.startsWith("project-documents/" + projectId + "/")) return;
          const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(filePath, 3600);
          if (!signedError && signed?.signedUrl) record.fileUrl = signed.signedUrl;
        }));
      }
      return respond(merged, 200, headers);
    }

    const mapped = route!(args);
    const { data, error } = await supabase.rpc(mapped.name, mapped.params);
    if (error) {
      if (driveAdmin && driveUploads.length) await cleanupDriveEvidenceUploads(driveAdmin, driveUploads);
      return respond({ error: errorMessage(error) }, error.code === "42501" ? 403 : 400, headers);
    }

    const materialPhotoMutation = method === "deleteMaterialRequest" ||
      (method === "updateWorkflowRecord" && String(args[1] || "") === "materials");
    if (materialPhotoMutation && data && typeof data === "object" && !Array.isArray(data)) {
      const result = Object.assign({}, data as Record<string, unknown>);
      const driveIds = Array.isArray(result.cleanupDriveFileIds) ? result.cleanupDriveFileIds.map(String) : [];
      delete result.cleanupDriveFileIds;
      const cleanupResults = await Promise.allSettled(driveIds.map((value) => {
        const fileId = value.startsWith("drive:") ? value.slice("drive:".length) : value;
        if (!/^[A-Za-z0-9_-]{15,200}$/.test(fileId)) return Promise.resolve();
        return callDriveBridge("delete", { fileId });
      }));
      if (cleanupResults.some((item) => item.status === "rejected")) {
        result.message = String(result.message || "Perubahan Material & Tools berhasil disimpan.") + " Sebagian foto lama belum dapat dibersihkan dari Drive.";
      }
      return respond(result, 200, headers);
    }

    const formMutation = method === "deleteFieldForm" ||
      (["saveFieldForm", "saveDeliveryNoteForm", "saveWorkPermitForm"].includes(method) && Boolean((args[1] as Record<string, unknown> | undefined)?.id));
    if (formMutation && data && typeof data === "object" && !Array.isArray(data)) {
      const result = Object.assign({}, data as Record<string, unknown>);
      const driveIds = Array.isArray(result.cleanupDriveFileIds) ? result.cleanupDriveFileIds.map(String) : [];
      const storagePaths = Array.isArray(result.cleanupStoragePaths) ? result.cleanupStoragePaths.map(String) : [];
      delete result.cleanupDriveFileIds;
      delete result.cleanupStoragePaths;
      const runCleanup = async () => {
        await Promise.allSettled(driveIds.filter((id) => /^[A-Za-z0-9_-]{15,200}$/.test(id)).map((fileId) => {
          sikJsonCache.delete("drive:" + fileId);
          return callDriveBridge("delete", { fileId });
        }));
        if (storagePaths.length) {
          let cleanupAdmin = driveAdmin;
          if (!cleanupAdmin) {
            const secretKey = defaultSupabaseSecretKey();
            if (secretKey) cleanupAdmin = createClient(projectUrl, secretKey, { auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false } });
          }
          if (cleanupAdmin) {
            await cleanupAdmin.storage.from("projectflow-evidence").remove(storagePaths).catch(() => undefined);
          }
        }
      };
      const edgeRuntime = (globalThis as unknown as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } }).EdgeRuntime;
      if (edgeRuntime?.waitUntil) {
        edgeRuntime.waitUntil(runCleanup());
      } else {
        await runCleanup();
      }
      return respond(result, 200, headers);
    }

    if (method === "getWorkflowData" && String((args[1] as Record<string, unknown> | undefined)?.module || "") === "job-orders") {
      const { data: jobOrderData, error: jobOrderError } = await supabase.rpc("projectflow_get_job_orders", {
        p_filters: args[1] || {},
      });
      if (jobOrderError) return respond({ error: errorMessage(jobOrderError) }, jobOrderError.code === "42501" ? 403 : 400, headers);
      const jobOrderRecord = (jobOrderData || {}) as Record<string, unknown>;
      const evidence = Array.isArray(jobOrderRecord.jobOrderEvidence) ? jobOrderRecord.jobOrderEvidence as Array<Record<string, unknown>> : [];
      await Promise.all(evidence.map(async (record) => {
        const fileId = String(record.fileId || "");
        if (!fileId.startsWith("storage:")) return;
        const path = fileId.slice("storage:".length);
        if (!path.startsWith(String(record.jobOrderId || "") + "/")) return;
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(path, 3600);
        if (!signedError && signed?.signedUrl) {
          record.fileUrl = signed.signedUrl;
          record.previewUrl = signed.signedUrl;
        }
      }));
      return respond(Object.assign({}, data || {}, jobOrderRecord), 200, headers);
    }
    if (method === "getWorkflowData" && String((args[1] as Record<string, unknown> | undefined)?.module || "") === "materials") {
      const { data: materialData, error: materialError } = await supabase.rpc("projectflow_get_materials", {
        p_options: args[1] || {},
      });
      if (materialError) return respond({ error: errorMessage(materialError) }, materialError.code === "42501" ? 403 : 400, headers);
      return respond(Object.assign({}, data || {}, materialData || {}), 200, headers);
    }
    if (method === "getWorkflowData" && String((args[1] as Record<string, unknown> | undefined)?.module || "") === "field-forms") {
      const { data: fieldFormData, error: fieldFormError } = await supabase.rpc("projectflow_get_field_forms", {
        p_options: args[1] || {},
      });
      if (fieldFormError) return respond({ error: errorMessage(fieldFormError) }, fieldFormError.code === "42501" ? 403 : 400, headers);
      const formRecord = (fieldFormData || {}) as Record<string, unknown>;
      const forms = Array.isArray(formRecord.fieldForms) ? formRecord.fieldForms as Array<Record<string, unknown>> : [];
      await Promise.all(forms.map(async (form) => {
        if (String(form.formType || "") !== "work-permit") return;
        let formData: Record<string, unknown> = {};
        try {
          formData = typeof form.formDataJson === "string" ? JSON.parse(form.formDataJson) : Object.assign({}, form.formDataJson || {});
        } catch (_error) { formData = {}; }
        const identityFileId = String(formData.identityDataFileId || "");
        if (!identityFileId) return;
        try {
          const identity = await downloadDriveJson(identityFileId);
          form.formDataJson = JSON.stringify(Object.assign({}, formData, { team: identity.team }));
        } catch (_error) {
          form.formDataJson = JSON.stringify(Object.assign({}, formData, { team: [], identityDataUnavailable: true }));
        }
      }));
      return respond(Object.assign({}, data || {}, fieldFormData || {}), 200, headers);
    }
    if (method === "getWorkflowData") {
      const options = (args[1] || {}) as Record<string, unknown>;
      const { data: supportingData, error: supportingError } = await supabase.rpc("projectflow_get_supporting_module_data", {
        p_options: options,
      });
      if (supportingError) return respond({ error: errorMessage(supportingError) }, supportingError.code === "42501" ? 403 : 400, headers);
      const merged = Object.assign({}, data || {}, supportingData || {}) as Record<string, unknown>;
      const documents = Array.isArray(merged.documents) ? merged.documents as Array<Record<string, unknown>> : [];
      await Promise.all(documents.map(async (record) => {
        const fileId = String(record.fileId || "");
        const filePath = fileId.startsWith("storage:") ? fileId.slice("storage:".length) : "";
        const projectId = String(record.projectId || "");
        if (!filePath || !projectId || !filePath.startsWith("project-documents/" + projectId + "/")) return;
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(filePath, 3600);
        if (!signedError && signed?.signedUrl) record.fileUrl = signed.signedUrl;
      }));
      return respond(merged, 200, headers);
    }
    if (method === "getWeeklyReportModuleDataForSession") {
      const reportData = (data || {}) as Record<string, unknown>;
      return respond(reportData, 200, headers);
    }
    if (method === "getTaskWorkReportLogoForSession") {
      const logo = (data || {}) as Record<string, unknown>;
      const fileId = String(logo.fileId || "");
      if (fileId.startsWith("storage:")) {
        const path = fileId.slice("storage:".length);
        if (!path.startsWith("letterheads/") || path.includes("..")) return respond({ error: "Lokasi logo tidak valid." }, 403, headers);
        const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(path, 3600);
        if (signedError || !signed?.signedUrl) return respond({ error: "Logo kop tidak dapat diambil dari penyimpanan." }, 404, headers);
        return respond({ letterheadId: logo.letterheadId, dataUrl: "", fileUrl: signed.signedUrl }, 200, headers);
      }
      if (fileId) return respond({ letterheadId: logo.letterheadId, dataUrl: "", fileUrl: "https://drive.google.com/uc?export=view&id=" + encodeURIComponent(fileId) }, 200, headers);
      return respond({ letterheadId: logo.letterheadId, dataUrl: "", fileUrl: "" }, 200, headers);
    }
    if (method === "getTaskProgressWorkflowForSession") {
      const workflow = (data || {}) as Record<string, unknown>;
      const updates = Array.isArray(workflow.updates) ? workflow.updates as Array<Record<string, unknown>> : [];
      const taskId = String(args[1] || "");
      await Promise.all(updates.map(async (update) => {
        const evidence = Array.isArray(update.evidence) ? update.evidence as Array<Record<string, unknown>> : [];
        await Promise.all(evidence.map(async (record) => {
          const fileId = String(record.fileId || "");
          if (!fileId.startsWith("storage:")) return;
          const path = fileId.slice("storage:".length);
          if (!path.startsWith(taskId + "/")) return;
          const { data: signed, error: signedError } = await supabase.storage.from("projectflow-evidence").createSignedUrl(path, 3600);
          if (signedError || !signed?.signedUrl) return;
          record.fileUrl = signed.signedUrl;
          record.previewUrl = signed.signedUrl;
        }));
      }));
      return respond(workflow, 200, headers);
    }
    const shouldPush = PUSH_TRIGGER_METHODS.has(method) &&
      (method !== "createWorkflowRecord" || String(args[1] || "") === "materials") &&
      Boolean((Deno.env.get("FCM_SERVICE_ACCOUNT_B64") || Deno.env.get("FCM_SERVICE_ACCOUNT_JSON") || "").trim());
    if (shouldPush) {
      const pushTask = (async () => {
        try {
          const { data: pushTargets, error: pushErr } = await supabase.rpc("projectflow_resolve_push_targets", {
            p_action: method,
            p_args: args,
            p_result: data || {},
          });
          console.log("[FCM] trigger method=", method, "targets=", Array.isArray(pushTargets) ? pushTargets.length : 0, "err=", pushErr?.message || "");
          if (!pushErr && Array.isArray(pushTargets) && pushTargets.length) {
            await dispatchFcmTargets(projectUrl, pushTargets as PushTarget[]);
          }
        } catch (err) {
          console.error("[FCM] Background push error:", err instanceof Error ? err.message : String(err));
        }
      })();
      const edgeRuntime = (globalThis as unknown as { EdgeRuntime?: { waitUntil?: (p: Promise<unknown>) => void } }).EdgeRuntime;
      if (edgeRuntime?.waitUntil) {
        edgeRuntime.waitUntil(pushTask);
      } else {
        await pushTask;
      }
    }
    return respond(data, 200, headers);
  } catch (error) {
    const message = error instanceof Error ? error.message : "Permintaan ke API ProjectFlow tidak dapat diproses.";
    const status = /belum dipindahkan/.test(message) ? 501 : 400;
    return respond({ error: message }, status, headers);
  }
});
