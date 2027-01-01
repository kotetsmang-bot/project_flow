-- Migration 26: Perbaikan runtime projectflow_get_notifications
-- 1) JobOrderMessages."createdAt" bertipe timestamptz (bukan text) -> hapus operator regex `~`
-- 2) Tambahkan projectflow_safe_date(text) agar tanggal tidak valid di Tasks/Subtasks tidak pernah error
-- 3) Gunakan assignedUsernames pada Tasks/Subtasks agar multi-PIC selalu ikut ternotifikasi
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_safe_date(p_value text)
RETURNS date LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
BEGIN
  IF p_value IS NULL OR trim(p_value) = '' THEN
    RETURN NULL;
  END IF;
  RETURN left(trim(p_value), 10)::date;
EXCEPTION WHEN OTHERS THEN
  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_safe_date(text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.projectflow_get_notifications(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_items jsonb;
  v_job_active integer := 0;
  v_job_pending integer := 0;
  v_result jsonb;
  v_since_chat timestamptz := now() - interval '24 hours';
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501'; END IF;
  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);

  WITH notifications AS (
    -- 1. Task aktif & deadline untuk PIC / Teknisi (real-time langsung dari DB)
    SELECT jsonb_build_object(
      'type', CASE WHEN d.days_left IS NOT NULL AND d.days_left < 0 THEN 'overdue'
                   WHEN d.days_left IS NOT NULL AND d.days_left <= 2 THEN 'urgent'
                   ELSE 'work-task' END,
      'taskId', d.task_id,
      'message', CASE WHEN d.days_left IS NOT NULL AND d.days_left < 0 THEN 'Task "' || d.title || '" sudah lewat deadline'
                      WHEN d.days_left = 0 THEN 'Task "' || d.title || '" jatuh tempo hari ini'
                      WHEN d.days_left IS NOT NULL AND d.days_left <= 2 THEN 'Task "' || d.title || '" deadline dalam ' || d.days_left || ' hari'
                      ELSE 'Task ditugaskan: "' || d.title || '"' END,
      'icon', CASE WHEN d.days_left IS NOT NULL AND d.days_left < 0 THEN 'exclamation-triangle'
                   WHEN d.days_left IS NOT NULL AND d.days_left <= 2 THEN 'clock'
                   ELSE 'check2-square' END,
      'color', CASE WHEN d.days_left IS NOT NULL AND d.days_left < 0 THEN 'danger' ELSE 'warning' END,
      'time', d.sort_time
    ) AS item, d.sort_time
    FROM (
      SELECT t."id" AS task_id, coalesce(nullif(t."title", ''), 'Task') AS title,
        CASE WHEN public.projectflow_safe_date(t."dueDate") IS NOT NULL
             THEN (public.projectflow_safe_date(t."dueDate") - current_date)::integer
             ELSE NULL END AS days_left,
        coalesce(nullif(t."updatedAt", ''), nullif(t."createdAt", ''), nullif(t."dueDate", ''), '') AS sort_time
      FROM projectflow_import."Tasks" t
      WHERE lower(coalesce(t."status", '')) <> 'done'
        AND lower(v_user.username) = ANY(public.projectflow_assignee_usernames(t."assignedUsernames", t."assignedTo"))
        AND public.projectflow_task_visible_to_user(v_user, t."id")
    ) d

    UNION ALL

    -- 2. Subtask aktif & deadline untuk PIC / Teknisi (real-time langsung dari DB)
    SELECT jsonb_build_object(
      'type', CASE WHEN s.days_left IS NOT NULL AND s.days_left < 0 THEN 'overdue'
                   WHEN s.days_left IS NOT NULL AND s.days_left <= 2 THEN 'urgent'
                   ELSE 'work-subtask' END,
      'taskId', s.task_id,
      'subtaskId', s.subtask_id,
      'message', CASE WHEN s.days_left IS NOT NULL AND s.days_left < 0 THEN 'Subtask "' || s.sub_text || '" (' || s.task_title || ') sudah lewat deadline'
                      WHEN s.days_left = 0 THEN 'Subtask "' || s.sub_text || '" (' || s.task_title || ') jatuh tempo hari ini'
                      WHEN s.days_left IS NOT NULL AND s.days_left <= 2 THEN 'Subtask "' || s.sub_text || '" (' || s.task_title || ') deadline dalam ' || s.days_left || ' hari'
                      ELSE 'Subtask ditugaskan: "' || s.sub_text || '" · ' || s.task_title END,
      'icon', CASE WHEN s.days_left IS NOT NULL AND s.days_left < 0 THEN 'exclamation-triangle'
                   WHEN s.days_left IS NOT NULL AND s.days_left <= 2 THEN 'clock'
                   ELSE 'diagram-3' END,
      'color', CASE WHEN s.days_left IS NOT NULL AND s.days_left < 0 THEN 'danger' ELSE 'warning' END,
      'time', s.sort_time
    ) AS item, s.sort_time
    FROM (
      SELECT st."id" AS subtask_id, st."taskId" AS task_id,
        coalesce(nullif(st."text", ''), 'Subtask') AS sub_text,
        coalesce(nullif(t."title", ''), 'Task') AS task_title,
        CASE WHEN public.projectflow_safe_date(st."dueDate") IS NOT NULL
             THEN (public.projectflow_safe_date(st."dueDate") - current_date)::integer
             ELSE NULL END AS days_left,
        coalesce(nullif(st."updatedAt", ''), nullif(st."createdAt", ''), nullif(st."dueDate", ''), '') AS sort_time
      FROM projectflow_import."Subtasks" st
      JOIN projectflow_import."Tasks" t ON t."id" = st."taskId"
      WHERE lower(coalesce(st."isCompleted", 'false')) <> 'true'
        AND lower(coalesce(t."status", '')) <> 'done'
        AND lower(v_user.username) = ANY(public.projectflow_assignee_usernames(st."assignedUsernames", st."assignedTo"))
        AND public.projectflow_subtask_visible_to_user(v_user, st."id")
    ) s

    UNION ALL

    -- 3. Update progres Task/Subtask: menunggu konfirmasi Koordinator/Supervisor/Manager ATAU perlu revisi Teknisi
    SELECT CASE WHEN n.state->>'state' = 'pending' THEN jsonb_build_object(
      'type', 'task-progress-review', 'taskId', n."taskId", 'targetTitle', coalesce(nullif(n."targetTitle", ''), t."title"),
      'projectName', coalesce(p."name", ''), 'targetType', coalesce(n."targetType", ''), 'nextReviewerUsername', coalesce(n.state->>'nextReviewerUsername', ''),
      'message', 'Update progres "' || coalesce(nullif(n."targetTitle", ''), t."title") || '" · ' || coalesce(p."name", 'proyek') || ' menunggu konfirmasi ' ||
        CASE n.state->>'nextStage' WHEN 'coordinator' THEN 'Koordinator / PJ task' WHEN 'manager' THEN 'Manager proyek' WHEN 'manager_auto' THEN 'PIC Manager' ELSE 'Supervisor proyek' END || '.',
      'icon', 'clipboard-check', 'color', 'warning', 'time', coalesce(n."createdAt", ''))
      ELSE jsonb_build_object(
        'type', 'task-progress-revision', 'taskId', n."taskId", 'targetTitle', coalesce(nullif(n."targetTitle", ''), t."title"),
        'projectName', coalesce(p."name", ''), 'targetType', coalesce(n."targetType", ''),
        'message', 'Update progres "' || coalesce(nullif(n."targetTitle", ''), t."title") || '" perlu revisi: ' || coalesce(n.state->'review'->>'comment', ''),
        'icon', 'arrow-counterclockwise', 'color', 'danger', 'time', coalesce(n.state->'review'->>'createdAt', n."createdAt", '')) END AS item,
      coalesce(n.state->'review'->>'createdAt', n."createdAt", '') AS sort_time
    FROM (
      SELECT latest.*, public.projectflow_task_progress_state(latest."id") AS state
      FROM (
        SELECT DISTINCT ON (u."taskId", u."targetType", u."targetId") u.*
        FROM projectflow_import."TaskProgressUpdates" u
        ORDER BY u."taskId", u."targetType", u."targetId", u."createdAt" DESC, u."id" DESC
      ) latest
    ) n
    JOIN projectflow_import."Tasks" t ON t."id" = n."taskId"
    LEFT JOIN projectflow_import."Projects" p ON p."id" = t."projectId"
    WHERE public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'my-tasks')
      AND public.projectflow_task_visible_to_user(v_user, t."id")
      AND (n."targetType" <> 'subtask' OR public.projectflow_subtask_visible_to_user(v_user, n."targetId"))
      AND ((n.state->>'state' = 'pending' AND lower(n.state->>'nextReviewerUsername') = lower(v_user.username))
        OR (n.state->>'state' = 'revision' AND lower(n."submittedByUsername") = lower(v_user.username)))

    UNION ALL

    -- 4. Job Order ditugaskan / aktif / revisi untuk PIC Teknisi
    SELECT jsonb_build_object(
      'type', CASE j."status" WHEN 'assigned' THEN 'job-order-assigned' WHEN 'revision' THEN 'job-order-revision' ELSE 'job-order-active' END,
      'jobOrderId', j."id", 'jobOrderNo', coalesce(j."jobOrderNo", ''), 'title', coalesce(j."title", 'Pekerjaan'),
      'scheduledDate', coalesce(j."scheduledDate", ''), 'finishDate', coalesce(j."finishDate", j."scheduledDate", ''),
      'startTime', coalesce(j."startTime", ''), 'targetTime', coalesce(j."targetTime", ''), 'status', coalesce(j."status", ''),
      'progress', coalesce(j."progress", '0'), 'priority', coalesce(j."priority", ''),
      'message', CASE j."status" WHEN 'assigned' THEN 'Job Order baru ' || coalesce(j."jobOrderNo", '') || ' · ' || coalesce(j."title", 'Pekerjaan') || ' menunggu dikerjakan.'
        WHEN 'revision' THEN 'Job Order ' || coalesce(j."jobOrderNo", '') || ' · ' || coalesce(j."title", 'Pekerjaan') || ' dikembalikan untuk revisi.'
        ELSE 'Job Order ' || coalesce(j."jobOrderNo", '') || ' · ' || coalesce(j."title", 'Pekerjaan') || ' masih dalam pengerjaan.' END,
      'icon', CASE WHEN j."status" = 'revision' THEN 'arrow-counterclockwise' ELSE 'clipboard2-check' END,
      'color', CASE WHEN j."status" = 'revision' THEN 'danger' ELSE 'warning' END,
      'time', coalesce(j."updatedAt", j."createdAt", '')) AS item,
      coalesce(j."updatedAt", j."createdAt", '') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders')
      AND lower(v_user.username) = ANY(public.projectflow_assignee_usernames(j."assignedUsernames", j."assignedTo"))
      AND j."status" IN ('assigned', 'in-progress', 'revision')

    UNION ALL

    -- 5. Job Order menunggu approval Approver / Koordinator / Manager
    SELECT jsonb_build_object(
      'type', 'job-order-approval', 'jobOrderId', j."id", 'jobOrderNo', coalesce(j."jobOrderNo", ''), 'title', coalesce(j."title", 'Pekerjaan'),
      'message', 'Hasil Job Order ' || coalesce(j."jobOrderNo", '') || ' · ' || coalesce(j."title", 'Pekerjaan') || ' dari PIC ' || coalesce(j."assignedTo", '') || ' menunggu persetujuan Anda.',
      'icon', 'clipboard-check', 'color', 'warning', 'time', coalesce(j."updatedAt", j."createdAt", '')) AS item,
      coalesce(j."updatedAt", j."createdAt", '') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders')
      AND lower(j."status") = 'awaiting-job-approval'
      AND (('admin' = ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername", v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name))

    UNION ALL

    -- 6A. Material & Tools: Permintaan baru menunggu cek stok Warehouse
    SELECT jsonb_build_object(
      'type', 'material-warehouse-review', 'requestGroupId', m.grp_id,
      'message', 'Permintaan ' || CASE WHEN m.item_type = 'tool' THEN 'Tools' ELSE 'Material' END || ' baru (' || m.sample_item || ') perlu cek stok Warehouse.',
      'icon', 'box-seam', 'color', 'warning', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."itemType", 'material') AS item_type,
        coalesce(nullif(mat."itemName", ''), 'Barang') AS sample_item,
        coalesce(mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" IN ('warehouse-review', 'requested')
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."updatedAt", mat."createdAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'warehouse'])
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6B. Material & Tools: Menunggu persetujuan Koordinator
    SELECT jsonb_build_object(
      'type', 'material-coordinator-review', 'requestGroupId', m.grp_id,
      'message', 'Permintaan ' || CASE WHEN m.item_type = 'tool' THEN 'Tools' ELSE 'Material' END || ' (' || m.sample_item || ') menunggu persetujuan Koordinator.',
      'icon', 'person-check', 'color', 'warning', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."itemType", 'material') AS item_type,
        coalesce(nullif(mat."itemName", ''), 'Barang') AS sample_item,
        coalesce(mat."requestedBy", '') AS req_by,
        coalesce(mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" = 'coordinator-review'
        AND public.projectflow_material_request_visible(v_user, mat)
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."updatedAt", mat."createdAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'coordinator'])
      AND lower(m.req_by) NOT IN (lower(coalesce(v_user.legacy_user_id, '')), lower(coalesce(v_user.username, '')))
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6C. Material & Tools: Menunggu persetujuan Supervisor
    SELECT jsonb_build_object(
      'type', 'material-supervisor-review', 'requestGroupId', m.grp_id,
      'message', 'Permintaan ' || CASE WHEN m.item_type = 'tool' THEN 'Tools' ELSE 'Material' END || ' (' || m.sample_item || ') menunggu persetujuan Supervisor.',
      'icon', 'shield-check', 'color', 'warning', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."itemType", 'material') AS item_type,
        coalesce(nullif(mat."itemName", ''), 'Barang') AS sample_item,
        coalesce(mat."requestedBy", '') AS req_by,
        coalesce(mat."coordinatorApprovedBy", '') AS coord_by,
        coalesce(mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" = 'supervisor-review'
        AND public.projectflow_material_request_visible(v_user, mat)
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."updatedAt", mat."createdAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'supervisor'])
      AND lower(m.req_by) NOT IN (lower(coalesce(v_user.legacy_user_id, '')), lower(coalesce(v_user.username, '')))
      AND lower(m.coord_by) NOT IN (lower(coalesce(v_user.legacy_user_id, '')), lower(coalesce(v_user.username, '')))
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6D. Material & Tools: PR siap disetujui & diterbitkan PO oleh Manager
    SELECT jsonb_build_object(
      'type', 'material-pr-approval', 'requestGroupId', m.grp_id,
      'message', 'Purchase Request ' || coalesce(nullif(m.pr_ref, ''), '(' || m.sample_item || ')') || ' menunggu persetujuan Manager & penerbitan PO.',
      'icon', 'file-earmark-check', 'color', 'warning', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."purchaseRequestReference", '') AS pr_ref,
        coalesce(nullif(mat."itemName", ''), 'Barang') AS sample_item,
        coalesce(mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" = 'purchase-request'
        AND coalesce(mat."coordinatorApprovedBy", '') <> ''
        AND coalesce(mat."supervisorApprovedBy", '') <> ''
        AND coalesce(mat."purchaseOrderReference", '') = ''
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."updatedAt", mat."createdAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'project_manager'])
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6E. Material & Tools: PO terbit / menunggu validasi kedatangan di Warehouse
    SELECT jsonb_build_object(
      'type', 'material-po-receiving', 'requestGroupId', m.grp_id,
      'message', CASE WHEN m.resolution = 'followup-delivery'
                      THEN 'Tindak lanjut Manager: tunggu pengiriman susulan ' || coalesce(nullif(m.po_ref, ''), 'PO') || ' (' || m.sample_item || ').'
                      ELSE 'PO ' || coalesce(nullif(m.po_ref, ''), '') || ' (' || m.sample_item || ') sudah terbit — menunggu penerimaan barang di Warehouse.' END,
      'icon', 'truck', 'color', 'warning', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."purchaseOrderReference", '') AS po_ref,
        coalesce(nullif(mat."itemName", ''), 'Barang') AS sample_item,
        coalesce(mat."receiptResolution", '') AS resolution,
        coalesce(mat."receiptResolvedAt", mat."purchaseOrderAt", mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" IN ('purchase-order', 'partially-received')
        AND coalesce(mat."receiptResolution", '') <> 'pending-manager'
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."updatedAt", mat."createdAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'warehouse'])
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6F. Material & Tools: Penerimaan PO tidak sesuai — perlu tindak lanjut Manager
    SELECT jsonb_build_object(
      'type', 'material-receipt-issue',
      'requestGroupId', m.grp_id,
      'poReference', m.po_ref,
      'message', 'Penerimaan ' || coalesce(nullif(m.po_ref, ''), 'PO') || ' tidak sesuai (' ||
        CASE m.issue_type WHEN 'wrong-item' THEN 'salah item' WHEN 'damaged' THEN 'barang rusak' ELSE 'jumlah kurang' END ||
        ') — perlu tindak lanjut Manager.',
      'icon', 'exclamation-octagon',
      'color', 'danger',
      'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId", ''), mat."id"))
        coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        coalesce(mat."purchaseOrderReference", '') AS po_ref,
        coalesce(mat."receiptIssueType", 'shortage') AS issue_type,
        coalesce(mat."receivedAt", mat."updatedAt", mat."createdAt", '') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."receiptResolution" = 'pending-manager'
        AND mat."status" IN ('partially-received', 'purchase-order', 'purchase-request-approved')
      ORDER BY coalesce(nullif(mat."requestGroupId", ''), mat."id"), coalesce(mat."receivedAt", mat."updatedAt", '') DESC
    ) m
    WHERE (v_roles && ARRAY['admin', 'project_manager'])
      AND public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')

    UNION ALL

    -- 6G. Material & Tools: Siap Serah Terima (untuk Warehouse & untuk Pemohon/Teknisi)
    SELECT jsonb_build_object(
      'type', 'material-ready-handover', 'requestGroupId', m.grp_id,
      'message', CASE WHEN (v_roles && ARRAY['warehouse'])
                      THEN CASE WHEN m.item_type = 'tool' THEN 'Tools (' || m.sample_item || ') siap dipinjamkan ke pemohon.'
                                ELSE 'Material (' || m.sample_item || ') siap diserahterimakan ke pemohon.' END
                      ELSE CASE WHEN m.item_type = 'tool' THEN 'Tools Anda (' || m.sample_item || ') sudah siap diambil di Warehouse.'
                                ELSE 'Material Anda (' || m.sample_item || ') sudah siap diambil di Warehouse.' END END,
      'icon', 'bag-check', 'color', 'success', 'time', m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT coalesce(nullif(mat."requestGroupId", ''), mat."id") AS grp_id,
        max(coalesce(mat."itemType", 'material')) AS item_type,
        max(coalesce(nullif(mat."itemName", ''), 'Barang')) AS sample_item,
        max(coalesce(mat."requestedBy", '')) AS req_by,
        max(coalesce(mat."updatedAt", mat."createdAt", '')) AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."status" <> 'rejected'
      GROUP BY coalesce(nullif(mat."requestGroupId", ''), mat."id")
      HAVING bool_and(mat."status" = 'ready-for-handover')
    ) m
    WHERE public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials')
      AND ((v_roles && ARRAY['warehouse'])
           OR lower(m.req_by) IN (lower(coalesce(v_user.legacy_user_id, '')), lower(coalesce(v_user.username, ''))))

    UNION ALL

    -- 7A. Pesan diskusi/chat baru di Task / Subtask (24 jam terakhir dari user lain)
    SELECT jsonb_build_object(
      'type', 'task-chat', 'taskId', c."taskId",
      'message', 'Diskusi baru di Task "' || coalesce(nullif(t."title", ''), 'Task') || '" dari ' || coalesce(sender.full_name, 'Tim') || ': ' || left(coalesce(c."comment", ''), 80),
      'icon', 'chat-dots', 'color', 'warning', 'time', coalesce(c."createdAt", '')
    ) AS item, coalesce(c."createdAt", '') AS sort_time
    FROM (
      SELECT DISTINCT ON (cm."taskId") cm.*
      FROM projectflow_import."Comments" cm
      WHERE cm."userId" <> coalesce(v_user.legacy_user_id, '')
        AND cm."createdAt" ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
        AND public.projectflow_safe_timestamptz(cm."createdAt") >= v_since_chat
      ORDER BY cm."taskId", cm."createdAt" DESC
    ) c
    JOIN projectflow_import."Tasks" t ON t."id" = c."taskId"
    LEFT JOIN public.projectflow_app_users sender ON sender.legacy_user_id = c."userId"
    WHERE public.projectflow_task_visible_to_user(v_user, t."id")
      AND (
        lower(v_user.username) = ANY(public.projectflow_assignee_usernames(t."assignedUsernames", t."assignedTo"))
        OR lower(coalesce(t."coordinator", '')) = lower(v_user.username)
        OR EXISTS (SELECT 1 FROM projectflow_import."Subtasks" st WHERE st."taskId" = t."id" AND lower(v_user.username) = ANY(public.projectflow_assignee_usernames(st."assignedUsernames", st."assignedTo")))
      )

    UNION ALL

    -- 7B. Pesan diskusi/chat baru di Job Order (24 jam terakhir dari user lain; createdAt bertipe timestamptz)
    SELECT jsonb_build_object(
      'type', 'job-order-chat', 'jobOrderId', jm."jobOrderId", 'jobOrderNo', coalesce(j."jobOrderNo", ''),
      'message', 'Chat baru di ' || coalesce(nullif(j."jobOrderNo", ''), 'Job Order') || ' dari ' || coalesce(nullif(jm."fullName", ''), jm."username", 'Tim') || ': ' || left(coalesce(jm."message", ''), 80),
      'icon', 'chat-dots', 'color', 'warning',
      'time', coalesce(to_char(jm."createdAt" AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), '')
    ) AS item,
      coalesce(to_char(jm."createdAt" AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), '') AS sort_time
    FROM (
      SELECT DISTINCT ON (m."jobOrderId") m.*
      FROM projectflow_import."JobOrderMessages" m
      WHERE lower(coalesce(m."username", '')) <> lower(coalesce(v_user.username, ''))
        AND m."createdAt" >= v_since_chat
      ORDER BY m."jobOrderId", m."createdAt" DESC
    ) jm
    JOIN projectflow_import."JobOrders" j ON j."id" = jm."jobOrderId"
    WHERE public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders')
      AND (
        lower(v_user.username) = ANY(public.projectflow_assignee_usernames(j."assignedUsernames", j."assignedTo"))
        OR public.projectflow_job_order_approver_is(j."approverUsername", v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name)
        OR lower(coalesce(j."issuedBy", '')) = lower(v_user.username)
      )
  )
  SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC), '[]'::jsonb) INTO v_items FROM notifications;

  IF public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'job-orders') THEN
    SELECT count(*)::integer INTO v_job_active FROM projectflow_import."JobOrders" j
    WHERE lower(v_user.username) = ANY(public.projectflow_assignee_usernames(j."assignedUsernames", j."assignedTo"))
      AND j."status" IN ('assigned', 'in-progress', 'revision');
    SELECT count(*)::integer INTO v_job_pending FROM projectflow_import."JobOrders" j
    WHERE lower(j."status") = 'awaiting-job-approval'
      AND (('admin' = ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername", v_user.username, v_user.legacy_user_id, v_user.email, v_user.full_name));
    v_result := v_items || jsonb_build_array(jsonb_build_object('type', 'job-order-count', 'count', v_job_active + v_job_pending));
  ELSE
    v_result := v_items;
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_get_notifications(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_notifications(jsonb) TO authenticated;

COMMIT;
