-- Material & Tools: optional reference photos, named approval batch actions, and secure image lookup.
BEGIN;

ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "referencePhotoFileId" text,
  ADD COLUMN IF NOT EXISTS "referencePhotoFileName" text,
  ADD COLUMN IF NOT EXISTS "referencePhotoMimeType" text,
  ADD COLUMN IF NOT EXISTS "referencePhotoFileUrl" text;

ALTER TABLE public.projectflow_drive_evidence_staging
  DROP CONSTRAINT IF EXISTS projectflow_drive_evidence_staging_scope_check;
ALTER TABLE public.projectflow_drive_evidence_staging
  ADD CONSTRAINT projectflow_drive_evidence_staging_scope_check
  CHECK (scope IN ('task-progress','job-order','field-form','project-document','material-reference'));

CREATE OR REPLACE FUNCTION public.projectflow_create_material_request(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_items jsonb; v_item jsonb; v_count integer; v_line_id text;
  v_group_id text; v_project_id text:=''; v_task_id text:=''; v_subtask_id text:=''; v_task_title text:=''; v_subtask_title text:='';
  v_job_id text:=''; v_job_no text:=''; v_job_title text:=''; v_item_type text; v_name text; v_unit text; v_quantity numeric; v_cost numeric; v_purchase_reference text; v_required text; v_now text; v_records jsonb:='[]'::jsonb;
  v_task record; v_subtask record; v_row jsonb; v_reference_photo_file_id text; v_reference_photo_file_name text; v_reference_photo_mime_type text; v_stage_size bigint; v_total_photo_bytes bigint:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') OR NOT (v_roles && ARRAY['admin','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat membuat pengajuan material/tools.' USING ERRCODE='42501';
  END IF;
  v_items:=p_data->'items';
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' THEN
    IF coalesce(p_data->>'jobOrderId','')<>'' THEN
      v_items:=jsonb_build_array(jsonb_build_object('itemName',p_data->>'itemName','quantity',p_data->>'quantity','unit',p_data->>'unit','estimatedCost',p_data->>'estimatedCost','purchaseReference',p_data->>'purchaseReference'));
    ELSE RAISE EXCEPTION 'Daftar item pengajuan tidak valid.'; END IF;
  END IF;
  v_count:=jsonb_array_length(v_items);
  IF v_count<1 OR v_count>40 THEN RAISE EXCEPTION 'Tambahkan minimal satu barang; satu pengajuan maksimal berisi 40 barang.'; END IF;
  v_item_type:=CASE WHEN p_data->>'itemType'='tool' THEN 'tool' ELSE 'material' END;
  v_required:=coalesce(p_data->>'requiredDate','');
  IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;

  v_job_id:=coalesce(p_data->>'jobOrderId','');
  IF v_job_id<>'' THEN
    IF coalesce(p_data->>'projectId','')<>'' OR coalesce(p_data->>'taskId','')<>'' OR coalesce(p_data->>'subtaskId','')<>'' THEN RAISE EXCEPTION 'Satu pengajuan hanya dapat dikaitkan ke proyek/task atau Job Order.'; END IF;
    SELECT j."jobOrderNo",j."title" INTO v_job_no,v_job_title FROM projectflow_import."JobOrders" j
      WHERE j."id"=v_job_id AND j."status" IN ('assigned','in-progress','revision') AND lower(j."assignedTo")=lower(v_user.username) FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Pilih Job Order aktif yang ditugaskan kepada Anda.' USING ERRCODE='42501'; END IF;
  ELSE
    v_project_id:=coalesce(p_data->>'projectId',''); v_task_id:=coalesce(p_data->>'taskId',''); v_subtask_id:=coalesce(p_data->>'subtaskId','');
    SELECT t.* INTO v_task FROM projectflow_import."Tasks" t
      WHERE t."id"=v_task_id AND t."projectId"=v_project_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Pilih task pada proyek yang dipilih untuk mengaitkan permintaan.'; END IF;
    IF NOT public.projectflow_material_can_access_project(v_user,v_project_id) OR NOT (
      lower(v_task."assignedTo")=lower(v_user.username)
      OR (v_roles && ARRAY['admin','supervisor','coordinator'])
      OR (v_roles && ARRAY['technician','rnd'] AND EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=v_task_id AND lower(s."assignedTo")=lower(v_user.username)))
    ) THEN RAISE EXCEPTION 'Anda hanya dapat meminta kebutuhan untuk task yang ditugaskan kepada Anda atau task yang Anda kelola.' USING ERRCODE='42501'; END IF;
    v_task_title:=coalesce(v_task."title",'');
    IF v_subtask_id<>'' THEN
      SELECT s.* INTO v_subtask FROM projectflow_import."Subtasks" s
      WHERE s."id"=v_subtask_id AND s."taskId"=v_task_id AND lower(s."assignedTo")=lower(v_user.username);
      IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan hanya dapat dikaitkan ke subtask yang ditugaskan kepada Anda.' USING ERRCODE='42501'; END IF;
      v_subtask_title:=coalesce(v_subtask."text",'');
    ELSIF lower(v_task."assignedTo")<>lower(v_user.username) THEN
      RAISE EXCEPTION 'Pengajuan tingkat task hanya dapat dibuat oleh PIC task. Pilih subtask Anda jika hanya subtask yang ditugaskan kepada Anda.' USING ERRCODE='42501';
    END IF;
  END IF;

  v_group_id:=gen_random_uuid()::text; v_now:=now()::text;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) LOOP
    v_name:=trim(coalesce(v_item->>'itemName','')); v_unit:=trim(coalesce(v_item->>'unit','unit')); v_purchase_reference:=trim(coalesce(v_item->>'purchaseReference',''));
    v_reference_photo_file_id:=trim(coalesce(v_item->>'referencePhotoFileId',''));
    v_reference_photo_file_name:=coalesce(v_item->>'referencePhotoFileName','');
    v_reference_photo_mime_type:=lower(coalesce(v_item->>'referencePhotoMimeType',''));
    IF v_reference_photo_file_id<>'' THEN
      IF v_reference_photo_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$'
         OR length(v_reference_photo_file_name) NOT BETWEEN 1 AND 200
         OR v_reference_photo_mime_type NOT IN ('image/jpeg','image/png','image/webp','image/gif') THEN
        RAISE EXCEPTION 'Foto referensi barang tidak valid.';
      END IF;
      v_stage_size:=public.projectflow_consume_drive_evidence(v_reference_photo_file_id,'material-reference',coalesce(p_data->>'referencePhotoBatchId',''),v_reference_photo_file_name,v_reference_photo_mime_type);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto referensi tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_photo_bytes:=v_total_photo_bytes+v_stage_size;
      IF v_total_photo_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto referensi maksimal 25 MB.'; END IF;
    ELSE
      v_reference_photo_file_name:='';
      v_reference_photo_mime_type:='';
    END IF;
    IF v_name='' OR length(v_name)>200 THEN RAISE EXCEPTION 'Nama setiap barang wajib diisi (maksimal 200 karakter).'; END IF;
    IF length(v_purchase_reference)>2000 THEN RAISE EXCEPTION 'Referensi pembelian maksimal 2.000 karakter.'; END IF;
    BEGIN v_quantity:=(v_item->>'quantity')::numeric; v_cost:=coalesce(nullif(v_item->>'estimatedCost',''), '0')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah atau estimasi biaya tidak valid.'; END;
    IF v_quantity<=0 OR v_cost<0 OR v_quantity::text IN ('NaN','Infinity','-Infinity') OR v_cost::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah setiap barang harus lebih dari nol dan estimasi biaya tidak boleh negatif.'; END IF;
    IF v_unit='' THEN v_unit:='unit'; END IF;
    v_line_id:=CASE WHEN v_records='[]'::jsonb THEN v_group_id ELSE gen_random_uuid()::text END;
    v_row:=jsonb_build_object(
      'id',v_line_id,'requestGroupId',v_group_id,'projectId',v_project_id,'taskId',v_task_id,'subtaskId',v_subtask_id,
      'taskTitle',v_task_title,'subtaskTitle',v_subtask_title,'jobOrderId',v_job_id,'jobOrderNo',v_job_no,'jobOrderTitle',v_job_title,
      'itemType',v_item_type,'itemCode','','itemName',v_name,'quantity',v_quantity::text,'unit',v_unit,'requiredDate',v_required,
      'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'referencePhotoFileId',v_reference_photo_file_id,'referencePhotoFileName',v_reference_photo_file_name,'referencePhotoMimeType',v_reference_photo_mime_type,'referencePhotoFileUrl','','supplier','','status','warehouse-review','warehouseStatus','pending','warehouseAvailableQuantity','0','purchaseQuantity','0',
      'warehouseNote','','confirmedBy','','confirmedAt','','coordinatorApprovedBy','','coordinatorApprovedAt','','coordinatorApprovalNote',''
    ) || jsonb_build_object(
      'supervisorApprovedBy','','supervisorApprovedAt','','supervisorApprovalNote','','approvalRejectionBy','','approvalRejectionAt','','approvalRejectionNote','',
      'purchaseRequestApprovedBy','','purchaseRequestApprovedAt','','purchaseRequestReference','','provisionalPurchaseRequestReference','',
      'toolIssuedQuantity','0','toolReturnedQuantity','0','toolLoanStatus','not-issued','toolIssuedBy','','toolIssuedAt','',
      'toolReturnedBy','','toolReturnedAt','','toolReturnCondition','','toolReturnNote','','purchaseVerificationStatus','not-required',
      'supervisorVerifiedBy','','supervisorVerifiedAt','','supervisorVerificationNote','','coordinatorVerifiedBy','','coordinatorVerifiedAt','',
      'coordinatorVerificationNote','','purchaseOrderReference','','purchaseOrderBy','','purchaseOrderAt','','receivedQuantity','0','receivedBy','','receivedAt',''
    ) || jsonb_build_object(
      'handoverRecipientName','','handoverBy','','handoverAt','','handoverNote','','handoverDocumentReference','','approvalId','',
      'notes',coalesce(p_data->>'notes',''),'requestedBy',v_user.legacy_user_id,'createdAt',v_now,'updatedAt',v_now
    );
    INSERT INTO projectflow_import."Materials"
    SELECT r.* FROM jsonb_populate_record(NULL::projectflow_import."Materials",v_row) AS r;
    v_records:=v_records||jsonb_build_array(jsonb_build_object('id',v_line_id,'requestGroupId',v_group_id,'projectId',v_project_id,'taskId',v_task_id,'subtaskId',v_subtask_id,
      'taskTitle',v_task_title,'subtaskTitle',v_subtask_title,'jobOrderId',v_job_id,'jobOrderNo',v_job_no,'jobOrderTitle',v_job_title,'itemType',v_item_type,'itemCode','',
      'itemName',v_name,'quantity',v_quantity,'unit',v_unit,'requiredDate',v_required,'estimatedCost',v_cost,'purchaseReference',v_purchase_reference,'referencePhotoFileId',v_reference_photo_file_id,'referencePhotoFileName',v_reference_photo_file_name,'referencePhotoMimeType',v_reference_photo_mime_type,'referencePhotoFileUrl','','supplier','','status','warehouse-review','warehouseStatus','pending',
      'warehouseAvailableQuantity',0,'purchaseQuantity',0,'toolIssuedQuantity',0,'toolReturnedQuantity',0,'toolLoanStatus','not-issued','requestedBy',v_user.legacy_user_id,'createdAt',v_now,'updatedAt',v_now));
  END LOOP;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'create',v_group_id,'Membuat satu pengajuan '||CASE WHEN v_item_type='tool' THEN 'tools' ELSE 'material' END||' berisi '||v_count||' jenis barang.');
  RETURN jsonb_build_object('success',true,'id',v_group_id,'requestGroupId',v_group_id,'records',v_records,'record',v_records->0,'message','Satu pengajuan berhasil dibuat dengan '||v_count||' jenis barang.');
END;
$$;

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
  v_is_privileged boolean;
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


CREATE OR REPLACE FUNCTION public.projectflow_bulk_review_material_requests(p_group_ids text[],p_note text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_group text;
  v_line record;
  v_result jsonb;
  v_approved integer:=0;
  v_seen integer:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['coordinator','supervisor']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat menyetujui permintaan Material & Tools.' USING ERRCODE='42501';
  END IF;
  IF length(coalesce(p_note,''))>2000 THEN RAISE EXCEPTION 'Catatan persetujuan maksimal 2.000 karakter.'; END IF;
  IF coalesce(cardinality(p_group_ids),0)<1 OR cardinality(p_group_ids)>100 THEN
    RAISE EXCEPTION 'Pilih 1 sampai 100 transaksi untuk persetujuan massal.';
  END IF;
  FOR v_group IN
    SELECT DISTINCT trim(x) FROM unnest(p_group_ids) AS u(x) WHERE trim(x)<>''
  LOOP
    v_seen:=v_seen+1;
    FOR v_line IN
      SELECT m."id"
      FROM projectflow_import."Materials" m
      WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
        AND m."requestedBy" IS DISTINCT FROM v_user.legacy_user_id
        AND ((m."status"='coordinator-review' AND 'coordinator'=ANY(v_roles))
          OR (m."status"='supervisor-review' AND 'supervisor'=ANY(v_roles)))
        AND public.projectflow_material_request_visible(v_user,m)
      ORDER BY m."createdAt",m."id"
      FOR UPDATE
    LOOP
      v_result:=public.projectflow_material_action('reviewMaterialRequest',jsonb_build_array(v_line."id",'approved',coalesce(p_note,'')));
      v_approved:=v_approved+1;
    END LOOP;
  END LOOP;
  IF v_seen=0 OR v_approved=0 THEN
    RAISE EXCEPTION 'Tidak ada item terpilih yang sedang menunggu persetujuan role Anda.';
  END IF;
  RETURN jsonb_build_object('success',true,'approvedCount',v_approved,'message',v_approved::text||' item Material & Tools berhasil disetujui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_material_reference_image(p_group_id text,p_item_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_item projectflow_import."Materials"%ROWTYPE;
  v_file_id text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['admin','project_manager','warehouse','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat melihat foto referensi.' USING ERRCODE='42501';
  END IF;
  SELECT m.* INTO v_item FROM projectflow_import."Materials" m
  WHERE m."id"=p_item_id AND coalesce(nullif(m."requestGroupId",''),m."id")=p_group_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Foto referensi tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501';
  END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN
    RAISE EXCEPTION 'Foto referensi tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501';
  END IF;
  v_file_id:=coalesce(v_item."referencePhotoFileId",'');
  IF v_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$'
     OR lower(coalesce(v_item."referencePhotoMimeType",'')) NOT IN ('image/jpeg','image/png','image/webp','image/gif') THEN
    RAISE EXCEPTION 'Foto referensi tidak tersedia.';
  END IF;
  RETURN jsonb_build_object('fileId',v_file_id,'fileName',coalesce(v_item."referencePhotoFileName",''),'mimeType',lower(v_item."referencePhotoMimeType"));
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_bulk_review_material_requests(text[],text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_bulk_review_material_requests(text[],text) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_material_reference_image(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_material_reference_image(text,text) TO authenticated;

REVOKE ALL ON FUNCTION public.projectflow_create_material_request(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_create_material_request(jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_update_material_request(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_update_material_request(text,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.projectflow_delete_material_request(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_material_request(text) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
