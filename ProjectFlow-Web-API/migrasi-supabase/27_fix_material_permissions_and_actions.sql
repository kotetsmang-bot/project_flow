-- 27_fix_material_permissions_and_actions.sql
-- Perbaikan regresi akses & approval Material/Tools dari migrasi 21_material_receipt_bapb.sql,
-- visibilitas Warehouse, dan izin pembuatan ide R&D oleh role 'rnd'.
-- Mempertahankan penuh fitur BAPB, mismatch handling, serah terima, peminjaman, & pengembalian tools.

CREATE OR REPLACE FUNCTION public.projectflow_material_request_line_visible(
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
  v_roles text[];
  v_status text;
  v_user_id text;
  v_username text;
  v_requester text;
  v_project_context boolean;
  v_prior_approver boolean;
  v_warehouse_stage boolean;
  v_coordinator_stage boolean;
  v_supervisor_stage boolean;
  v_manager_stage boolean;
  v_purchase numeric := 0;
  v_received numeric := 0;
  v_issued numeric := 0;
  v_returned numeric := 0;
BEGIN
  IF p_user.auth_user_id IS NULL OR coalesce(p_material."id", '') = '' THEN
    RETURN false;
  END IF;

  v_roles := public.projectflow_role_list(p_user.role, p_user.additional_roles);
  v_status := lower(trim(coalesce(p_material."status", '')));
  v_user_id := lower(trim(coalesce(p_user.legacy_user_id, '')));
  v_username := lower(trim(coalesce(p_user.username, '')));
  v_requester := lower(trim(coalesce(p_material."requestedBy", '')));

  -- Requesters retain access to their own transaction and its history.
  IF v_requester <> '' AND v_requester IN (v_user_id, v_username) THEN
    RETURN true;
  END IF;

  -- A reviewer who already made a decision may still inspect that transaction.
  v_prior_approver := EXISTS (
    SELECT 1
    FROM unnest(ARRAY[
      p_material."confirmedBy", p_material."coordinatorApprovedBy", p_material."supervisorApprovedBy",
      p_material."approvalRejectionBy", p_material."purchaseRequestApprovedBy", p_material."purchaseOrderBy",
      p_material."receivedBy", p_material."handoverBy", p_material."toolIssuedBy", p_material."toolReturnedBy",
      p_material."supervisorVerifiedBy", p_material."coordinatorVerifiedBy", p_material."receiptResolvedBy"
    ]) AS approver(user_id)
    WHERE lower(trim(coalesce(approver.user_id, ''))) IN (v_user_id, v_username)
      AND lower(trim(coalesce(approver.user_id, ''))) <> ''
  );
  IF v_prior_approver THEN
    RETURN true;
  END IF;

  v_project_context := coalesce(p_material."jobOrderId", '') <> '' OR (
    coalesce(p_material."projectId", '') <> '' AND
    public.projectflow_material_can_access_project(p_user, p_material."projectId")
  );

  IF coalesce(nullif(trim(p_material."purchaseQuantity"), ''), '0') ~ '^[0-9]+([.][0-9]+)?$' THEN
    v_purchase := coalesce(nullif(trim(p_material."purchaseQuantity"), ''), '0')::numeric;
  END IF;
  IF coalesce(nullif(trim(p_material."receivedQuantity"), ''), '0') ~ '^[0-9]+([.][0-9]+)?$' THEN
    v_received := coalesce(nullif(trim(p_material."receivedQuantity"), ''), '0')::numeric;
  END IF;
  IF coalesce(nullif(trim(p_material."toolIssuedQuantity"), ''), '0') ~ '^[0-9]+([.][0-9]+)?$' THEN
    v_issued := coalesce(nullif(trim(p_material."toolIssuedQuantity"), ''), '0')::numeric;
  END IF;
  IF coalesce(nullif(trim(p_material."toolReturnedQuantity"), ''), '0') ~ '^[0-9]+([.][0-9]+)?$' THEN
    v_returned := coalesce(nullif(trim(p_material."toolReturnedQuantity"), ''), '0')::numeric;
  END IF;

  v_warehouse_stage := (
    v_status IN ('warehouse-review', 'requested')
    AND lower(trim(coalesce(p_material."warehouseStatus", 'pending'))) IN ('', 'pending')
    AND coalesce(p_material."confirmedBy", '') = ''
  ) OR (
    v_status IN ('purchase-order', 'purchase-request-approved', 'partially-received')
    AND (v_purchase > v_received OR coalesce(p_material."receiptIssueType", '') <> '')
  ) OR v_status = 'ready-for-handover' OR (
    lower(coalesce(p_material."itemType", '')) = 'tool' AND v_issued > v_returned
  );
  IF v_warehouse_stage AND 'warehouse' = ANY(v_roles) THEN
    RETURN true;
  END IF;

  v_coordinator_stage := v_status = 'coordinator-review' OR (
    v_status IN ('purchase-verification', 'purchase-needed')
    AND coalesce(p_material."coordinatorVerifiedBy", '') = ''
  );
  IF v_coordinator_stage AND 'coordinator' = ANY(v_roles) AND (
    v_status = 'coordinator-review' OR v_project_context
  ) THEN
    RETURN true;
  END IF;

  v_supervisor_stage := v_status = 'supervisor-review' OR (
    v_status IN ('purchase-verification', 'purchase-needed')
    AND coalesce(p_material."supervisorVerifiedBy", '') = ''
  );
  IF v_supervisor_stage AND 'supervisor' = ANY(v_roles) AND v_project_context THEN
    RETURN true;
  END IF;

  v_manager_stage := v_status IN ('purchase-request', 'purchase-approved', 'purchase-request-approved')
    OR coalesce(p_material."receiptResolution", '') = 'pending-manager';
  IF v_manager_stage AND v_roles && ARRAY['project_manager', 'admin'] AND v_project_context THEN
    RETURN true;
  END IF;

  RETURN false;
END;
$$;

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
  IF v_roles && ARRAY['warehouse', 'coordinator', 'supervisor', 'project_manager', 'director', 'admin'] THEN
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

CREATE OR REPLACE FUNCTION public.projectflow_material_action(p_action text, p_args jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_id text := coalesce(p_args->>0, '');
  v_record projectflow_import."Materials"%ROWTYPE;
  v_item projectflow_import."Materials"%ROWTYPE;
  v_group text; v_short text; v_ids text[]; v_receiving_ids text[]; v_returned_ids text[] := ARRAY[]::text[];
  v_now text := to_char(now() AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_qty_arg jsonb; v_quantity_map jsonb; v_entry jsonb; v_results jsonb := '[]'::jsonb;
  v_decision text; v_note text; v_reference text; v_recipient text; v_condition text;
  v_verifier text; v_other text; v_other_done boolean;
  v_status text; v_next_status text; v_stage text; v_pr text; v_po text; v_ref text;
  v_requested numeric; v_available numeric; v_purchase numeric; v_prior numeric; v_quantity numeric; v_issued numeric; v_returned numeric;
  v_patch jsonb;
  v_changed integer := 0; v_complete boolean := true; v_has_purchase boolean := false;
  v_meta jsonb; v_physical_receiver text; v_receipt_source text; v_issue_type text; v_issue_note text;
  v_resolution text; v_has_mismatch boolean := false; v_bapb_ref text; v_any_ready boolean := false;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'materials') THEN
    RAISE EXCEPTION 'Menu Material & Tools Tracker belum diaktifkan untuk akun ini.' USING ERRCODE = '42501';
  END IF;
  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF v_id = '' THEN RAISE EXCEPTION 'Nomor pengajuan tidak valid.'; END IF;
  SELECT * INTO v_record FROM projectflow_import."Materials"
  WHERE "id" = v_id OR "requestGroupId" = v_id
  ORDER BY "createdAt", "id" LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Permintaan material atau tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user, v_record) THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses ke pengajuan ini.' USING ERRCODE = '42501';
  END IF;
  v_group := coalesce(nullif(v_record."requestGroupId", ''), v_record."id");
  v_short := upper(left(regexp_replace(v_group, '[^A-Za-z0-9]', '', 'g'), 8));
  SELECT array_agg(m."id" ORDER BY m."createdAt", m."id") INTO v_ids
  FROM projectflow_import."Materials" m
  WHERE coalesce(nullif(m."requestGroupId", ''), m."id") = v_group;
  IF coalesce(array_length(v_ids, 1), 0) = 0 THEN
    RAISE EXCEPTION 'Daftar barang pada pengajuan tidak ditemukan.';
  END IF;

  IF p_action = 'confirmMaterialAvailability' THEN
    IF NOT (v_roles && ARRAY['admin', 'warehouse']) THEN
      RAISE EXCEPTION 'Hanya Warehouse yang dapat mengonfirmasi ketersediaan stok.' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (
      SELECT 1 FROM projectflow_import."Materials" m
      WHERE m."id" = ANY(v_ids)
        AND m."status" NOT IN ('warehouse-review', 'requested', 'available', 'partial', 'purchase-needed', 'purchase-verification', 'received', 'partially-received')
    ) THEN
      RAISE EXCEPTION 'Pengajuan sudah melewati tahap pemeriksaan Warehouse.';
    END IF;
    IF jsonb_typeof(p_args->1) = 'string' THEN
      v_qty_arg := p_args->2;
      v_note := coalesce(p_args->>3, '');
    ELSE
      v_qty_arg := p_args->1;
      v_note := coalesce(p_args->>2, '');
    END IF;
    v_quantity_map := public.projectflow_material_quantity_map(v_ids, v_qty_arg, 'jumlah tersedia');
    v_has_purchase := false;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
      v_quantity := (v_quantity_map->>v_id)::numeric;
      v_requested := coalesce(nullif(v_item."quantity", '')::numeric, 0);
      IF v_quantity < 0 OR v_quantity > v_requested THEN
        RAISE EXCEPTION 'Jumlah tersedia harus antara nol dan jumlah yang diminta untuk %.', v_item."itemName";
      END IF;
      v_purchase := greatest(0, v_requested - v_quantity);
      IF v_purchase > 0 THEN v_has_purchase := true; END IF;
      v_patch := jsonb_build_object(
        'warehouseStatus', CASE WHEN v_quantity >= v_requested THEN 'available' WHEN v_quantity > 0 THEN 'partial' ELSE 'purchase-needed' END,
        'warehouseAvailableQuantity', v_quantity::text,
        'purchaseQuantity', v_purchase::text,
        'warehouseNote', v_note,
        'confirmedBy', v_user.legacy_user_id,
        'confirmedAt', v_now,
        'status', 'coordinator-review',
        'coordinatorApprovedBy', '', 'coordinatorApprovedAt', '', 'coordinatorApprovalNote', '',
        'supervisorApprovedBy', '', 'supervisorApprovedAt', '', 'supervisorApprovalNote', '',
        'approvalRejectionBy', '', 'approvalRejectionAt', '', 'approvalRejectionNote', '',
        'purchaseRequestApprovedBy', '', 'purchaseRequestApprovedAt', '',
        'purchaseRequestReference', '',
        'provisionalPurchaseRequestReference', CASE WHEN v_purchase > 0 THEN 'PR-S-ATAP-' || v_short ELSE '' END,
        'purchaseOrderReference', '', 'purchaseOrderBy', '', 'purchaseOrderAt', '',
        'purchaseVerificationStatus', CASE WHEN v_purchase > 0 THEN 'provisional' ELSE 'not-required' END,
        'supervisorVerifiedBy', '', 'supervisorVerifiedAt', '', 'supervisorVerificationNote', '',
        'coordinatorVerifiedBy', '', 'coordinatorVerifiedAt', '', 'coordinatorVerificationNote', '',
        'receivedQuantity', '0', 'receivedBy', '', 'receivedAt', '',
        'handoverRecipientName', '', 'handoverBy', '', 'handoverAt', '',
        'handoverNote', '', 'handoverDocumentReference', '',
        'updatedAt', v_now
      );
      PERFORM public.projectflow_material_patch_line(v_id, v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Warehouse mengonfirmasi ketersediaan untuk ' || array_length(v_ids, 1) || ' jenis barang.');
    RETURN jsonb_build_object(
      'success', true,
      'status', 'coordinator-review',
      'requestGroupId', v_group,
      'message', 'Pemeriksaan Warehouse selesai. Pengajuan menunggu persetujuan Koordinator dan Supervisor.'
    );

  ELSIF p_action = 'reviewMaterialRequest' THEN
    v_decision := lower(trim(coalesce(p_args->>1, '')));
    IF v_decision IN ('approve', 'approved') THEN
      v_decision := 'approved';
    ELSIF v_decision IN ('reject', 'rejected') THEN
      v_decision := 'rejected';
    ELSE
      RAISE EXCEPTION 'Pilih keputusan persetujuan yang valid.';
    END IF;
    v_note := trim(coalesce(p_args->>2, ''));
    SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Barang pada pengajuan tidak ditemukan.'; END IF;
    IF v_item."requestedBy" = v_user.legacy_user_id THEN
      RAISE EXCEPTION 'Pemohon tidak dapat menyetujui atau menolak permintaannya sendiri.' USING ERRCODE = '42501';
    END IF;
    IF v_decision = 'rejected' AND v_note = '' THEN
      RAISE EXCEPTION 'Catatan wajib diisi saat menolak kebutuhan.';
    END IF;

    IF v_item."status" = 'coordinator-review' THEN
      IF NOT (v_roles && ARRAY['admin', 'coordinator']) THEN
        RAISE EXCEPTION 'Hanya Koordinator yang dapat memproses tahap ini.' USING ERRCODE = '42501';
      END IF;
      v_stage := 'coordinator';
      v_next_status := CASE WHEN v_decision = 'approved' THEN 'supervisor-review' ELSE 'rejected' END;
      IF v_decision = 'rejected' THEN
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', 'rejected',
          'approvalRejectionBy', v_user.legacy_user_id,
          'approvalRejectionAt', v_now,
          'approvalRejectionNote', v_note,
          'coordinatorApprovalNote', v_note,
          'updatedAt', v_now
        ));
      ELSE
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', 'supervisor-review',
          'coordinatorApprovedBy', v_user.legacy_user_id,
          'coordinatorApprovedAt', v_now,
          'coordinatorApprovalNote', v_note,
          'updatedAt', v_now
        ));
      END IF;
    ELSIF v_item."status" = 'supervisor-review' THEN
      IF NOT (v_roles && ARRAY['admin', 'supervisor']) THEN
        RAISE EXCEPTION 'Hanya Supervisor yang dapat memproses tahap ini.' USING ERRCODE = '42501';
      END IF;
      IF v_decision = 'approved' THEN
        IF coalesce(v_item."coordinatorApprovedBy", '') = '' THEN
          RAISE EXCEPTION 'Persetujuan Koordinator harus tercatat sebelum Supervisor.';
        END IF;
        IF v_item."coordinatorApprovedBy" = v_user.legacy_user_id THEN
          RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus dilakukan oleh dua pengguna berbeda.' USING ERRCODE = '42501';
        END IF;
      END IF;
      v_stage := 'supervisor';
      v_has_purchase := coalesce(nullif(v_item."purchaseQuantity", '')::numeric, 0) > 0;
      v_next_status := CASE
        WHEN v_decision = 'rejected' THEN 'rejected'
        WHEN v_has_purchase THEN 'purchase-request'
        ELSE 'ready-for-handover'
      END;
      IF v_decision = 'rejected' THEN
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', 'rejected',
          'approvalRejectionBy', v_user.legacy_user_id,
          'approvalRejectionAt', v_now,
          'approvalRejectionNote', v_note,
          'supervisorApprovalNote', v_note,
          'updatedAt', v_now
        ));
      ELSE
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', v_next_status,
          'supervisorApprovedBy', v_user.legacy_user_id,
          'supervisorApprovedAt', v_now,
          'supervisorApprovalNote', v_note,
          'purchaseRequestReference', '',
          'purchaseVerificationStatus', CASE WHEN v_has_purchase THEN 'provisional' ELSE 'not-required' END,
          'updatedAt', v_now
        ));
      END IF;
    ELSE
      RAISE EXCEPTION 'Permintaan ini tidak menunggu persetujuan role Anda.' USING ERRCODE = '42501';
    END IF;

    SELECT bool_and(m."status" IN ('purchase-request', 'ready-for-handover', 'rejected')) INTO v_complete
    FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids);
    IF coalesce(v_complete, false) THEN
      SELECT count(*) > 0 INTO v_has_purchase
      FROM projectflow_import."Materials" m
      WHERE m."id" = ANY(v_ids)
        AND m."status" = 'purchase-request'
        AND coalesce(nullif(m."purchaseQuantity", '')::numeric, 0) > 0;
      IF v_has_purchase THEN
        v_pr := coalesce(nullif(v_record."purchaseRequestReference", ''), 'PR-ATAP-' || v_short);
        UPDATE projectflow_import."Materials"
        SET "purchaseRequestReference" = v_pr,
            "purchaseVerificationStatus" = 'final',
            "updatedAt" = v_now
        WHERE "id" = ANY(v_ids) AND "status" = 'purchase-request';
      END IF;
    END IF;

    PERFORM public.projectflow_material_log(
      v_user.legacy_user_id,
      'update',
      v_group,
      CASE WHEN v_decision = 'approved' THEN 'Menyetujui' ELSE 'Menolak' END || ' satu jenis barang pada tahap ' || v_stage || '.'
    );
    RETURN jsonb_build_object(
      'success', true,
      'id', v_id,
      'requestGroupId', v_group,
      'status', v_next_status,
      'purchaseRequestReference', coalesce(v_pr, ''),
      'message', CASE
        WHEN v_decision = 'approved' AND v_stage = 'coordinator' THEN 'Barang disetujui Koordinator dan diteruskan ke Supervisor.'
        WHEN v_decision = 'approved' AND v_next_status = 'ready-for-handover' THEN 'Barang disetujui Supervisor dan siap diserahterimakan dari Warehouse.'
        WHEN v_decision = 'approved' THEN 'Barang disetujui Supervisor dan masuk daftar PR final.'
        ELSE 'Keputusan penolakan berhasil disimpan.'
      END
    );

  ELSIF p_action = 'verifyMaterialPurchase' THEN
    v_verifier := lower(trim(coalesce(p_args->>1, '')));
    IF v_verifier IN ('supervisor', 'coordinator') THEN
      v_note := coalesce(p_args->>2, '');
    ELSE
      v_note := coalesce(p_args->>1, '');
      IF 'coordinator' = ANY(v_roles) AND coalesce(v_record."coordinatorVerifiedBy", '') = '' THEN
        v_verifier := 'coordinator';
      ELSIF 'supervisor' = ANY(v_roles) THEN
        v_verifier := 'supervisor';
      END IF;
    END IF;
    IF v_verifier NOT IN ('supervisor', 'coordinator') OR NOT (v_verifier = ANY(v_roles) OR 'admin' = ANY(v_roles)) THEN
      RAISE EXCEPTION 'Pilih verifikasi sesuai role Supervisor atau Koordinator Anda.' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."status" NOT IN ('purchase-verification', 'purchase-needed')) THEN
      RAISE EXCEPTION 'Permintaan tidak sedang menunggu verifikasi pembelian.';
    END IF;
    v_other := CASE WHEN v_verifier = 'supervisor' THEN 'coordinator' ELSE 'supervisor' END;
    IF (v_verifier = 'supervisor' AND coalesce(v_record."supervisorVerifiedBy", '') <> '')
       OR (v_verifier = 'coordinator' AND coalesce(v_record."coordinatorVerifiedBy", '') <> '') THEN
      RAISE EXCEPTION 'Verifikasi role ini sudah tercatat.';
    END IF;
    IF (v_other = 'supervisor' AND v_record."supervisorVerifiedBy" = v_user.legacy_user_id)
       OR (v_other = 'coordinator' AND v_record."coordinatorVerifiedBy" = v_user.legacy_user_id) THEN
      RAISE EXCEPTION 'Verifikasi Supervisor dan Koordinator harus dilakukan oleh dua pengguna berbeda.';
    END IF;
    v_other_done := CASE WHEN v_other = 'supervisor' THEN coalesce(v_record."supervisorVerifiedBy", '') <> '' ELSE coalesce(v_record."coordinatorVerifiedBy", '') <> '' END;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id;
      v_patch := jsonb_build_object(
        'purchaseQuantity', coalesce(nullif(v_item."purchaseQuantity", ''), (coalesce(nullif(v_item."quantity", '')::numeric, 0) - coalesce(nullif(v_item."warehouseAvailableQuantity", '')::numeric, 0))::text),
        'purchaseVerificationStatus', CASE WHEN v_other_done THEN 'verified' WHEN v_verifier = 'supervisor' THEN 'waiting-coordinator' ELSE 'waiting-supervisor' END,
        'status', CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,
        'updatedAt', v_now
      );
      IF v_verifier = 'supervisor' THEN
        v_patch := v_patch || jsonb_build_object('supervisorVerifiedBy', v_user.legacy_user_id, 'supervisorVerifiedAt', v_now, 'supervisorVerificationNote', v_note);
      ELSE
        v_patch := v_patch || jsonb_build_object('coordinatorVerifiedBy', v_user.legacy_user_id, 'coordinatorVerifiedAt', v_now, 'coordinatorVerificationNote', v_note);
      END IF;
      PERFORM public.projectflow_material_patch_line(v_id, v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Verifikasi pembelian oleh ' || v_verifier || CASE WHEN v_other_done THEN '; verifikasi lengkap.' ELSE '.' END);
    RETURN jsonb_build_object(
      'success', true,
      'status', CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,
      'message', CASE WHEN v_other_done THEN 'Verifikasi lengkap. Permintaan menunggu Purchase Order Manager.' ELSE 'Verifikasi tersimpan; menunggu role ' || v_other || '.' END
    );

  ELSIF p_action IN ('createMaterialPurchaseOrder', 'approveMaterialPurchaseRequest') THEN
    IF NOT (v_roles && ARRAY['admin', 'project_manager']) THEN
      RAISE EXCEPTION 'Hanya Manager yang dapat menyetujui PR dan menerbitkan PO.' USING ERRCODE = '42501';
    END IF;
    v_reference := trim(coalesce(p_args->>1, ''));
    IF p_action = 'createMaterialPurchaseOrder' THEN
      IF v_record."status" <> 'purchase-approved' THEN
        RAISE EXCEPTION 'PO data lama hanya dapat dibuat setelah verifikasi Koordinator dan Supervisor selesai.';
      END IF;
      v_po := coalesce(nullif(v_reference, ''), 'PO-ATAP-' || v_short);
      PERFORM public.projectflow_material_patch_group(v_group, jsonb_build_object('status', 'purchase-order', 'purchaseOrderReference', v_po, 'purchaseOrderBy', v_user.legacy_user_id, 'purchaseOrderAt', v_now, 'updatedAt', v_now));
      v_pr := coalesce(nullif(v_record."purchaseRequestReference", ''), 'PR-ATAP-' || v_short);
    ELSE
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."status" IN ('warehouse-review', 'requested', 'coordinator-review', 'supervisor-review', 'purchase-order')) THEN
        RAISE EXCEPTION 'PR diproses setelah keputusan Koordinator dan Supervisor lengkap.';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."status" = 'purchase-request' AND coalesce(nullif(m."purchaseQuantity", '')::numeric, 0) > 0) THEN
        RAISE EXCEPTION 'Tidak ada barang yang disetujui untuk dibeli.';
      END IF;
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."status" = 'purchase-request' AND (coalesce(m."coordinatorApprovedBy", '') = '' OR coalesce(m."supervisorApprovedBy", '') = '')) THEN
        RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus lengkap.';
      END IF;
      v_pr := coalesce(nullif(v_record."purchaseRequestReference", ''), 'PR-ATAP-' || v_short);
      v_po := coalesce(nullif(v_reference, ''), 'PO-ATAP-' || v_short);
      UPDATE projectflow_import."Materials"
      SET "status" = 'purchase-order',
          "purchaseRequestApprovedBy" = v_user.legacy_user_id,
          "purchaseRequestApprovedAt" = v_now,
          "purchaseRequestReference" = v_pr,
          "purchaseOrderReference" = v_po,
          "purchaseOrderBy" = v_user.legacy_user_id,
          "purchaseOrderAt" = v_now,
          "updatedAt" = v_now
      WHERE "id" = ANY(v_ids) AND "status" = 'purchase-request';
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Memproses PR ' || v_pr || ' dan PO ' || v_po || '.');
    RETURN jsonb_build_object('success', true, 'status', 'purchase-order', 'reference', v_po, 'purchaseRequestReference', v_pr, 'requestGroupId', v_group, 'message', 'PR/PO berhasil dicatat untuk pengajuan ini.');

  ELSIF p_action = 'markMaterialReceived' THEN
    IF NOT (v_roles && ARRAY['admin', 'warehouse']) THEN
      RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat penerimaan barang.' USING ERRCODE = '42501';
    END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids
    FROM projectflow_import."Materials" m
    WHERE m."id" = ANY(v_ids) AND m."status" IN ('purchase-request-approved', 'purchase-order', 'partially-received');
    IF coalesce(array_length(v_receiving_ids, 1), 0) = 0 THEN
      RAISE EXCEPTION 'Barang hanya dapat diterima setelah PR disetujui Manager dan PO terbit.';
    END IF;
    v_quantity_map := public.projectflow_material_quantity_map(v_receiving_ids, p_args->1, 'jumlah diterima kumulatif');
    v_note := trim(coalesce(p_args->>2, ''));
    v_meta := CASE WHEN jsonb_typeof(p_args->3) = 'object' THEN p_args->3 ELSE '{}'::jsonb END;
    v_physical_receiver := trim(coalesce(v_meta->>'physicalReceiver', ''));
    v_receipt_source := trim(coalesce(v_meta->>'source', ''));
    v_issue_type := lower(trim(coalesce(v_meta->>'issueType', '')));
    v_issue_note := trim(coalesce(v_meta->>'issueNote', v_note));
    IF v_issue_type NOT IN ('', 'shortage', 'wrong-item', 'damaged') THEN
      RAISE EXCEPTION 'Jenis ketidaksesuaian penerimaan tidak valid.';
    END IF;
    IF v_issue_type <> '' AND v_issue_note = '' THEN
      RAISE EXCEPTION 'Catatan kendala wajib diisi jika barang tidak sesuai.';
    END IF;
    v_bapb_ref := coalesce(nullif(v_record."receiptReference", ''), 'BAPB-ATAP-' || v_short);
    v_complete := true;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
      v_quantity := (v_quantity_map->>v_id)::numeric;
      v_prior := coalesce(nullif(v_item."receivedQuantity", '')::numeric, 0);
      v_purchase := coalesce(nullif(v_item."purchaseQuantity", '')::numeric, 0);
      IF v_quantity < v_prior OR v_quantity > v_purchase THEN
        RAISE EXCEPTION 'Jumlah penerimaan kumulatif tidak valid untuk %.', v_item."itemName";
      END IF;
      v_requested := coalesce(nullif(v_item."quantity", '')::numeric, 0);
      v_available := coalesce(nullif(v_item."warehouseAvailableQuantity", '')::numeric, 0);
      IF v_quantity < v_purchase OR v_issue_type <> '' THEN v_has_mismatch := true; END IF;
      v_status := CASE WHEN (v_available + v_quantity >= v_requested) AND v_issue_type = '' THEN 'ready-for-handover' ELSE 'partially-received' END;
      IF v_quantity > v_prior OR v_issue_type <> '' OR v_physical_receiver <> '' OR v_receipt_source <> '' THEN
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', v_status,
          'warehouseStatus', CASE WHEN v_status = 'ready-for-handover' THEN 'available' WHEN v_available + v_quantity > 0 THEN 'partial' ELSE 'purchase-needed' END,
          'receivedQuantity', v_quantity::text,
          'receivedBy', v_user.legacy_user_id,
          'receivedAt', v_now,
          'warehouseNote', CASE WHEN v_note <> '' THEN v_note ELSE coalesce(v_item."warehouseNote", '') END,
          'receiptReference', v_bapb_ref,
          'receiptReceivedByPhysical', CASE WHEN v_physical_receiver <> '' THEN v_physical_receiver ELSE coalesce(v_item."receiptReceivedByPhysical", '') END,
          'receiptSource', CASE WHEN v_receipt_source <> '' THEN v_receipt_source ELSE coalesce(v_item."receiptSource", '') END,
          'receiptIssueType', CASE WHEN v_status = 'ready-for-handover' THEN '' WHEN v_issue_type <> '' THEN v_issue_type WHEN v_quantity < v_purchase THEN 'shortage' ELSE '' END,
          'receiptIssueNote', CASE WHEN v_status = 'ready-for-handover' THEN '' ELSE v_issue_note END,
          'receiptResolution', CASE WHEN v_status = 'ready-for-handover' THEN '' ELSE 'pending-manager' END,
          'updatedAt', v_now
        ));
        v_changed := v_changed + 1;
      END IF;
      IF v_status <> 'ready-for-handover' THEN v_complete := false; END IF;
    END LOOP;
    IF v_changed = 0 THEN
      RAISE EXCEPTION 'Masukkan penerimaan baru atau laporkan kendala penerimaan untuk setidaknya satu barang.';
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group,
      CASE WHEN v_complete THEN 'Warehouse memvalidasi penerimaan PO lengkap (' || v_bapb_ref || ').'
           ELSE 'Warehouse melaporkan ketidaksesuaian penerimaan PO (' || v_bapb_ref || '): ' || coalesce(nullif(v_issue_note, ''), 'jumlah kurang') || '.' END);
    RETURN jsonb_build_object(
      'success', true,
      'status', CASE WHEN v_complete THEN 'ready-for-handover' ELSE 'partially-received' END,
      'reference', v_bapb_ref,
      'requestGroupId', v_group,
      'message', CASE WHEN v_complete THEN 'Penerimaan barang PO lengkap dan siap diserahterimakan. Dokumen BAPB siap dicetak.'
                      ELSE 'Penerimaan tidak sesuai / parsial dicatat. Notifikasi tindak lanjut telah dikirim ke Manager.' END
    );

  ELSIF p_action = 'resolveMaterialReceiptIssue' THEN
    IF NOT (v_roles && ARRAY['admin', 'project_manager']) THEN
      RAISE EXCEPTION 'Hanya Manager yang dapat menentukan tindak lanjut ketidaksesuaian penerimaan PO.' USING ERRCODE = '42501';
    END IF;
    v_resolution := lower(trim(coalesce(p_args->>1, '')));
    v_note := trim(coalesce(p_args->>2, ''));
    IF v_resolution NOT IN ('followup-delivery', 'closed-short-refund') THEN
      RAISE EXCEPTION 'Pilihan tindak lanjut tidak valid.';
    END IF;
    IF v_note = '' THEN RAISE EXCEPTION 'Catatan keputusan tindak lanjut wajib diisi.'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids
    FROM projectflow_import."Materials" m
    WHERE m."id" = ANY(v_ids) AND m."status" IN ('purchase-request-approved', 'purchase-order', 'partially-received');
    IF coalesce(array_length(v_receiving_ids, 1), 0) = 0 THEN
      RAISE EXCEPTION 'Tidak ada barang bermasalah / parsial yang perlu ditindaklanjuti pada pengajuan ini.';
    END IF;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
      v_available := coalesce(nullif(v_item."warehouseAvailableQuantity", '')::numeric, 0);
      v_quantity := coalesce(nullif(v_item."receivedQuantity", '')::numeric, 0);
      IF v_resolution = 'followup-delivery' THEN
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'receiptResolution', 'followup-delivery',
          'receiptResolutionNote', v_note,
          'receiptResolvedBy', v_user.legacy_user_id,
          'receiptResolvedAt', v_now,
          'updatedAt', v_now
        ));
      ELSE
        v_status := CASE WHEN (v_available + v_quantity) > 0 THEN 'ready-for-handover' ELSE 'rejected' END;
        IF v_status = 'ready-for-handover' THEN v_any_ready := true; END IF;
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'status', v_status,
          'warehouseStatus', CASE WHEN v_status = 'ready-for-handover' THEN 'available' ELSE 'rejected' END,
          'receiptResolution', 'closed-short-refund',
          'receiptResolutionNote', v_note,
          'receiptResolvedBy', v_user.legacy_user_id,
          'receiptResolvedAt', v_now,
          'updatedAt', v_now
        ));
      END IF;
      v_changed := v_changed + 1;
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group,
      CASE WHEN v_resolution = 'followup-delivery' THEN 'Manager memutuskan komplain / tunggu pengiriman susulan: ' || v_note
           ELSE 'Manager menutup sisa PO (Refund / Batal sebagian): ' || v_note END);
    RETURN jsonb_build_object(
      'success', true,
      'resolution', v_resolution,
      'requestGroupId', v_group,
      'message', CASE WHEN v_resolution = 'followup-delivery' THEN 'Tindak lanjut dicatat: menunggu pengiriman susulan / komplain.'
                      WHEN v_any_ready THEN 'Sisa PO ditutup (Refund/Batal sebagian). Barang yang sudah diterima kini siap diserahterimakan.'
                      ELSE 'Sisa PO ditutup (Refund/Batal). Pengajuan ditandai selesai tanpa serah terima.' END
    );

  ELSIF p_action = 'recordMaterialHandover' THEN
    IF NOT (v_roles && ARRAY['admin', 'warehouse']) THEN
      RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat serah terima.' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."itemType" = 'tool') THEN
      RAISE EXCEPTION 'Gunakan pencatatan peminjaman untuk tools.';
    END IF;
    IF EXISTS (
      SELECT 1 FROM projectflow_import."Materials" m
      WHERE m."id" = ANY(v_ids) AND m."status" <> 'rejected'
        AND (m."status" <> 'ready-for-handover' OR (coalesce(m."receiptResolution", '') <> 'closed-short-refund' AND coalesce(nullif(m."warehouseAvailableQuantity", '')::numeric, 0) + coalesce(nullif(m."receivedQuantity", '')::numeric, 0) < coalesce(nullif(m."quantity", '')::numeric, 0)))
    ) THEN
      RAISE EXCEPTION 'Serah terima menunggu seluruh barang yang disetujui lengkap.';
    END IF;
    v_recipient := trim(coalesce(p_args->>1, v_record."handoverRecipientName", v_record."requestedBy", ''));
    v_note := trim(coalesce(p_args->>2, ''));
    IF v_recipient = '' THEN RAISE EXCEPTION 'Nama penerima wajib diisi.'; END IF;
    v_ref := coalesce(nullif(v_record."handoverDocumentReference", ''), 'ST-ATAP-' || v_short);
    UPDATE projectflow_import."Materials"
    SET "status" = 'handed-over',
        "handoverRecipientName" = v_recipient,
        "handoverBy" = v_user.legacy_user_id,
        "handoverAt" = v_now,
        "handoverNote" = v_note,
        "handoverDocumentReference" = v_ref,
        "updatedAt" = v_now
    WHERE "id" = ANY(v_ids) AND "status" <> 'rejected';
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Warehouse menyerahkan material kepada ' || v_recipient || '.');
    RETURN jsonb_build_object('success', true, 'status', 'handed-over', 'reference', v_ref, 'requestGroupId', v_group, 'message', 'Serah terima material dicatat.');

  ELSIF p_action = 'recordToolIssue' THEN
    IF NOT (v_roles && ARRAY['admin', 'warehouse']) THEN
      RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat peminjaman tools.' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."itemType" <> 'tool') THEN
      RAISE EXCEPTION 'Peminjaman hanya tersedia untuk pengajuan tools.';
    END IF;
    IF EXISTS (
      SELECT 1 FROM projectflow_import."Materials" m
      WHERE m."id" = ANY(v_ids) AND m."status" <> 'rejected'
        AND (m."status" <> 'ready-for-handover' OR (coalesce(m."receiptResolution", '') <> 'closed-short-refund' AND coalesce(nullif(m."warehouseAvailableQuantity", '')::numeric, 0) + coalesce(nullif(m."receivedQuantity", '')::numeric, 0) < coalesce(nullif(m."quantity", '')::numeric, 0)) OR coalesce(nullif(m."toolIssuedQuantity", '')::numeric, 0) > coalesce(nullif(m."toolReturnedQuantity", '')::numeric, 0))
    ) THEN
      RAISE EXCEPTION 'Seluruh tools harus tersedia dan belum memiliki pinjaman aktif.';
    END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."status" <> 'rejected';
    v_quantity_map := public.projectflow_material_quantity_map(v_receiving_ids, p_args->1, 'jumlah pinjaman');
    v_note := coalesce(p_args->>2, '');
    v_recipient := trim(coalesce(p_args->>3, v_record."handoverRecipientName", v_record."requestedBy", ''));
    IF v_recipient = '' THEN RAISE EXCEPTION 'Nama peminjam wajib diisi.'; END IF;
    v_ref := coalesce(nullif(v_record."handoverDocumentReference", ''), 'PMJ-ATAP-' || v_short);
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
      v_quantity := (v_quantity_map->>v_id)::numeric;
      v_requested := CASE WHEN coalesce(v_item."receiptResolution", '') = 'closed-short-refund'
        THEN coalesce(nullif(v_item."warehouseAvailableQuantity", '')::numeric, 0) + coalesce(nullif(v_item."receivedQuantity", '')::numeric, 0)
        ELSE coalesce(nullif(v_item."quantity", '')::numeric, 0) END;
      IF v_quantity <> v_requested THEN
        RAISE EXCEPTION 'Peminjaman harus mencakup jumlah penuh yang siap diserahkan untuk %.', v_item."itemName";
      END IF;
      PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
        'status', 'handed-over',
        'toolIssuedQuantity', (coalesce(nullif(v_item."toolIssuedQuantity", '')::numeric, 0) + v_quantity)::text,
        'toolLoanStatus', 'loaned',
        'toolIssuedBy', v_user.legacy_user_id,
        'toolIssuedAt', v_now,
        'handoverRecipientName', v_recipient,
        'handoverBy', v_user.legacy_user_id,
        'handoverAt', v_now,
        'handoverNote', v_note,
        'handoverDocumentReference', v_ref,
        'updatedAt', v_now
      ));
      INSERT INTO projectflow_import."ToolTransactions" ("id", "materialId", "itemName", "itemCode", "unit", "projectId", "jobOrderId", "taskId", "subtaskId", "transactionType", "quantity", "condition", "note", "actorId", "createdAt")
      VALUES (gen_random_uuid()::text, v_item."id", v_item."itemName", v_item."itemCode", v_item."unit", v_item."projectId", v_item."jobOrderId", v_item."taskId", v_item."subtaskId", 'issued', v_quantity::text, '', v_note, v_user.legacy_user_id, v_now);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Warehouse meminjamkan tools kepada ' || v_recipient || '.');
    RETURN jsonb_build_object('success', true, 'reference', v_ref, 'requestGroupId', v_group, 'message', 'Peminjaman tools berhasil dicatat.');

  ELSIF p_action = 'recordToolReturn' THEN
    IF NOT (v_roles && ARRAY['admin', 'warehouse']) THEN
      RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat pengembalian tools.' USING ERRCODE = '42501';
    END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id" = ANY(v_ids) AND m."itemType" <> 'tool') THEN
      RAISE EXCEPTION 'Pengembalian hanya tersedia untuk pengajuan tools.';
    END IF;
    IF jsonb_typeof(p_args->1) = 'array' THEN
      FOR v_entry IN SELECT value FROM jsonb_array_elements(p_args->1) LOOP
        v_id := coalesce(v_entry->>'id', v_entry->>'itemId', v_entry->>'materialId', '');
        IF v_id = '' OR NOT (v_id = ANY(v_ids)) OR v_id = ANY(v_returned_ids) THEN
          RAISE EXCEPTION 'Daftar pengembalian berisi barang yang tidak termasuk pengajuan atau duplikat.';
        END IF;
        v_returned_ids := array_append(v_returned_ids, v_id);
        SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id" = v_id FOR UPDATE;
        BEGIN v_quantity := (v_entry->>'quantity')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah pengembalian tidak valid.'; END;
        v_condition := coalesce(v_entry->>'condition', '');
        v_note := coalesce(v_entry->>'note', '');
        v_issued := coalesce(nullif(v_item."toolIssuedQuantity", '')::numeric, 0);
        v_returned := coalesce(nullif(v_item."toolReturnedQuantity", '')::numeric, 0);
        IF v_quantity IS NULL OR v_quantity::text IN ('NaN', 'Infinity', '-Infinity') OR v_quantity <= 0 OR v_quantity > v_issued - v_returned THEN
          RAISE EXCEPTION 'Jumlah pengembalian melebihi tools yang masih dipinjam atau tidak valid.';
        END IF;
        IF v_condition NOT IN ('good', 'damaged', 'lost') OR (v_condition IN ('damaged', 'lost') AND trim(v_note) = '') THEN
          RAISE EXCEPTION 'Kondisi harus valid dan catatan wajib diisi untuk barang rusak/hilang.';
        END IF;
        v_returned := v_returned + v_quantity;
        v_status := CASE WHEN v_condition = 'lost' THEN 'lost' WHEN v_returned >= v_issued THEN 'returned' ELSE 'partially-returned' END;
        PERFORM public.projectflow_material_patch_line(v_id, jsonb_build_object(
          'toolReturnedQuantity', v_returned::text,
          'toolLoanStatus', v_status,
          'toolReturnCondition', v_condition,
          'toolReturnNote', v_note,
          'toolReturnedBy', v_user.legacy_user_id,
          'toolReturnedAt', v_now,
          'updatedAt', v_now
        ));
        INSERT INTO projectflow_import."ToolTransactions" ("id", "materialId", "itemName", "itemCode", "unit", "projectId", "jobOrderId", "taskId", "subtaskId", "transactionType", "quantity", "condition", "note", "actorId", "createdAt")
        VALUES (gen_random_uuid()::text, v_item."id", v_item."itemName", v_item."itemCode", v_item."unit", v_item."projectId", v_item."jobOrderId", v_item."taskId", v_item."subtaskId", 'returned', v_quantity::text, v_condition, v_note, v_user.legacy_user_id, v_now);
        v_results := v_results || jsonb_build_array(jsonb_build_object('id', v_id, 'returnedQuantity', v_returned, 'loanStatus', v_status));
        v_changed := v_changed + 1;
      END LOOP;
    ELSE
      RAISE EXCEPTION 'Daftar pengembalian per item tidak valid.';
    END IF;
    IF v_changed = 0 THEN RAISE EXCEPTION 'Pilih setidaknya satu tools yang dikembalikan.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id, 'update', v_group, 'Warehouse mencatat pengembalian ' || v_changed || ' jenis tools.');
    RETURN jsonb_build_object('success', true, 'results', v_results, 'requestGroupId', v_group, 'message', 'Pengembalian tools berhasil dicatat.');

  ELSE
    RAISE EXCEPTION 'Aksi Material & Tools belum dikenal.';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_workflow_record(p_module text, p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_id text := gen_random_uuid()::text; v_now text := now()::text;
  v_project projectflow_import."Projects"%ROWTYPE; v_type text; v_title text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE = '42501'; END IF;
  v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF p_module = 'rnd' THEN
    IF NOT (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator', 'rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'rnd') THEN
      RAISE EXCEPTION 'Anda tidak memiliki izin membuat ide R&D.' USING ERRCODE = '42501';
    END IF;
    v_title := left(trim(coalesce(p_data->>'title', '')), 200);
    IF v_title = '' THEN RAISE EXCEPTION 'Judul ide R&D wajib diisi.'; END IF;
    INSERT INTO projectflow_import."RnDIntake" ("id", "title", "problemStatement", "benefit", "effortEstimate", "priority", "owner", "status", "decision", "decisionBy", "decisionAt", "decisionComment", "createdBy", "createdAt", "updatedAt")
    VALUES (v_id, v_title, left(coalesce(p_data->>'problemStatement', ''), 4000), left(coalesce(p_data->>'benefit', ''), 4000), left(coalesce(p_data->>'effortEstimate', ''), 500), coalesce(nullif(p_data->>'priority', ''), 'medium'), coalesce(nullif(p_data->>'owner', ''), v_user.username), 'submitted', 'pending', '', '', '', v_user.legacy_user_id, v_now, v_now);
    INSERT INTO projectflow_import."Activity" ("id", "userId", "action", "entity", "entityId", "details", "createdAt")
    VALUES (gen_random_uuid()::text, v_user.legacy_user_id, 'create', 'rnd', v_id, 'Membuat catatan: ' || v_title, v_now);
    RETURN jsonb_build_object('success', true, 'id', v_id, 'message', 'Catatan berhasil dibuat.');
  ELSIF p_module = 'issues' THEN
    IF NOT (v_roles && ARRAY['admin', 'project_manager', 'supervisor', 'coordinator', 'technician', 'rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role, v_user.additional_roles, 'issues') THEN
      RAISE EXCEPTION 'Anda tidak memiliki izin membuat issue/risiko.' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id" = p_data->>'projectId';
    IF NOT FOUND OR NOT (
      v_roles && ARRAY['admin', 'director', 'project_manager'] OR
      lower(coalesce(v_project."manager", '')) = lower(v_user.username) OR lower(coalesce(v_project."supervisor", '')) = lower(v_user.username) OR
      lower(v_user.username) = ANY(public.projectflow_project_member_list(v_project."members")) OR
      EXISTS (SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId" = v_project."id" AND (lower(t."assignedTo") = lower(v_user.username) OR lower(t."coordinator") = lower(v_user.username))) OR
      EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id" = s."taskId" WHERE t."projectId" = v_project."id" AND lower(s."assignedTo") = lower(v_user.username))
    ) THEN
      RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE = '42501';
    END IF;
    v_title := left(trim(coalesce(p_data->>'title', '')), 200);
    IF v_title = '' OR coalesce(p_data->>'owner', '') = '' OR coalesce(p_data->>'dueDate', '') = '' THEN
      RAISE EXCEPTION 'Issue/risiko wajib memiliki judul, PIC, dan target penyelesaian.';
    END IF;
    v_type := CASE WHEN p_data->>'recordType' = 'risk' THEN 'risk' ELSE 'issue' END;
    INSERT INTO projectflow_import."Issues" ("id", "projectId", "recordType", "title", "description", "impact", "probability", "owner", "dueDate", "status", "mitigation", "createdBy", "updatedBy", "createdAt", "updatedAt")
    VALUES (v_id, v_project."id", v_type, v_title, left(coalesce(p_data->>'description', ''), 4000), coalesce(nullif(p_data->>'impact', ''), 'medium'), coalesce(nullif(p_data->>'probability', ''), 'medium'), coalesce(nullif(p_data->>'owner', ''), v_user.username), p_data->>'dueDate', 'open', left(coalesce(p_data->>'mitigation', ''), 4000), v_user.legacy_user_id, v_user.legacy_user_id, v_now, v_now);
    INSERT INTO projectflow_import."Activity" ("id", "userId", "action", "entity", "entityId", "details", "createdAt")
    VALUES (gen_random_uuid()::text, v_user.legacy_user_id, 'create', 'issues', v_id, 'Membuat catatan: ' || v_title, v_now);
    RETURN jsonb_build_object('success', true, 'id', v_id, 'message', 'Catatan berhasil dibuat.');
  END IF;
  RAISE EXCEPTION 'Modul belum dipindahkan ke API Supabase.';
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_material_action(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_material_action(text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_create_workflow_record(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_create_workflow_record(text, jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_visible(public.projectflow_app_users, projectflow_import."Materials") FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_line_visible(public.projectflow_app_users, projectflow_import."Materials") FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';
