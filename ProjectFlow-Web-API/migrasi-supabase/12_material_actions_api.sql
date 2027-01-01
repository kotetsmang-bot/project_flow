-- Transisi status Material & Tools Tracker. Semua perubahan satu transaksi
-- dijalankan dalam satu RPC Postgres sehingga tidak tersimpan setengah jalan.
-- Jalankan setelah 11_materials_tracker_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_material_action(p_action text,p_args jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_record projectflow_import."Materials"%ROWTYPE;
  v_item projectflow_import."Materials"%ROWTYPE; v_group text; v_ids text[]; v_receiving_ids text[];
  v_id text; v_status text; v_decision text; v_note text; v_reference text; v_recipient text; v_verifier text; v_other text;
  v_quantity_map jsonb; v_patch jsonb; v_quantity numeric; v_requested numeric; v_available numeric; v_purchase numeric;
  v_received numeric; v_prior numeric; v_issued numeric; v_returned numeric; v_condition text; v_entry jsonb;
  v_now text; v_short text; v_pr text; v_po text; v_ref text; v_has_purchase boolean; v_other_done boolean;
  v_complete boolean; v_results jsonb:='[]'::jsonb; v_changed integer:=0; v_returned_ids text[]:=ARRAY[]::text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') THEN RAISE EXCEPTION 'Menu Material & Tools Tracker belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_id:=coalesce(p_args->>0,'');
  IF v_id='' THEN RAISE EXCEPTION 'Nomor pengajuan tidak valid.'; END IF;
  SELECT * INTO v_record FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  v_group:=coalesce(nullif(v_record."requestGroupId",''),v_record."id");
  SELECT array_agg(m."id" ORDER BY m."createdAt",m."id") INTO v_ids FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  IF coalesce(array_length(v_ids,1),0)=0 THEN RAISE EXCEPTION 'Daftar barang pada pengajuan tidak ditemukan.'; END IF;
  v_now:=now()::text; v_short:=upper(left(regexp_replace(v_group,'[^A-Za-z0-9]','','g'),8));

  IF p_action='confirmMaterialAvailability' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat memeriksa ketersediaan.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" NOT IN ('warehouse-review','requested','available','partial','purchase-needed','purchase-verification','received','partially-received')) THEN RAISE EXCEPTION 'Pengajuan sudah melewati tahap pemeriksaan Warehouse.'; END IF;
    v_quantity_map:=public.projectflow_material_quantity_map(v_ids,p_args->2,'jumlah tersedia');
    v_has_purchase:=false;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0);
      IF v_quantity<0 OR v_quantity>v_requested THEN RAISE EXCEPTION 'Jumlah tersedia harus antara nol dan jumlah yang diminta untuk %.',v_item."itemName"; END IF;
      v_purchase:=greatest(0,v_requested-v_quantity); IF v_purchase>0 THEN v_has_purchase:=true; END IF;
      v_patch:=jsonb_build_object('warehouseStatus',CASE WHEN v_quantity>=v_requested THEN 'available' WHEN v_quantity>0 THEN 'partial' ELSE 'purchase-needed' END,
        'warehouseAvailableQuantity',v_quantity::text,'purchaseQuantity',v_purchase::text,'warehouseNote',coalesce(p_args->>3,''),
        'confirmedBy',v_user.legacy_user_id,'confirmedAt',v_now,'status','coordinator-review','coordinatorApprovedBy','','coordinatorApprovedAt','',
        'coordinatorApprovalNote','','supervisorApprovedBy','','supervisorApprovedAt','','supervisorApprovalNote','',
        'approvalRejectionBy','','approvalRejectionAt','','approvalRejectionNote','','purchaseRequestApprovedBy','','purchaseRequestApprovedAt','',
        'purchaseRequestReference','','provisionalPurchaseRequestReference',CASE WHEN v_purchase>0 THEN 'PR-S-ATAP-'||v_short ELSE '' END,
        'purchaseOrderReference','','purchaseOrderBy','','purchaseOrderAt','','purchaseVerificationStatus',CASE WHEN v_purchase>0 THEN 'provisional' ELSE 'not-required' END,
        'supervisorVerifiedBy','','supervisorVerifiedAt','','supervisorVerificationNote','','coordinatorVerifiedBy','','coordinatorVerifiedAt','',
        'coordinatorVerificationNote','','receivedQuantity','0','receivedBy','','receivedAt','','handoverRecipientName','','handoverBy','','handoverAt','',
        'handoverNote','','handoverDocumentReference','','updatedAt',v_now);
      PERFORM public.projectflow_material_patch_line(v_id,v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mengonfirmasi ketersediaan untuk '||array_length(v_ids,1)||' jenis barang.');
    RETURN jsonb_build_object('success',true,'message',CASE WHEN v_has_purchase THEN 'Pemeriksaan Warehouse selesai. Pengajuan menunggu persetujuan Koordinator dan Supervisor.' ELSE 'Pemeriksaan Warehouse selesai. Pengajuan menunggu persetujuan Koordinator dan Supervisor.' END);
  ELSIF p_action='reviewMaterialRequest' THEN
    v_decision:=coalesce(p_args->>1,''); v_note:=trim(coalesce(p_args->>2,''));
    IF v_decision NOT IN ('approved','rejected') THEN RAISE EXCEPTION 'Pilih keputusan persetujuan yang valid.'; END IF;
    IF v_record."requestedBy"=v_user.legacy_user_id THEN RAISE EXCEPTION 'Pemohon tidak dapat menyetujui atau menolak permintaannya sendiri.'; END IF;
    v_status:=CASE v_record."status" WHEN 'coordinator-review' THEN 'coordinator' WHEN 'supervisor-review' THEN 'supervisor' ELSE '' END;
    IF v_status='' OR NOT (v_status=ANY(v_roles)) THEN RAISE EXCEPTION 'Permintaan ini tidak menunggu persetujuan role Anda.' USING ERRCODE='42501'; END IF;
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks permintaan ini.' USING ERRCODE='42501'; END IF;
    IF v_decision='rejected' AND v_note='' THEN RAISE EXCEPTION 'Catatan wajib diisi saat menolak kebutuhan.'; END IF;
    IF v_decision='rejected' THEN
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','rejected','approvalRejectionBy',v_user.legacy_user_id,'approvalRejectionAt',v_now,'approvalRejectionNote',v_note,'updatedAt',v_now));
    ELSIF v_status='coordinator' THEN
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status','supervisor-review','coordinatorApprovedBy',v_user.legacy_user_id,'coordinatorApprovedAt',v_now,'coordinatorApprovalNote',v_note,'updatedAt',v_now));
    ELSE
      IF coalesce(v_record."coordinatorApprovedBy",'')='' THEN RAISE EXCEPTION 'Persetujuan Koordinator harus tercatat sebelum Supervisor.'; END IF;
      IF v_record."coordinatorApprovedBy"=v_user.legacy_user_id THEN RAISE EXCEPTION 'Persetujuan Koordinator dan Supervisor harus dilakukan oleh dua pengguna berbeda.'; END IF;
      v_has_purchase:=coalesce(nullif(v_record."purchaseQuantity",'')::numeric,0)>0;
      PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status',CASE WHEN v_has_purchase THEN 'purchase-request' ELSE 'ready-for-handover' END,
        'supervisorApprovedBy',v_user.legacy_user_id,'supervisorApprovedAt',v_now,'supervisorApprovalNote',v_note,'purchaseRequestReference','',
        'purchaseVerificationStatus',CASE WHEN v_has_purchase THEN 'provisional' ELSE 'not-required' END,'updatedAt',v_now));
    END IF;
    SELECT bool_and(m."status" IN ('purchase-request','ready-for-handover','rejected')) INTO v_complete FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids);
    IF coalesce(v_complete,false) THEN
      SELECT count(*)>0 INTO v_has_purchase FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"='purchase-request';
      IF v_has_purchase THEN
        v_pr:='PR-ATAP-'||v_short;
        UPDATE projectflow_import."Materials" SET "purchaseRequestReference"=v_pr,"purchaseVerificationStatus"='final',"updatedAt"=v_now
          WHERE "id"=ANY(v_ids) AND "status"='purchase-request';
      END IF;
    END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,CASE WHEN v_decision='approved' THEN 'Menyetujui' ELSE 'Menolak' END||' satu jenis barang pada tahap '||v_status||'.');
    RETURN jsonb_build_object('success',true,'id',v_id,'requestGroupId',v_group,'status',CASE WHEN v_decision='rejected' THEN 'rejected' WHEN v_status='coordinator' THEN 'supervisor-review' WHEN coalesce(nullif(v_record."purchaseQuantity",'')::numeric,0)>0 THEN 'purchase-request' ELSE 'ready-for-handover' END,'message','Keputusan persetujuan berhasil disimpan.');
  ELSIF p_action='verifyMaterialPurchase' THEN
    v_verifier:=coalesce(p_args->>1,''); v_note:=coalesce(p_args->>2,'');
    IF v_verifier NOT IN ('supervisor','coordinator') OR NOT (v_verifier=ANY(v_roles)) THEN RAISE EXCEPTION 'Pilih verifikasi sesuai role Supervisor atau Koordinator Anda.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status" NOT IN ('purchase-verification','purchase-needed')) THEN RAISE EXCEPTION 'Permintaan tidak sedang menunggu verifikasi pembelian.'; END IF;
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks permintaan ini.' USING ERRCODE='42501'; END IF;
    v_other:=CASE WHEN v_verifier='supervisor' THEN 'coordinator' ELSE 'supervisor' END;
    IF v_verifier='supervisor' AND coalesce(v_record."supervisorVerifiedBy",'')<>'' OR v_verifier='coordinator' AND coalesce(v_record."coordinatorVerifiedBy",'')<>'' THEN RAISE EXCEPTION 'Verifikasi role ini sudah tercatat.'; END IF;
    IF (v_other='supervisor' AND v_record."supervisorVerifiedBy"=v_user.legacy_user_id) OR (v_other='coordinator' AND v_record."coordinatorVerifiedBy"=v_user.legacy_user_id) THEN RAISE EXCEPTION 'Verifikasi Supervisor dan Koordinator harus dilakukan oleh dua pengguna berbeda.'; END IF;
    v_other_done:=CASE WHEN v_other='supervisor' THEN coalesce(v_record."supervisorVerifiedBy",'')<>'' ELSE coalesce(v_record."coordinatorVerifiedBy",'')<>'' END;
    FOREACH v_id IN ARRAY v_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id;
      v_patch:=jsonb_build_object('purchaseQuantity',coalesce(v_item."purchaseQuantity",(coalesce(nullif(v_item."quantity",'')::numeric,0)-coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0))::text),
        'purchaseVerificationStatus',CASE WHEN v_other_done THEN 'verified' WHEN v_verifier='supervisor' THEN 'waiting-coordinator' ELSE 'waiting-supervisor' END,
        'status',CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,'updatedAt',v_now);
      IF v_verifier='supervisor' THEN v_patch:=v_patch||jsonb_build_object('supervisorVerifiedBy',v_user.legacy_user_id,'supervisorVerifiedAt',v_now,'supervisorVerificationNote',v_note);
      ELSE v_patch:=v_patch||jsonb_build_object('coordinatorVerifiedBy',v_user.legacy_user_id,'coordinatorVerifiedAt',v_now,'coordinatorVerificationNote',v_note); END IF;
      PERFORM public.projectflow_material_patch_line(v_id,v_patch);
    END LOOP;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Verifikasi pembelian oleh '||v_verifier||CASE WHEN v_other_done THEN '; verifikasi lengkap.' ELSE '.' END);
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_other_done THEN 'purchase-approved' ELSE 'purchase-verification' END,'message',CASE WHEN v_other_done THEN 'Verifikasi lengkap. Permintaan menunggu Purchase Order Manager.' ELSE 'Verifikasi tersimpan; menunggu role '||v_other||'.' END);
  ELSIF p_action IN ('createMaterialPurchaseOrder','approveMaterialPurchaseRequest') THEN
    IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat memproses PR/PO.' USING ERRCODE='42501'; END IF;
    v_reference:=trim(coalesce(p_args->>1,''));
    IF NOT public.projectflow_material_request_visible(v_user,v_record) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks PR/PO ini.' USING ERRCODE='42501'; END IF;
    IF p_action='createMaterialPurchaseOrder' THEN
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND (m."status"<>'purchase-approved' OR m."purchaseVerificationStatus"<>'verified')) THEN RAISE EXCEPTION 'PO hanya dapat dibuat setelah verifikasi Koordinator dan Supervisor lengkap.'; END IF;
      IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND coalesce(nullif(m."purchaseQuantity",'')::numeric,0)>0) THEN RAISE EXCEPTION 'Tidak ada barang yang perlu dibeli.'; END IF;
      v_po:=coalesce(nullif(v_reference,''),'PO-ATAP-'||v_short);
      UPDATE projectflow_import."Materials" SET "status"='purchase-order',"purchaseOrderReference"=v_po,"purchaseOrderBy"=v_user.legacy_user_id,"purchaseOrderAt"=v_now,"updatedAt"=v_now WHERE "id"=ANY(v_ids);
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
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah diterima kumulatif'); v_note:=coalesce(p_args->>2,''); v_complete:=true;
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_prior:=coalesce(nullif(v_item."receivedQuantity",'')::numeric,0); v_purchase:=coalesce(nullif(v_item."purchaseQuantity",'')::numeric,0);
      IF v_quantity<v_prior OR v_quantity>v_purchase THEN RAISE EXCEPTION 'Jumlah penerimaan kumulatif tidak valid untuk %.',v_item."itemName"; END IF;
      v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0); v_available:=coalesce(nullif(v_item."warehouseAvailableQuantity",'')::numeric,0);
      v_status:=CASE WHEN v_available+v_quantity>=v_requested THEN 'ready-for-handover' ELSE 'partially-received' END;
      IF v_quantity>v_prior THEN
        PERFORM public.projectflow_material_patch_line(v_id,jsonb_build_object('status',v_status,'warehouseStatus',CASE WHEN v_available+v_quantity>=v_requested THEN 'available' WHEN v_available+v_quantity>0 THEN 'partial' ELSE 'purchase-needed' END,'receivedQuantity',v_quantity::text,'receivedBy',v_user.legacy_user_id,'receivedAt',v_now,'warehouseNote',v_note,'updatedAt',v_now));
        v_changed:=v_changed+1;
      END IF;
      IF v_status<>'ready-for-handover' THEN v_complete:=false; END IF;
    END LOOP;
    IF v_changed=0 THEN RAISE EXCEPTION 'Masukkan penerimaan baru untuk setidaknya satu barang.'; END IF;
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse mencatat penerimaan barang PO.');
    RETURN jsonb_build_object('success',true,'status',CASE WHEN v_complete THEN 'ready-for-handover' ELSE 'partially-received' END,'requestGroupId',v_group,'message',CASE WHEN v_complete THEN 'Barang yang dibeli sudah lengkap dan siap diserahterimakan.' ELSE 'Penerimaan parsial berhasil dicatat.' END);
  ELSIF p_action='recordMaterialHandover' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat serah terima.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"='tool') THEN RAISE EXCEPTION 'Gunakan pencatatan peminjaman untuk tools.'; END IF;
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0))) THEN RAISE EXCEPTION 'Serah terima menunggu seluruh barang yang disetujui lengkap.'; END IF;
    v_recipient:=trim(coalesce(p_args->>1,v_record."handoverRecipientName",v_record."requestedBy",'')); v_note:=trim(coalesce(p_args->>2,''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama penerima wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'ST-ATAP-'||v_short);
    UPDATE projectflow_import."Materials" SET "status"='handed-over',"handoverRecipientName"=v_recipient,"handoverBy"=v_user.legacy_user_id,"handoverAt"=v_now,"handoverNote"=v_note,"handoverDocumentReference"=v_ref,"updatedAt"=v_now WHERE "id"=ANY(v_ids) AND "status"<>'rejected';
    PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Warehouse menyerahkan material kepada '||v_recipient||'.');
    RETURN jsonb_build_object('success',true,'status','handed-over','reference',v_ref,'requestGroupId',v_group,'message','Serah terima material dicatat.');
  ELSIF p_action='recordToolIssue' THEN
    IF NOT (v_roles && ARRAY['admin','warehouse']) THEN RAISE EXCEPTION 'Hanya Warehouse yang dapat mencatat peminjaman tools.' USING ERRCODE='42501'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."itemType"<>'tool') THEN RAISE EXCEPTION 'Peminjaman hanya tersedia untuk pengajuan tools.'; END IF;
    IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected' AND (m."status"<>'ready-for-handover' OR coalesce(nullif(m."warehouseAvailableQuantity",'')::numeric,0)+coalesce(nullif(m."receivedQuantity",'')::numeric,0)<coalesce(nullif(m."quantity",'')::numeric,0) OR coalesce(nullif(m."toolIssuedQuantity",'')::numeric,0)>coalesce(nullif(m."toolReturnedQuantity",'')::numeric,0))) THEN RAISE EXCEPTION 'Seluruh tools harus tersedia dan belum memiliki pinjaman aktif.'; END IF;
    SELECT array_agg(m."id" ORDER BY m."id") INTO v_receiving_ids FROM projectflow_import."Materials" m WHERE m."id"=ANY(v_ids) AND m."status"<>'rejected';
    v_quantity_map:=public.projectflow_material_quantity_map(v_receiving_ids,p_args->1,'jumlah pinjaman'); v_note:=coalesce(p_args->>2,''); v_recipient:=trim(coalesce(p_args->>3,v_record."handoverRecipientName",v_record."requestedBy",''));
    IF v_recipient='' THEN RAISE EXCEPTION 'Nama peminjam wajib diisi.'; END IF;
    v_ref:=coalesce(nullif(v_record."handoverDocumentReference",''),'PMJ-ATAP-'||v_short);
    FOREACH v_id IN ARRAY v_receiving_ids LOOP
      SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=v_id FOR UPDATE;
      v_quantity:=(v_quantity_map->>v_id)::numeric; v_requested:=coalesce(nullif(v_item."quantity",'')::numeric,0);
      IF v_quantity<>v_requested THEN RAISE EXCEPTION 'Peminjaman harus mencakup jumlah penuh untuk %.',v_item."itemName"; END IF;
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

REVOKE ALL ON FUNCTION public.projectflow_material_action(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_material_action(text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_can_access_project(public.projectflow_app_users,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_visible(public.projectflow_app_users,projectflow_import."Materials") FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_group_key(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_line(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_patch_group(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_quantity_map(text[],jsonb,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_log(text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_materials(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_material_request(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_materials(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_material_request(jsonb) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
