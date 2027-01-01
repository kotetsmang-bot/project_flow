-- Migration 21: Bukti Penerimaan Barang (BAPB), laporan ketidaksesuaian penerimaan PO,
-- tindak lanjut Manager (Komplain/Susulan atau Tutup Sisa PO/Refund), dan notifikasi Manager.
BEGIN;

ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "receiptReference" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptReceivedByPhysical" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptSource" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptIssueType" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptIssueNote" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptResolution" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptResolutionNote" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptResolvedBy" text DEFAULT '',
  ADD COLUMN IF NOT EXISTS "receiptResolvedAt" text DEFAULT '';

CREATE OR REPLACE FUNCTION public.projectflow_material_action(p_action text,p_args jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_id text:=coalesce(p_args->>0,'');
  v_record projectflow_import."Materials"%ROWTYPE;
  v_item projectflow_import."Materials"%ROWTYPE;
  v_group text; v_short text; v_ids text[]; v_receiving_ids text[]; v_returned_ids text[]:=ARRAY[]::text[];
  v_now text:=to_char(now() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_quantity_map jsonb; v_entry jsonb; v_results jsonb:='[]'::jsonb;
  v_decision text; v_note text; v_reference text; v_recipient text; v_condition text;
  v_status text; v_next_status text; v_stage text; v_pr text; v_po text; v_ref text;
  v_requested numeric; v_available numeric; v_purchase numeric; v_prior numeric; v_quantity numeric; v_issued numeric; v_returned numeric;
  v_changed integer:=0; v_complete boolean:=true; v_has_purchase boolean:=false;
  v_meta jsonb; v_physical_receiver text; v_receipt_source text; v_issue_type text; v_issue_note text;
  v_resolution text; v_has_mismatch boolean:=false; v_bapb_ref text; v_any_ready boolean:=false;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') THEN RAISE EXCEPTION 'Menu Material & Tools tidak aktif untuk akun ini.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT * INTO v_record FROM projectflow_import."Materials" WHERE "id"=v_id OR "requestGroupId"=v_id ORDER BY "createdAt","id" LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Permintaan material atau tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke pengajuan ini.' USING ERRCODE='42501'; END IF;
  v_group:=coalesce(nullif(v_record."requestGroupId",''),v_record."id");
  v_short:=upper(substr(regexp_replace(v_group,'[^A-Za-z0-9]','','g'),1,8));
  SELECT array_agg(m."id" ORDER BY m."createdAt",m."id") INTO v_ids FROM projectflow_import."Materials" m WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;

  IF p_action='confirmMaterialAvailability' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mengonfirmasi ketersediaan stok.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" NOT IN ('warehouse-review','requested','available','partial','purchase-verification','purchase-needed','received')) THEN
      RAISE EXCEPTION 'Ketersediaan stok tidak dapat diubah pada tahap ini.';
    END IF;
    v_quantity_map:=public.projectflow_material_quantity_map(v_ids,p_args->1,'stok tersedia di Warehouse'); v_note:=coalesce(p_args->>2,'');
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0); v_available:=(v_quantity_map->>v_id)::numeric;
      IF v_available<0 OR v_available>v_requested THEN RAISE EXCEPTION 'Jumlah tersedia tidak valid untuk %.',v_item."itemName"; END IF;
      v_purchase:=GREATEST(0,v_requested-v_available);
      v_status:=CASE WHEN v_purchase=0 THEN 'ready-for-handover' ELSE 'coordinator-review' END;
      IF v_purchase>0 THEN v_has_purchase:=true; END IF;
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object(
        'warehouseStatus',CASE WHEN v_purchase=0 THEN 'available' WHEN v_available>0 THEN 'partial' ELSE 'purchase-needed' END,
        'warehouseAvailableQuantity',v_available::text,'purchaseQuantity',v_purchase::text,'warehouseNote',v_note,'warehouseCheckedBy',v_user.legacy_user_id,'warehouseCheckedAt',v_now,
        'status',v_status,'coordinatorApprovedBy','','coordinatorApprovedAt','','coordinatorApprovalNote','','supervisorApprovedBy','','supervisorApprovedAt','','supervisorApprovalNote','',
        'approvalRejectionBy','','approvalRejectionAt','','approvalRejectionNote','','purchaseRequestReference','','purchaseRequestApprovedBy','','purchaseRequestApprovedAt','','updatedAt',v_now));
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mengonfirmasi ketersediaan stok.');
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_has_purchase THEN 'coordinator-review' ELSE 'ready-for-handover' END,'requestGroupId',v_group,
      'message',CASE WHEN v_has_purchase THEN 'Ketersediaan Warehouse dicatat. Barang yang kurang diteruskan ke Koordinator.' ELSE 'Seluruh barang tersedia di Warehouse dan siap diserahterimakan.' END);
  ELSIF p_action='reviewMaterialRequest' THEN
    v_decision:=lower(coalesce(p_args->>1,'')); v_note:=trim(coalesce(p_args->>2,''));
    IF v_decision NOT IN ('approve','reject') THEN RAISE EXCEPTION 'Keputusan persetujuan harus disetujui atau ditolak.'; END IF;
    IF v_decision='reject' AND v_note='' THEN RAISE EXCEPTION 'Alasan penolakan wajib diisi.'; END IF;
    SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Barang pada pengajuan tidak ditemukan.'; END IF;
    IF v_item."status"='coordinator-review' THEN
      IF NOT (v_roles && ARRAY['admin','coordinator']) THEN RAISE EXCEPTION 'Hanya Koordinator yang dapat memproses tahap ini.' USING ERRCODE='42501'; END IF;
      v_stage:='coordinator'; v_next_status:=CASE WHEN v_decision='approve' THEN 'supervisor-review' ELSE 'rejected' END;
    ELSIF v_item."status"='supervisor-review' THEN
      IF NOT (v_roles && ARRAY['admin','supervisor']) THEN RAISE EXCEPTION 'Hanya Supervisor yang dapat memproses tahap ini.' USING ERRCODE='42501'; END IF;
      IF coalesce(v_item."coordinatorApprovedBy",'')='' THEN RAISE EXCEPTION 'Persetujuan Koordinator harus diselesaikan lebih dahulu.'; END IF;
      v_stage:='supervisor'; v_next_status:=CASE WHEN v_decision='approve' THEN 'purchase-request' ELSE 'rejected' END;
    ELSE RAISE EXCEPTION 'Barang ini tidak sedang menunggu persetujuan Koordinator atau Supervisor.'; END IF;
    IF v_stage='coordinator' THEN
      PERFORM public.projectflow_material_patch_line(v_id,CASE WHEN v_decision='approve' THEN jsonb_build_object('status',v_next_status,'coordinatorApprovedBy',v_user.legacy_user_id,'coordinatorApprovedAt',v_now,'coordinatorApprovalNote',v_note,'updatedAt',v_now)
        ELSE jsonb_build_object('status','rejected','approvalRejectionBy',v_user.legacy_user_id,'approvalRejectionAt',v_now,'approvalRejectionNote',v_note,'coordinatorApprovalNote',v_note,'updatedAt',v_now) END);
    ELSE
      PERFORM public.projectflow_material_patch_line(v_id,CASE WHEN v_decision='approve' THEN jsonb_build_object('status',v_next_status,'supervisorApprovedBy',v_user.legacy_user_id,'supervisorApprovedAt',v_now,'supervisorApprovalNote',v_note,'updatedAt',v_now)
        ELSE jsonb_build_object('status','rejected','approvalRejectionBy',v_user.legacy_user_id,'approvalRejectionAt',v_now,'approvalRejectionNote',v_note,'supervisorApprovalNote',v_note,'updatedAt',v_now) END);
    END IF;
    SELECT bool_and(m."status" IN ('purchase-request','ready-for-handover','rejected')) INTO v_complete FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids);
    IF v_complete THEN
      SELECT count(*)>0 INTO v_has_purchase FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request' AND coalesce(nullif(m."purchaseQuantity",'')::numeric,0)>0;
      IF v_has_purchase THEN
        v_pr:=coalesce(nullif(v_record."purchaseRequestReference",''),'PR-ATAP-'||v_short);
        UPDATE projectflow_import."Materials" SET "purchaseRequestReference"=v_pr,"updatedAt"=v_now
          WHERE "id"=ANY(v_ids) AND "status"='purchase-request';
      END IF;
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,initcap(v_stage)||CASE WHEN v_decision='approve' THEN ' menyetujui ' ELSE ' menolak ' END||v_item."itemName"||'.');
    RETURN jsonb_build_object('success',true,'id',v_id,'requestGroupId',v_group,'status',v_next_status,'purchaseRequestReference',coalesce(v_pr,''),
      'message',CASE WHEN v_decision='approve' AND v_stage='coordinator' THEN 'Barang disetujui Koordinator dan diteruskan ke Supervisor.' WHEN v_decision='approve' THEN 'Barang disetujui Supervisor.' ELSE 'Barang ditolak.' END);
  ELSIF p_action='verifyMaterialPurchase' THEN
    IF NOT (v_roles && ARRAY['admin','coordinator','supervisor']) THEN RAISE EXCEPTION 'Hanya Koordinator atau Supervisor yang dapat memverifikasi pembelian.' USING ERRCODE='42501'; END IF;
    v_note:=coalesce(p_args->>1,'');
    IF 'coordinator'=ANY(v_roles) AND coalesce(v_record."coordinatorVerifiedBy",'')='' THEN
      PERFORM public.projectflow_material_patch_group(v_group,jsonb_build_object('coordinatorVerifiedBy',v_user.legacy_user_id,'coordinatorVerifiedAt',v_now,'coordinatorVerificationNote',v_note,'status','waiting-supervisor','updatedAt',v_now));
      v_status:='waiting-supervisor';
    ELSIF 'supervisor'=ANY(v_roles) OR 'admin'=ANY(v_roles) THEN
      IF coalesce(v_record."coordinatorVerifiedBy",'')='' THEN RAISE EXCEPTION 'Verifikasi Koordinator harus diselesaikan sebelum Supervisor.'; END IF;
      PERFORM public.projectflow_material_patch_group(v_group,jsonb_build_object('supervisorVerifiedBy',v_user.legacy_user_id,'supervisorVerifiedAt',v_now,'supervisorVerificationNote',v_note,'status','purchase-approved','updatedAt',v_now));
      v_status:='purchase-approved';
    ELSE RAISE EXCEPTION 'Verifikasi pada tahap ini belum dapat dilakukan oleh peran Anda.' USING ERRCODE='42501'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Verifikasi pembelian dicatat ('||v_status||').');
    RETURN jsonb_build_object('success',true,'status',v_status,'requestGroupId',v_group,'message','Verifikasi pembelian berhasil dicatat.');
  ELSIF p_action IN ('createMaterialPurchaseOrder','approveMaterialPurchaseRequest') THEN
    IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Manager yang dapat menyetujui PR dan menerbitkan PO.' USING ERRCODE='42501'; END IF;
    v_reference:=trim(coalesce(p_args->>1,''));
    IF p_action='createMaterialPurchaseOrder' THEN
      IF v_record."status"<>'purchase-approved' THEN RAISE EXCEPTION 'PO data lama hanya dapat dibuat setelah verifikasi Koordinator dan Supervisor selesai.'; END IF;
      v_po:=coalesce(nullif(v_reference,''),'PO-ATAP-'||v_short);
      PERFORM public.projectflow_material_patch_group(v_group,jsonb_build_object('status','purchase-order','purchaseOrderReference',v_po,'purchaseOrderBy',v_user.legacy_user_id,'purchaseOrderAt',v_now,'updatedAt',v_now));
      v_pr:=coalesce(nullif(v_record."purchaseRequestReference",''),'PR-ATAP-'||v_short);
    ELSE
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" IN ('warehouse-review','requested','coordinator-review','supervisor-review','purchase-order')) THEN RAISE EXCEPTION 'PR diproses setelah keputusan Koordinator dan Supervisor lengkap.'; END IF;
      IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request' AND coalesce(nullif(m."purchaseQuantity",'')::numeric,0)>0) THEN RAISE EXCEPTION 'Tidak ada barang yang disetujui untuk dibeli.'; END IF;
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request' AND (coalesce(m."coordinatorApprovedBy",'')='' OR coalesce(m."supervisorApprovedBy",'')='')) THEN RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus lengkap.'; END IF;
      v_pr:=coalesce(nullif(v_record."purchaseRequestReference",''),'PR-ATAP-'||v_short); v_po:=coalesce(nullif(v_reference,''),'PO-ATAP-'||v_short);
      UPDATE projectflow_import."Materials" SET "status"='purchase-order',"purchaseRequestApprovedBy"=v_user.legacy_user_id,"purchaseRequestApprovedAt"=v_now,
        "purchaseRequestReference"=v_pr,"purchaseOrderReference"=v_po,"purchaseOrderBy"=v_user.legacy_user_id,"purchaseOrderAt"=v_now,"updatedAt"=v_now
        WHERE "id"=ANY(v_ids) AND "status"='purchase-request';
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Memproses PR '||v_pr||' dan PO '||v_po||'.');
    RETURN jsonb_build_object('success',true,'status','purchase-order','reference',v_po,'purchaseRequestReference',v_pr,'requestGroupId',v_group,'message','PR/PO berhasil dicatat untuk pengajuan ini.');
  ELSIF p_action='markMaterialReceived' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat penerimaan barang.' USING ERRCODE='42501'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" IN ('purchase-request-approved','purchase-order','partially-received');
    IF coalesce(array_length(v_receiving_ids,1),0)=0 THEN RAISE EXCEPTION 'Barang hanya dapat diterima setelah PR disetujui Manager dan PO terbit.'; END IF;
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah diterima kumulatif');
    v_note:=trim(coalesce(p_args->>2,''));
    v_meta:=CASE WHEN jsonb_typeof(p_args->3)='object' THEN p_args->3 ELSE '{}'::jsonb END;
    v_physical_receiver:=trim(coalesce(v_meta->>'physicalReceiver',''));
    v_receipt_source:=trim(coalesce(v_meta->>'source',''));
    v_issue_type:=lower(trim(coalesce(v_meta->>'issueType','')));
    v_issue_note:=trim(coalesce(v_meta->>'issueNote',v_note));
    IF v_issue_type NOT IN ('','shortage','wrong-item','damaged') THEN RAISE EXCEPTION 'Jenis ketidaksesuaian penerimaan tidak valid.'; END IF;
    IF v_issue_type<>'' AND v_issue_note='' THEN RAISE EXCEPTION 'Catatan kendala wajib diisi jika barang tidak sesuai.'; END IF;
    v_bapb_ref:=coalesce(nullif(v_record."receiptReference",''),'BAPB-ATAP-'||v_short);
    v_complete:=true;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_prior:=coalesce(nullif(v_item."receivedQuantity",'')::numeric,0); v_purchase:=coalesce(nullif(v_item."purchaseQuantity",'')::numeric,0);
      IF v_quantity<v_prior OR v_quantity>v_purchase THEN RAISE EXCEPTION 'Jumlah penerimaan kumulatif tidak valid untuk %.',v_item."itemName"; END IF;
      v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0); v_available:=coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0);
      IF v_quantity < v_purchase OR v_issue_type<>'' THEN v_has_mismatch:=true; END IF;
      v_status:=CASE WHEN (v_available+v_quantity>=v_requested) AND v_issue_type='' THEN 'ready-for-handover' ELSE 'partially-received' END;
      IF v_quantity>v_prior OR v_issue_type<>'' OR v_physical_receiver<>'' OR v_receipt_source<>'' THEN
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object(
          'status',v_status,
          'warehouseStatus',CASE WHEN v_status='ready-for-handover' THEN 'available' WHEN v_available+v_quantity>0 THEN 'partial' ELSE 'purchase-needed' END,
          'receivedQuantity',v_quantity::text,
          'receivedBy',v_user.legacy_user_id,
          'receivedAt',v_now,
          'warehouseNote',CASE WHEN v_note<>'' THEN v_note ELSE coalesce(v_item."warehouseNote",'') END,
          'receiptReference',v_bapb_ref,
          'receiptReceivedByPhysical',CASE WHEN v_physical_receiver<>'' THEN v_physical_receiver ELSE coalesce(v_item."receiptReceivedByPhysical",'') END,
          'receiptSource',CASE WHEN v_receipt_source<>'' THEN v_receipt_source ELSE coalesce(v_item."receiptSource",'') END,
          'receiptIssueType',CASE WHEN v_status='ready-for-handover' THEN '' WHEN v_issue_type<>'' THEN v_issue_type WHEN v_quantity<v_purchase THEN 'shortage' ELSE '' END,
          'receiptIssueNote',CASE WHEN v_status='ready-for-handover' THEN '' ELSE v_issue_note END,
          'receiptResolution',CASE WHEN v_status='ready-for-handover' THEN '' ELSE 'pending-manager' END,
          'updatedAt',v_now));
        v_changed:=v_changed+1;
      END IF;
      IF v_status<>'ready-for-handover' THEN v_complete:=false; END IF;
    END LOOP;
    IF v_changed=0 THEN RAISE EXCEPTION 'Masukkan penerimaan baru atau laporkan kendala penerimaan untuk setidaknya satu barang.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,
      CASE WHEN v_complete THEN 'Warehouse memvalidasi penerimaan PO lengkap ('||v_bapb_ref||').'
           ELSE 'Warehouse melaporkan ketidaksesuaian penerimaan PO ('||v_bapb_ref||'): '||coalesce(nullif(v_issue_note,''),'jumlah kurang')||'.' END);
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_complete THEN 'ready-for-handover' ELSE 'partially-received' END,'reference',v_bapb_ref,'requestGroupId',v_group,
      'message',CASE WHEN v_complete THEN 'Penerimaan barang PO lengkap dan siap diserahterimakan. Dokumen BAPB siap dicetak.'
                     ELSE 'Penerimaan tidak sesuai / parsial dicatat. Notifikasi tindak lanjut telah dikirim ke Manager.' END);
  ELSIF p_action='resolveMaterialReceiptIssue' THEN
    IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Manager yang dapat menentukan tindak lanjut ketidaksesuaian penerimaan PO.' USING ERRCODE='42501'; END IF;
    v_resolution:=lower(trim(coalesce(p_args->>1,'')));
    v_note:=trim(coalesce(p_args->>2,''));
    IF v_resolution NOT IN ('followup-delivery','closed-short-refund') THEN RAISE EXCEPTION 'Pilihan tindak lanjut tidak valid.'; END IF;
    IF v_note='' THEN RAISE EXCEPTION 'Catatan keputusan tindak lanjut wajib diisi.'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m
      WHERE m."id"=ANY(v_ids) AND m."status" IN ('purchase-request-approved','purchase-order','partially-received');
    IF coalesce(array_length(v_receiving_ids,1),0)=0 THEN RAISE EXCEPTION 'Tidak ada barang bermasalah / parsial yang perlu ditindaklanjuti pada pengajuan ini.'; END IF;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_available:=coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0);
      v_quantity:=coalesce(nullif(v_item."receivedQuantity",'')::numeric,0);
      IF v_resolution='followup-delivery' THEN
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object(
          'receiptResolution','followup-delivery',
          'receiptResolutionNote',v_note,
          'receiptResolvedBy',v_user.legacy_user_id,
          'receiptResolvedAt',v_now,
          'updatedAt',v_now));
      ELSE
        v_status:=CASE WHEN (v_available+v_quantity)>0 THEN 'ready-for-handover' ELSE 'rejected' END;
        IF v_status='ready-for-handover' THEN v_any_ready:=true; END IF;
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object(
          'status',v_status,
          'warehouseStatus',CASE WHEN v_status='ready-for-handover' THEN 'available' ELSE 'rejected' END,
          'receiptResolution','closed-short-refund',
          'receiptResolutionNote',v_note,
          'receiptResolvedBy',v_user.legacy_user_id,
          'receiptResolvedAt',v_now,
          'updatedAt',v_now));
      END IF;
      v_changed:=v_changed+1;
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,
      CASE WHEN v_resolution='followup-delivery' THEN 'Manager memutuskan komplain / tunggu pengiriman susulan: '||v_note
           ELSE 'Manager menutup sisa PO (Refund / Batal sebagian): '||v_note END);
    RETURN jsonb_build_object('success',true,'resolution',v_resolution,'requestGroupId',v_group,
      'message',CASE WHEN v_resolution='followup-delivery' THEN 'Tindak lanjut dicatat: menunggu pengiriman susulan / komplain.'
                     WHEN v_any_ready THEN 'Sisa PO ditutup (Refund/Batal sebagian). Barang yang sudah diterima kini siap diserahterimakan.'
                     ELSE 'Sisa PO ditutup (Refund/Batal). Pengajuan ditandai selesai tanpa serah terima.' END);
  ELSIF p_action='recordMaterialHandover' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat serah terima.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"='tool') THEN RAISE EXCEPTION 'Gunakan pencatatan peminjaman untuk tools.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR (coalesce(m."receiptResolution",'')<>'closed-short-refund' AND coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0)))) THEN RAISE EXCEPTION 'Serah terima menunggu seluruh barang yang disetujui lengkap.'; END IF;
    v_recipient:=trim(coalesce(p_args->>1,v_record."handoverRecipientName",v_record."requestedBy",'')); v_note:=trim(coalesce(p_args->>2,''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama penerima wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'ST-ATAP-'||v_short);
    UPDATE projectflow_import."Materials" SET "status"='handed-over',"handoverRecipientName"=v_recipient,"handoverBy"=v_user.legacy_user_id,"handoverAt"=v_now,"handoverNote"=v_note,"handoverDocumentReference"=v_ref,"updatedAt"=v_now WHERE "id"=ANY(v_ids) AND "status"<>'rejected';
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse menyerahkan material kepada '||v_recipient||'.');
    RETURN jsonb_build_object('success',true,'status','handed-over','reference',v_ref,'requestGroupId',v_group,'message','Serah terima material dicatat.');
  ELSIF p_action='recordToolIssue' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat peminjaman tools.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"<>'tool') THEN RAISE EXCEPTION 'Peminjaman hanya tersedia untuk pengajuan tools.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR (coalesce(m."receiptResolution",'')<>'closed-short-refund' AND coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0)) OR coalesce(nullif(m."toolIssuedQuantity",'')::numeric,0)>coalesce(nullif(m."toolReturnedQuantity",'')::numeric,0))) THEN RAISE EXCEPTION 'Seluruh tools harus tersedia dan belum memiliki pinjaman aktif.'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected';
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah pinjaman'); v_note:=coalesce(p_args->>2,''); v_recipient:=trim(coalesce(p_args->>3,v_record."handoverRecipientName",v_record."requestedBy",''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama peminjam wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'PMJ-ATAP-'||v_short);
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric;
      v_requested:=CASE WHEN coalesce(v_item."receiptResolution",'')='closed-short-refund'
        THEN coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(v_item."receivedQuantity",'')::numeric,0)
        ELSE coalesce(nullif(v_item."quantity",'')::numeric,0) END;
      IF v_quantity<>v_requested THEN RAISE EXCEPTION 'Peminjaman harus mencakup jumlah penuh yang siap diserahkan untuk %.',v_item."itemName"; END IF;
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','handed-over','toolIssuedQuantity',(coalesce(nullif(v_item."toolIssuedQuantity",'')::numeric,0)+v_quantity)::text,'toolLoanStatus','loaned','toolIssuedBy',v_user.legacy_user_id,'toolIssuedAt',v_now,'handoverRecipientName',v_recipient,'handoverBy',v_user.legacy_user_id,'handoverAt',v_now,'handoverNote',v_note,'handoverDocumentReference',v_ref,'updatedAt',v_now));
      INSERT INTO projectflow_import."ToolTransactions" ("id","materialId","itemName","itemCode","unit","projectId","jobOrderId","taskId","subtaskId","transactionType","quantity","condition","note","actorId","createdAt")
        VALUES (gen_random_uuid()::text,v_item."id",v_item."itemName",v_item."itemCode",v_item."unit",v_item."projectId",v_item."jobOrderId",v_item."taskId",v_item."subtaskId",'issued',v_quantity::text,'',v_note,v_user.legacy_user_id,v_now);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse meminjamkan tools kepada '||v_recipient||'.');
    RETURN jsonb_build_object('success',true,'reference',v_ref,'requestGroupId',v_group,'message','Peminjaman tools berhasil dicatat.');
  ELSIF p_action='recordToolReturn' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat pengembalian tools.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"<>'tool') THEN RAISE EXCEPTION 'Pengembalian hanya tersedia untuk pengajuan tools.'; END IF;
    IF jsonb_typeof(p_args->1)='array' THEN
      FOR v_entry IN SELECT value FROM jsonb_array_elements(p_args->1) LOOP
        v_id:=coalesce(v_entry->>'id',v_entry->>'itemId',v_entry->>'materialId','');
        IF v_id='' OR NOT (v_id=ANY(v_ids)) OR v_id=ANY(v_returned_ids) THEN RAISE EXCEPTION 'Daftar pengembalian berisi barang yang tidak termasuk pengajuan atau duplikat.'; END IF;
        v_returned_ids:=array_append(v_returned_ids,v_id);
        SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
        BEGIN v_quantity:=(v_entry->>'quantity')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah pengembalian tidak valid.'; END;
        v_condition:=coalesce(v_entry->>'condition',''); v_note:=coalesce(v_entry->>'note','');
        v_issued:=coalesce(nullif(v_item."toolIssuedQuantity",'')::numeric,0); v_returned:=coalesce(nullif(v_item."toolReturnedQuantity",'')::numeric,0);
        IF v_quantity IS NULL OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_quantity<=0 OR v_quantity>v_issued-v_returned THEN RAISE EXCEPTION 'Jumlah pengembalian melebihi tools yang masih dipinjam atau tidak valid.'; END IF;
        IF v_condition NOT IN ('good','damaged','lost') OR (v_condition IN ('damaged','lost') AND trim(v_note)='') THEN RAISE EXCEPTION 'Kondisi harus valid dan catatan wajib diisi untuk barang rusak/hilang.'; END IF;
        v_returned:=v_returned+v_quantity; v_status:=CASE WHEN v_condition='lost' THEN 'lost' WHEN v_returned>=v_issued THEN 'returned' ELSE 'partially-returned' END;
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('toolReturnedQuantity',v_returned::text,'toolLoanStatus',v_status,'toolReturnCondition',v_condition,'toolReturnNote',v_note,'toolReturnedBy',v_user.legacy_user_id,'toolReturnedAt',v_now,'updatedAt',v_now));
        INSERT INTO projectflow_import."ToolTransactions" ("id","materialId","itemName","itemCode","unit","projectId","jobOrderId","taskId","subtaskId","transactionType","quantity","condition","note","actorId","createdAt")
          VALUES (gen_random_uuid()::text,v_item."id",v_item."itemName",v_item."itemCode",v_item."unit",v_item."projectId",v_item."jobOrderId",v_item."taskId",v_item."subtaskId",'returned',v_quantity::text,v_condition,v_note,v_user.legacy_user_id,v_now);
        v_results:=v_results||jsonb_build_array(jsonb_build_object('id',v_id,'returnedQuantity',v_returned,'loanStatus',v_status)); v_changed:=v_changed+1;
      END LOOP;
    ELSE
      RAISE EXCEPTION 'Daftar pengembalian per item tidak valid.';
    END IF;
    IF v_changed=0 THEN RAISE EXCEPTION 'Pilih setidaknya satu tools yang dikembalikan.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mencatat pengembalian '||v_changed||' jenis tools.');
    RETURN jsonb_build_object('success',true,'results',v_results,'requestGroupId',v_group,'message','Pengembalian tools berhasil dicatat.');
  ELSE
    RAISE EXCEPTION 'Aksi Material & Tools belum dikenal.';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_notifications(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_items jsonb;
  v_job_active integer:=0;
  v_job_pending integer:=0;
  v_result jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);

  WITH notifications AS (
    SELECT jsonb_build_object(
      'type',CASE WHEN d.days_left<0 THEN 'overdue' ELSE 'urgent' END,
      'taskId',d.task_id,
      'message',CASE WHEN d.days_left<0 THEN 'Task "'||d.title||'" sudah lewat deadline' ELSE 'Task "'||d.title||'" deadline dalam '||d.days_left||' hari' END,
      'icon',CASE WHEN d.days_left<0 THEN 'exclamation-triangle' ELSE 'clock' END,
      'color',CASE WHEN d.days_left<0 THEN 'danger' ELSE 'warning' END,
      'time',d.due_date
    ) AS item,d.due_date AS sort_time
    FROM (
      SELECT t."id" AS task_id,t."title",t."dueDate" AS due_date,
        (to_date(t."dueDate",'YYYY-MM-DD')-current_date)::integer AS days_left
      FROM projectflow_import."Tasks" t
      WHERE coalesce(p_options->>'includeTaskDeadlines','true')<>'false'
        AND lower(t."assignedTo")=lower(v_user.username)
        AND lower(coalesce(t."status",''))<>'done'
        AND t."dueDate" ~ '^[0-9]{4}-(0[1-9]|1[0-2])-([0-2][0-9]|3[01])$'
        AND public.projectflow_task_visible_to_user(v_user,t."id")
    ) d
    WHERE d.days_left<=2

    UNION ALL

    SELECT CASE WHEN n.state->>'state'='pending' THEN jsonb_build_object(
      'type','task-progress-review','taskId',n."taskId",'targetTitle',coalesce(nullif(n."targetTitle",''),t."title"),
      'projectName',coalesce(p."name",''),'targetType',coalesce(n."targetType",''),'nextReviewerUsername',coalesce(n.state->>'nextReviewerUsername',''),
      'message','Update progres "'||coalesce(nullif(n."targetTitle",''),t."title")||'" · '||coalesce(p."name",'proyek')||' menunggu konfirmasi '||
        CASE n.state->>'nextStage' WHEN 'coordinator' THEN 'Penanggung Jawab task' WHEN 'manager' THEN 'Manager proyek' WHEN 'manager_auto' THEN 'PIC Manager' ELSE 'Supervisor proyek' END||'.',
      'icon','clipboard-check','color','warning','time',coalesce(n."createdAt",''))
      ELSE jsonb_build_object(
        'type','task-progress-revision','taskId',n."taskId",'targetTitle',coalesce(nullif(n."targetTitle",''),t."title"),
        'projectName',coalesce(p."name",''),'targetType',coalesce(n."targetType",''),
        'message','Update progres "'||coalesce(nullif(n."targetTitle",''),t."title")||'" perlu revisi: '||coalesce(n.state->'review'->>'comment',''),
        'icon','arrow-counterclockwise','color','danger','time',coalesce(n.state->'review'->>'createdAt',n."createdAt",'')) END AS item,
      coalesce(n.state->'review'->>'createdAt',n."createdAt",'') AS sort_time
    FROM (
      SELECT latest.*,public.projectflow_task_progress_state(latest."id") AS state
      FROM (
        SELECT DISTINCT ON (u."taskId",u."targetType",u."targetId") u.*
        FROM projectflow_import."TaskProgressUpdates" u
        ORDER BY u."taskId",u."targetType",u."targetId",u."createdAt" DESC,u."id" DESC
      ) latest
    ) n
    JOIN projectflow_import."Tasks" t ON t."id"=n."taskId"
    LEFT JOIN projectflow_import."Projects" p ON p."id"=t."projectId"
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks')
      AND public.projectflow_task_visible_to_user(v_user,t."id")
      AND (n."targetType"<>'subtask' OR public.projectflow_subtask_visible_to_user(v_user,n."targetId"))
      AND ((n.state->>'state'='pending' AND lower(n.state->>'nextReviewerUsername')=lower(v_user.username))
        OR (n.state->>'state'='revision' AND lower(n."submittedByUsername")=lower(v_user.username)))

    UNION ALL

    SELECT jsonb_build_object(
      'type',CASE j."status" WHEN 'assigned' THEN 'job-order-assigned' WHEN 'revision' THEN 'job-order-revision' ELSE 'job-order-active' END,
      'jobOrderId',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(j."title",'Pekerjaan'),
      'scheduledDate',coalesce(j."scheduledDate",''),'finishDate',coalesce(j."finishDate",j."scheduledDate",''),
      'startTime',coalesce(j."startTime",''),'targetTime',coalesce(j."targetTime",''),'status',coalesce(j."status",''),
      'progress',coalesce(j."progress",'0'),'priority',coalesce(j."priority",''),
      'message',CASE j."status" WHEN 'assigned' THEN 'Job Order baru '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' menunggu dikerjakan.'
        WHEN 'revision' THEN 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' dikembalikan untuk revisi.'
        ELSE 'Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' masih dalam pengerjaan.' END,
      'icon',CASE WHEN j."status"='revision' THEN 'arrow-counterclockwise' ELSE 'clipboard2-check' END,
      'color',CASE WHEN j."status"='revision' THEN 'danger' ELSE 'warning' END,
      'time',coalesce(j."updatedAt",j."createdAt",'')) AS item,
      coalesce(j."updatedAt",j."createdAt",'') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders')
      AND lower(v_user.username)=ANY(public.projectflow_assignee_usernames(j."assignedUsernames",j."assignedTo"))
      AND j."status" IN ('assigned','in-progress','revision')

    UNION ALL

    SELECT jsonb_build_object(
      'type','job-order-approval','jobOrderId',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(j."title",'Pekerjaan'),
      'message','Hasil Job Order '||coalesce(j."jobOrderNo",'')||' · '||coalesce(j."title",'Pekerjaan')||' dari PIC '||coalesce(j."assignedTo",'')||' menunggu persetujuan Anda.',
      'icon','clipboard-check','color','warning','time',coalesce(j."updatedAt",j."createdAt",'')) AS item,
      coalesce(j."updatedAt",j."createdAt",'') AS sort_time
    FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders')
      AND lower(j."status")='awaiting-job-approval'
      AND (('admin'=ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name))

    UNION ALL

    SELECT jsonb_build_object(
      'type','material-receipt-issue',
      'requestGroupId',m.grp_id,
      'poReference',m.po_ref,
      'message','Penerimaan '||coalesce(nullif(m.po_ref,''),'PO')||' tidak sesuai ('||
        CASE m.issue_type WHEN 'wrong-item' THEN 'salah item' WHEN 'damaged' THEN 'barang rusak' ELSE 'jumlah kurang' END||
        ') — perlu tindak lanjut Manager.',
      'icon','exclamation-octagon',
      'color','danger',
      'time',m.latest_time
    ) AS item, m.latest_time AS sort_time
    FROM (
      SELECT DISTINCT ON (coalesce(nullif(mat."requestGroupId",''),mat."id"))
        coalesce(nullif(mat."requestGroupId",''),mat."id") AS grp_id,
        coalesce(mat."purchaseOrderReference",'') AS po_ref,
        coalesce(mat."receiptIssueType",'shortage') AS issue_type,
        coalesce(mat."receivedAt",mat."updatedAt",mat."createdAt",'') AS latest_time
      FROM projectflow_import."Materials" mat
      WHERE mat."receiptResolution"='pending-manager'
        AND mat."status" IN ('partially-received','purchase-order','purchase-request-approved')
      ORDER BY coalesce(nullif(mat."requestGroupId",''),mat."id"), coalesce(mat."receivedAt",mat."updatedAt",'') DESC
    ) m
    WHERE (v_roles && ARRAY['admin','project_manager'])
      AND public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
  )
  SELECT coalesce(jsonb_agg(item ORDER BY sort_time DESC),'[]'::jsonb) INTO v_items FROM notifications;

  IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN
    SELECT count(*)::integer INTO v_job_active FROM projectflow_import."JobOrders" j
    WHERE lower(v_user.username)=ANY(public.projectflow_assignee_usernames(j."assignedUsernames",j."assignedTo"))
      AND j."status" IN ('assigned','in-progress','revision');
    SELECT count(*)::integer INTO v_job_pending FROM projectflow_import."JobOrders" j
    WHERE lower(j."status")='awaiting-job-approval'
      AND (('admin'=ANY(v_roles)) OR public.projectflow_job_order_approver_is(j."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name));
    v_result:=v_items||jsonb_build_array(jsonb_build_object('type','job-order-count','count',v_job_active+v_job_pending));
  ELSE
    v_result:=v_items;
  END IF;
  RETURN v_result;
END;
$$;

COMMIT;
