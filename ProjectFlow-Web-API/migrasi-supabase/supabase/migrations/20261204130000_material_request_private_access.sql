-- Limit Material & Tools requests to the requester and the role/person that
-- can act on the current approval or warehouse-processing stage.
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
      p_material."supervisorVerifiedBy", p_material."coordinatorVerifiedBy"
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
    AND v_purchase > v_received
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

  v_manager_stage := v_status IN ('purchase-request', 'purchase-approved', 'purchase-request-approved');
  IF v_manager_stage AND v_roles && ARRAY['project_manager', 'admin'] AND v_project_context THEN
    RETURN true;
  END IF;

  RETURN false;
END;
$$;

-- One authorized line grants access to its transaction group so an approver
-- can see every item's status before acting on the shared PR/PO.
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
BEGIN
  IF p_user.auth_user_id IS NULL OR coalesce(p_material."id", '') = '' THEN
    RETURN false;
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

REVOKE ALL ON FUNCTION public.projectflow_material_request_line_visible(
  public.projectflow_app_users,
  projectflow_import."Materials"
) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_material_request_visible(
  public.projectflow_app_users,
  projectflow_import."Materials"
) FROM PUBLIC, anon, authenticated;



-- Only the requester can edit or delete an unprocessed request. Approvers retain review access.
CREATE OR REPLACE FUNCTION public.projectflow_update_material_request(p_id text,p_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_item projectflow_import."Materials"%ROWTYPE;
  v_entry jsonb;
  v_items jsonb;
  v_group text;
  v_line_id text;
  v_name text;
  v_unit text;
  v_quantity numeric;
  v_cost numeric;
  v_existing_cost numeric;
  v_purchase_reference text;
  v_existing_reference text;
  v_reference_photo_file_id text;
  v_reference_photo_file_name text;
  v_reference_photo_mime_type text;
  v_existing_photo_file_id text;
  v_existing_photo_file_name text;
  v_existing_photo_mime_type text;
  v_stage_size bigint;
  v_total_photo_bytes bigint:=0;
  v_cleanup_drive_file_ids text[]:=ARRAY[]::text[];
  v_removed_photo_ids text[];
  v_required text;
  v_notes text;
  v_now text := now()::text;
  v_patch jsonb;
  v_new_row jsonb;
  v_keep_ids text[] := ARRAY[]::text[];
  v_deleted integer := 0;
  v_count integer;
BEGIN
  IF coalesce(jsonb_typeof(p_data),'')<>'object' THEN RAISE EXCEPTION 'Data perubahan pengajuan tidak valid.'; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat memperbarui pengajuan ini.' USING ERRCODE='42501';
  END IF;

  SELECT m.* INTO v_item FROM projectflow_import."Materials" m
  WHERE m."id"=p_id OR coalesce(nullif(m."requestGroupId",''),m."id")=p_id
  ORDER BY CASE WHEN m."id"=p_id THEN 0 ELSE 1 END,m."createdAt",m."id"
  LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks pengajuan ini.' USING ERRCODE='42501';
  END IF;
  IF lower(trim(coalesce(v_item."requestedBy",''))) NOT IN (lower(trim(coalesce(v_user.legacy_user_id,''))),lower(trim(coalesce(v_user.username,'')))) THEN
    RAISE EXCEPTION 'Hanya PIC yang mengajukan yang dapat mengubah transaksi ini.' USING ERRCODE='42501';
  END IF;
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
    ORDER BY m."createdAt",m."id" FOR UPDATE;
  IF NOT EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
    RAISE EXCEPTION 'Daftar barang pada transaksi tidak ditemukan.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
      AND (
        coalesce(nullif(trim(m."status"),''),'requested') NOT IN ('requested','warehouse-review')
        OR coalesce(nullif(trim(m."warehouseStatus"),''),'pending')<>'pending'
        OR coalesce(m."confirmedBy",'')<>'' OR coalesce(m."coordinatorApprovedBy",'')<>''
        OR coalesce(m."supervisorApprovedBy",'')<>'' OR coalesce(m."approvalRejectionBy",'')<>''
        OR coalesce(m."purchaseRequestApprovedBy",'')<>'' OR coalesce(m."purchaseRequestReference",'')<>''
        OR coalesce(m."provisionalPurchaseRequestReference",'')<>'' OR coalesce(m."purchaseOrderReference",'')<>''
        OR coalesce(m."receivedBy",'')<>'' OR coalesce(m."handoverBy",'')<>'' OR coalesce(m."toolIssuedBy",'')<>''
        OR coalesce(nullif(trim(m."receivedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
        OR coalesce(nullif(trim(m."toolIssuedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
      )
  ) THEN
    RAISE EXCEPTION 'Pengajuan hanya bisa diedit atau dihapus sebelum Warehouse mulai memprosesnya.';
  END IF;

  v_required:=CASE WHEN p_data ? 'requiredDate' THEN coalesce(p_data->>'requiredDate','') ELSE coalesce(v_item."requiredDate",'') END;
  IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;
  v_notes:=CASE WHEN p_data ? 'notes' THEN coalesce(p_data->>'notes','') ELSE coalesce(v_item."notes",'') END;
  IF length(v_notes)>2000 THEN RAISE EXCEPTION 'Catatan maksimal 2.000 karakter.'; END IF;
  v_patch:=jsonb_build_object('requiredDate',v_required,'notes',v_notes,'requestGroupId',v_group,'updatedAt',v_now);
  PERFORM public.projectflow_material_patch_group(v_group,v_patch);

  IF p_data ? 'items' THEN
    IF jsonb_typeof(p_data->'items')<>'array' THEN RAISE EXCEPTION 'Daftar barang pengajuan tidak valid.'; END IF;
    v_items:=p_data->'items';
    v_count:=jsonb_array_length(v_items);
    IF v_count<1 OR v_count>40 THEN RAISE EXCEPTION 'Satu pengajuan harus berisi 1 sampai 40 jenis barang.'; END IF;
    FOR v_entry IN SELECT value FROM jsonb_array_elements(v_items) LOOP
      v_line_id:=trim(coalesce(v_entry->>'id',''));
      IF v_line_id<>'' THEN
        IF v_line_id=ANY(v_keep_ids) OR NOT EXISTS (
          SELECT 1 FROM projectflow_import."Materials" m
          WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group
        ) THEN RAISE EXCEPTION 'Daftar barang pengajuan tidak cocok. Muat ulang sebelum mengedit.'; END IF;
      ELSE
        v_line_id:=gen_random_uuid()::text;
      END IF;
      v_existing_cost:=0;
      v_existing_reference:='';
      v_existing_photo_file_id:='';
      v_existing_photo_file_name:='';
      v_existing_photo_mime_type:='';
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
        SELECT coalesce(nullif(m."estimatedCost",''),'0')::numeric,coalesce(m."purchaseReference",''),
               coalesce(m."referencePhotoFileId",''),coalesce(m."referencePhotoFileName",''),coalesce(m."referencePhotoMimeType",'')
          INTO v_existing_cost,v_existing_reference,v_existing_photo_file_id,v_existing_photo_file_name,v_existing_photo_mime_type
        FROM projectflow_import."Materials" m WHERE m."id"=v_line_id;
      END IF;
      v_name:=trim(coalesce(v_entry->>'itemName',''));
      v_unit:=trim(coalesce(v_entry->>'unit','unit'));
      IF v_name='' OR length(v_name)>200 THEN RAISE EXCEPTION 'Nama setiap barang wajib diisi (maksimal 200 karakter).'; END IF;
      IF v_unit='' THEN v_unit:='unit'; END IF;
      IF length(v_unit)>40 THEN RAISE EXCEPTION 'Satuan maksimal 40 karakter.'; END IF;
      v_purchase_reference:=CASE WHEN v_entry ? 'purchaseReference' THEN trim(coalesce(v_entry->>'purchaseReference','')) ELSE v_existing_reference END;
      IF length(v_purchase_reference)>2000 THEN RAISE EXCEPTION 'Referensi pembelian maksimal 2.000 karakter.'; END IF;
      v_reference_photo_file_id:=CASE WHEN v_entry ? 'referencePhotoFileId' THEN trim(coalesce(v_entry->>'referencePhotoFileId','')) ELSE v_existing_photo_file_id END;
      v_reference_photo_file_name:=CASE WHEN v_entry ? 'referencePhotoFileName' THEN coalesce(v_entry->>'referencePhotoFileName','') ELSE v_existing_photo_file_name END;
      v_reference_photo_mime_type:=lower(CASE WHEN v_entry ? 'referencePhotoMimeType' THEN coalesce(v_entry->>'referencePhotoMimeType','') ELSE v_existing_photo_mime_type END);
      IF v_reference_photo_file_id<>'' AND (
        v_reference_photo_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$'
        OR length(v_reference_photo_file_name) NOT BETWEEN 1 AND 200
        OR v_reference_photo_mime_type NOT IN ('image/jpeg','image/png','image/webp','image/gif')
      ) THEN RAISE EXCEPTION 'Foto referensi barang tidak valid.'; END IF;
      IF v_reference_photo_file_id IS DISTINCT FROM v_existing_photo_file_id THEN
        IF v_existing_photo_file_id<>'' THEN v_cleanup_drive_file_ids:=array_append(v_cleanup_drive_file_ids,v_existing_photo_file_id); END IF;
        IF v_reference_photo_file_id<>'' THEN
          v_stage_size:=public.projectflow_consume_drive_evidence(v_reference_photo_file_id,'material-reference',coalesce(p_data->>'referencePhotoBatchId',''),v_reference_photo_file_name,v_reference_photo_mime_type);
          IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto referensi tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
          v_total_photo_bytes:=v_total_photo_bytes+v_stage_size;
          IF v_total_photo_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto referensi maksimal 25 MB.'; END IF;
        ELSE
          v_reference_photo_file_name:='';
          v_reference_photo_mime_type:='';
        END IF;
      END IF;
      BEGIN
        v_quantity:=(v_entry->>'quantity')::numeric;
        v_cost:=CASE WHEN v_entry ? 'estimatedCost' THEN coalesce(nullif(v_entry->>'estimatedCost',''),'0')::numeric ELSE coalesce(v_existing_cost,0) END;
      EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah atau estimasi biaya tidak valid.';
      END;
      IF v_quantity IS NULL OR v_quantity<=0 OR v_cost IS NULL OR v_cost<0
         OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_cost::text IN ('NaN','Infinity','-Infinity') THEN
        RAISE EXCEPTION 'Jumlah harus lebih dari nol dan estimasi biaya tidak boleh negatif.';
      END IF;
      v_keep_ids:=array_append(v_keep_ids,v_line_id);
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
        PERFORM public.projectflow_material_patch_line(v_line_id,jsonb_build_object(
          'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'referencePhotoFileId',v_reference_photo_file_id,'referencePhotoFileName',v_reference_photo_file_name,'referencePhotoMimeType',v_reference_photo_mime_type,'referencePhotoFileUrl','',
          'requiredDate',v_required,'notes',v_notes,'requestGroupId',v_group,'updatedAt',v_now
        ));
      ELSE
        v_new_row:=to_jsonb(v_item)||jsonb_build_object(
          'id',v_line_id,'requestGroupId',v_group,'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,
          'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'referencePhotoFileId',v_reference_photo_file_id,'referencePhotoFileName',v_reference_photo_file_name,'referencePhotoMimeType',v_reference_photo_mime_type,'referencePhotoFileUrl','','requiredDate',v_required,'notes',v_notes,'createdAt',v_now,'updatedAt',v_now
        );
        INSERT INTO projectflow_import."Materials"
        SELECT r.* FROM jsonb_populate_record(NULL::projectflow_import."Materials",v_new_row) AS r;
      END IF;
    END LOOP;
    SELECT coalesce(array_agg(m."referencePhotoFileId") FILTER (WHERE coalesce(m."referencePhotoFileId",'')<>''),ARRAY[]::text[])
      INTO v_removed_photo_ids
    FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group AND NOT (m."id"=ANY(v_keep_ids));
    v_cleanup_drive_file_ids:=v_cleanup_drive_file_ids||coalesce(v_removed_photo_ids,ARRAY[]::text[]);
    DELETE FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group AND NOT (m."id"=ANY(v_keep_ids));
  ELSIF NOT (p_data ? 'requiredDate' OR p_data ? 'notes') THEN
    RAISE EXCEPTION 'Tidak ada perubahan pengajuan yang dapat disimpan.';
  END IF;

  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Pemohon memperbarui rincian transaksi Material & Tools.');
  RETURN jsonb_build_object('success',true,'requestGroupId',v_group,'cleanupDriveFileIds',to_jsonb(v_cleanup_drive_file_ids),'message','Pengajuan Material & Tools berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_delete_material_request(p_id text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_item projectflow_import."Materials"%ROWTYPE;
  v_group text;
  v_deleted integer;
  v_cleanup_drive_file_ids text[]:=ARRAY[]::text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat menghapus pengajuan ini.' USING ERRCODE='42501';
  END IF;
  SELECT m.* INTO v_item FROM projectflow_import."Materials" m
  WHERE m."id"=p_id OR coalesce(nullif(m."requestGroupId",''),m."id")=p_id
  ORDER BY CASE WHEN m."id"=p_id THEN 0 ELSE 1 END,m."createdAt",m."id"
  LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Transaksi Material & Tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks transaksi ini.' USING ERRCODE='42501';
  END IF;
  IF lower(trim(coalesce(v_item."requestedBy",''))) NOT IN (lower(trim(coalesce(v_user.legacy_user_id,''))),lower(trim(coalesce(v_user.username,'')))) THEN
    RAISE EXCEPTION 'Hanya PIC yang mengajukan yang dapat menghapus transaksi ini.' USING ERRCODE='42501';
  END IF;
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
    ORDER BY m."createdAt",m."id" FOR UPDATE;
  IF EXISTS (
    SELECT 1 FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
      AND (
        coalesce(nullif(trim(m."status"),''),'requested') NOT IN ('requested','warehouse-review')
        OR coalesce(nullif(trim(m."warehouseStatus"),''),'pending')<>'pending'
        OR coalesce(m."confirmedBy",'')<>'' OR coalesce(m."coordinatorApprovedBy",'')<>''
        OR coalesce(m."supervisorApprovedBy",'')<>'' OR coalesce(m."approvalRejectionBy",'')<>''
        OR coalesce(m."purchaseRequestApprovedBy",'')<>'' OR coalesce(m."purchaseRequestReference",'')<>''
        OR coalesce(m."provisionalPurchaseRequestReference",'')<>'' OR coalesce(m."purchaseOrderReference",'')<>''
        OR coalesce(m."receivedBy",'')<>'' OR coalesce(m."handoverBy",'')<>'' OR coalesce(m."toolIssuedBy",'')<>''
        OR coalesce(nullif(trim(m."receivedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
        OR coalesce(nullif(trim(m."toolIssuedQuantity"),''),'0') !~ '^(0+([.]0+)?|[.]0+)$'
      )
  ) THEN RAISE EXCEPTION 'Pengajuan hanya bisa diedit atau dihapus sebelum Warehouse mulai memprosesnya.'; END IF;
  SELECT coalesce(array_agg(m."referencePhotoFileId") FILTER (WHERE coalesce(m."referencePhotoFileId",'')<>''),ARRAY[]::text[])
    INTO v_cleanup_drive_file_ids
  FROM projectflow_import."Materials" m
  WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  DELETE FROM projectflow_import."Materials" m
  WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  GET DIAGNOSTICS v_deleted=ROW_COUNT;
  IF v_deleted=0 THEN RAISE EXCEPTION 'Transaksi tidak ditemukan atau sudah dihapus.'; END IF;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'delete',v_group,'Menghapus transaksi Material & Tools '||v_group||'.');
  RETURN jsonb_build_object('success',true,'id',v_group,'deletedItems',v_deleted,'cleanupDriveFileIds',to_jsonb(v_cleanup_drive_file_ids),'message','Pengajuan Material & Tools berhasil dihapus.');
END;
$$;

NOTIFY pgrst, 'reload schema';
