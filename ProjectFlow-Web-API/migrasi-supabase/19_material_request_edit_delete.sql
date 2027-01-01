BEGIN;

-- Idempotent schema prerequisite so this API can also be applied from the 13-19 recovery bundle.
ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "purchaseReference" text;

-- PIC dapat memperbaiki atau membatalkan transaksi sebelum Warehouse mulai memprosesnya.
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
  v_required text;
  v_notes text;
  v_now text := now()::text;
  v_patch jsonb;
  v_new_row jsonb;
  v_keep_ids text[] := ARRAY[]::text[];
  v_is_privileged boolean;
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
  v_is_privileged:=v_roles && ARRAY['admin','project_manager'];
  IF NOT v_is_privileged AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Hanya PIC pengaju atau administrator/manager yang dapat mengubah transaksi ini.' USING ERRCODE='42501';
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
      IF EXISTS (SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=v_line_id AND coalesce(nullif(m."requestGroupId",''),m."id")=v_group) THEN
        SELECT coalesce(nullif(m."estimatedCost",''),'0')::numeric,coalesce(m."purchaseReference",'')
          INTO v_existing_cost,v_existing_reference
        FROM projectflow_import."Materials" m WHERE m."id"=v_line_id;
      END IF;
      v_name:=trim(coalesce(v_entry->>'itemName',''));
      v_unit:=trim(coalesce(v_entry->>'unit','unit'));
      IF v_name='' OR length(v_name)>200 THEN RAISE EXCEPTION 'Nama setiap barang wajib diisi (maksimal 200 karakter).'; END IF;
      IF v_unit='' THEN v_unit:='unit'; END IF;
      IF length(v_unit)>40 THEN RAISE EXCEPTION 'Satuan maksimal 40 karakter.'; END IF;
      v_purchase_reference:=CASE WHEN v_entry ? 'purchaseReference' THEN trim(coalesce(v_entry->>'purchaseReference','')) ELSE v_existing_reference END;
      IF length(v_purchase_reference)>2000 THEN RAISE EXCEPTION 'Referensi pembelian maksimal 2.000 karakter.'; END IF;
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
          'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,
          'requiredDate',v_required,'notes',v_notes,'requestGroupId',v_group,'updatedAt',v_now
        ));
      ELSE
        v_new_row:=to_jsonb(v_item)||jsonb_build_object(
          'id',v_line_id,'requestGroupId',v_group,'itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,
          'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'requiredDate',v_required,'notes',v_notes,'createdAt',v_now,'updatedAt',v_now
        );
        INSERT INTO projectflow_import."Materials"
        SELECT r.* FROM jsonb_populate_record(NULL::projectflow_import."Materials",v_new_row) AS r;
      END IF;
    END LOOP;
    DELETE FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group AND NOT (m."id"=ANY(v_keep_ids));
  ELSIF NOT (p_data ? 'requiredDate' OR p_data ? 'notes') THEN
    RAISE EXCEPTION 'Tidak ada perubahan pengajuan yang dapat disimpan.';
  END IF;

  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Pemohon memperbarui rincian transaksi Material & Tools.');
  RETURN jsonb_build_object('success',true,'requestGroupId',v_group,'message','Pengajuan Material & Tools berhasil diperbarui.');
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
  v_is_privileged boolean;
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
  v_is_privileged:=v_roles && ARRAY['admin','project_manager'];
  IF NOT v_is_privileged AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Hanya PIC pengaju atau administrator/manager yang dapat menghapus transaksi ini.' USING ERRCODE='42501';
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
  DELETE FROM projectflow_import."Materials" m
  WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group;
  GET DIAGNOSTICS v_deleted=ROW_COUNT;
  IF v_deleted=0 THEN RAISE EXCEPTION 'Transaksi tidak ditemukan atau sudah dihapus.'; END IF;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'delete',v_group,'Menghapus transaksi Material & Tools '||v_group||'.');
  RETURN jsonb_build_object('success',true,'id',v_group,'deletedItems',v_deleted,'message','Pengajuan Material & Tools berhasil dihapus.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_update_material_request(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_update_material_request(text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_delete_material_request(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_material_request(text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
