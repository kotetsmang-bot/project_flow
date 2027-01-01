-- Pengajuan material/tools multi-item dan alur Warehouse, persetujuan, PR, PO,
-- penerimaan, serah terima, pinjam, dan kembali.
-- Jalankan setelah 06_job_order_api.sql.
BEGIN;

-- Keep the requester purchasing hint available for this API and direct SQL deployments.
ALTER TABLE projectflow_import."Materials"
  ADD COLUMN IF NOT EXISTS "purchaseReference" text;

-- Indeks untuk transaksi multi-item, antrean status, dan konteks pekerjaan.
CREATE INDEX IF NOT EXISTS projectflow_materials_group_created_idx
  ON projectflow_import."Materials" ("requestGroupId", "createdAt", "id");
CREATE INDEX IF NOT EXISTS projectflow_materials_status_created_idx
  ON projectflow_import."Materials" ("status", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_materials_requester_created_idx
  ON projectflow_import."Materials" ("requestedBy", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_materials_job_status_idx
  ON projectflow_import."Materials" ("jobOrderId", "status");
CREATE INDEX IF NOT EXISTS projectflow_tool_transactions_material_created_idx
  ON projectflow_import."ToolTransactions" ("materialId", "createdAt" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_material_can_access_project(p_user public.projectflow_app_users,p_project_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM projectflow_import."Projects" p
    WHERE p."id"=p_project_id AND (
      public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','director','project_manager']
      OR lower(p_user.username)=lower(coalesce(p."manager",''))
      OR lower(p_user.username)=lower(coalesce(p."supervisor",''))
      OR lower(p_user.username)=ANY(public.projectflow_project_member_list(p."members"))
      OR EXISTS (
        SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (
          lower(t."assignedTo")=lower(p_user.username) OR lower(t."coordinator")=lower(p_user.username)
          OR EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=t."id" AND lower(s."assignedTo")=lower(p_user.username))
        )
      )
    )
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_request_visible(p_user public.projectflow_app_users,p_material projectflow_import."Materials")
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE
    WHEN coalesce(p_material."jobOrderId",'')<>'' THEN EXISTS (
      SELECT 1 FROM projectflow_import."JobOrders" j WHERE j."id"=p_material."jobOrderId" AND (
        public.projectflow_role_list(p_user.role,p_user.additional_roles) && ARRAY['admin','project_manager','supervisor','warehouse']
        OR p_material."requestedBy"=p_user.legacy_user_id
        OR lower(p_user.username) IN (lower(coalesce(j."assignedTo",'')),lower(coalesce(j."issuedBy",'')),lower(coalesce(j."approverUsername",'')))
        OR ('coordinator'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles)) AND (
          p_material."status" IN ('coordinator-review','purchase-verification','purchase-needed')
          OR p_material."coordinatorApprovedBy"=p_user.legacy_user_id OR p_material."coordinatorVerifiedBy"=p_user.legacy_user_id
          OR p_material."approvalRejectionBy"=p_user.legacy_user_id
        ))
      )
    )
    WHEN coalesce(p_material."projectId",'')<>'' THEN (
      'warehouse'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles))
      OR public.projectflow_material_can_access_project(p_user,p_material."projectId")
      OR ('coordinator'=ANY(public.projectflow_role_list(p_user.role,p_user.additional_roles)) AND (
        p_material."status"='coordinator-review'
        OR (p_material."status" IN ('purchase-verification','purchase-needed') AND coalesce(p_material."coordinatorVerifiedBy",'')='')
        OR p_material."coordinatorApprovedBy"=p_user.legacy_user_id OR p_material."coordinatorVerifiedBy"=p_user.legacy_user_id
        OR p_material."approvalRejectionBy"=p_user.legacy_user_id
      ))
    )
    ELSE false
  END
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_group_key(p_id text)
RETURNS text LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(nullif(m."requestGroupId",''),m."id") FROM projectflow_import."Materials" m WHERE m."id"=p_id
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_patch_line(p_id text,p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_set_list text; v_updated integer;
BEGIN
  SELECT string_agg(format('%1$I=(jsonb_populate_record(m,$1)).%1$I',column_name),',')
  INTO v_set_list FROM information_schema.columns
  WHERE table_schema='projectflow_import' AND table_name='Materials' AND column_name<>'id';
  IF v_set_list IS NULL THEN RAISE EXCEPTION 'Struktur tabel Material tidak tersedia.'; END IF;
  EXECUTE format('UPDATE projectflow_import."Materials" m SET %s WHERE m."id"=$2',v_set_list) USING p_patch,p_id;
  GET DIAGNOSTICS v_updated=ROW_COUNT;
  IF v_updated=0 THEN RAISE EXCEPTION 'Barang pada pengajuan tidak ditemukan.'; END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_patch_group(p_group_id text,p_patch jsonb)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_line_id text;
BEGIN
  FOR v_line_id IN SELECT m."id" FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=p_group_id ORDER BY m."createdAt",m."id" FOR UPDATE
  LOOP
    PERFORM public.projectflow_material_patch_line(v_line_id,p_patch);
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_quantity_map(p_ids text[],p_value jsonb,p_label text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_map jsonb:='{}'::jsonb; v_entry jsonb; v_id text; v_qty numeric; v_id_count integer;
BEGIN
  v_id_count:=coalesce(array_length(p_ids,1),0);
  IF v_id_count=0 THEN RAISE EXCEPTION 'Daftar barang untuk % tidak tersedia.',p_label; END IF;
  IF jsonb_typeof(p_value)='array' THEN
    FOR v_entry IN SELECT value FROM jsonb_array_elements(p_value) LOOP
      v_id:=coalesce(v_entry->>'id',v_entry->>'itemId',v_entry->>'materialId','');
      IF v_id='' OR NOT v_id=ANY(p_ids) OR v_map ? v_id THEN RAISE EXCEPTION 'Daftar % berisi barang yang tidak valid atau duplikat.',p_label; END IF;
      BEGIN v_qty:=(v_entry->>'quantity')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END;
      IF v_qty IS NULL OR v_qty::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END IF;
      v_map:=v_map||jsonb_build_object(v_id,v_qty);
    END LOOP;
  ELSIF v_id_count=1 THEN
    BEGIN v_qty:=(p_value #>> '{}')::numeric; EXCEPTION WHEN OTHERS THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END;
    IF v_qty IS NULL OR v_qty::text IN ('NaN','Infinity','-Infinity') THEN RAISE EXCEPTION 'Jumlah % tidak valid.',p_label; END IF;
    v_map:=jsonb_build_object(p_ids[1],v_qty);
  ELSE
    RAISE EXCEPTION 'Masukkan jumlah % untuk setiap barang dalam pengajuan.',p_label;
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(p_ids) AS item_id(value) WHERE NOT (v_map ? value)) THEN RAISE EXCEPTION 'Jumlah % harus dicatat untuk setiap barang.',p_label; END IF;
  RETURN v_map;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_material_log(p_user_id text,p_action text,p_entity_id text,p_details text)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
BEGIN
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (gen_random_uuid()::text,p_user_id,p_action,'materials',p_entity_id,p_details,now()::text);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_materials(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_portfolio boolean; v_warehouse_only boolean; v_can_choose_context boolean;
  v_materials jsonb; v_tasks jsonb; v_subtasks jsonb; v_jobs jsonb; v_projects jsonb; v_transactions jsonb; v_users jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') THEN RAISE EXCEPTION 'Menu Material & Tools Tracker belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_portfolio:=v_roles && ARRAY['admin','project_manager','director'];
  v_warehouse_only:='warehouse'=ANY(v_roles) AND cardinality(v_roles)=1;
  v_can_choose_context:=NOT ('warehouse'=ANY(v_roles)) OR 'technician'=ANY(v_roles);

  SELECT coalesce(jsonb_agg(
    to_jsonb(m)||jsonb_build_object('estimatedCost',CASE WHEN v_portfolio THEN m."estimatedCost" ELSE '' END)
    ORDER BY m."createdAt" DESC,m."id" DESC),'[]'::jsonb)
  INTO v_materials FROM projectflow_import."Materials" m
  WHERE public.projectflow_material_request_visible(v_user,m);

  IF v_can_choose_context THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',t."id",'projectId',t."projectId",'title',t."title",'assignedTo',t."assignedTo") ORDER BY t."title"),'[]'::jsonb)
    INTO v_tasks FROM projectflow_import."Tasks" t
    WHERE (lower(t."assignedTo")=lower(v_user.username) OR EXISTS (
      SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."taskId"=t."id" AND lower(s."assignedTo")=lower(v_user.username)
    )) AND (
      v_portfolio OR NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=lower(trim(t."assignedTo")) AND 'project_manager'=ANY(public.projectflow_role_list(u.role,u.additional_roles)) )
    );
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',s."id",'taskId',s."taskId",'projectId',t."projectId",'text',s."text",'assignedTo',s."assignedTo") ORDER BY s."text"),'[]'::jsonb)
    INTO v_subtasks FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE lower(s."assignedTo")=lower(v_user.username) AND public.projectflow_task_visible_to_user(v_user,t."id")
      AND public.projectflow_subtask_visible_to_user(v_user,s."id");
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',j."id",'jobOrderNo',j."jobOrderNo",'title',coalesce(nullif(j."title",''),'Job Order'),
      'scheduledDate',j."scheduledDate",'finishDate',coalesce(nullif(j."finishDate",''),j."scheduledDate"),'targetTime',j."targetTime",'status',j."status")
      ORDER BY coalesce(nullif(j."finishDate",''),j."scheduledDate"),j."targetTime"),'[]'::jsonb)
    INTO v_jobs FROM projectflow_import."JobOrders" j WHERE lower(j."assignedTo")=lower(v_user.username) AND j."status" IN ('assigned','in-progress','revision');
  ELSE
    v_tasks:='[]'::jsonb; v_subtasks:='[]'::jsonb; v_jobs:='[]'::jsonb;
  END IF;

  IF v_warehouse_only THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('projectId',p."id",'projectName',p."name") ORDER BY p."name"),'[]'::jsonb) INTO v_projects
    FROM projectflow_import."Projects" p;
    SELECT coalesce(jsonb_agg(jsonb_build_object('id',u.legacy_user_id,'fullName',u.full_name) ORDER BY u.full_name),'[]'::jsonb) INTO v_users
    FROM public.projectflow_app_users u WHERE u.status='active' AND u.legacy_user_id IN (
      SELECT DISTINCT referenced.user_id FROM projectflow_import."Materials" m
      CROSS JOIN LATERAL unnest(ARRAY[m."requestedBy",m."coordinatorApprovedBy",m."supervisorApprovedBy",m."purchaseRequestApprovedBy",m."purchaseOrderBy",m."confirmedBy",m."receivedBy",m."handoverBy",m."toolIssuedBy",m."toolReturnedBy"]) referenced(user_id)
      WHERE public.projectflow_material_request_visible(v_user,m) AND coalesce(referenced.user_id,'')<>''
    );
  ELSE
    v_projects:='[]'::jsonb; v_users:='[]'::jsonb;
  END IF;

  IF 'warehouse'=ANY(v_roles) OR 'admin'=ANY(v_roles) THEN
    SELECT coalesce(jsonb_agg(to_jsonb(tr) ORDER BY tr."createdAt",tr."id"),'[]'::jsonb) INTO v_transactions
    FROM projectflow_import."ToolTransactions" tr WHERE EXISTS (
      SELECT 1 FROM projectflow_import."Materials" m WHERE m."id"=tr."materialId" AND public.projectflow_material_request_visible(v_user,m)
    );
  ELSE v_transactions:='[]'::jsonb; END IF;

  RETURN jsonb_build_object('materials',coalesce(v_materials,'[]'::jsonb),'materialTaskOptions',coalesce(v_tasks,'[]'::jsonb),
    'materialSubtaskOptions',coalesce(v_subtasks,'[]'::jsonb),'materialJobOrderOptions',coalesce(v_jobs,'[]'::jsonb),
    'materialProjectReferences',coalesce(v_projects,'[]'::jsonb),'toolTransactions',coalesce(v_transactions,'[]'::jsonb),'users',coalesce(v_users,'[]'::jsonb));
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_material_request(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_items jsonb; v_item jsonb; v_count integer; v_line_id text;
  v_group_id text; v_project_id text:=''; v_task_id text:=''; v_subtask_id text:=''; v_task_title text:=''; v_subtask_title text:='';
  v_job_id text:=''; v_job_no text:=''; v_job_title text:=''; v_item_type text; v_name text; v_unit text; v_quantity numeric; v_cost numeric; v_purchase_reference text; v_required text; v_now text; v_records jsonb:='[]'::jsonb;
  v_task record; v_subtask record; v_row jsonb;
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
      'estimatedCost',v_cost::text,'purchaseReference',v_purchase_reference,'supplier','','status','warehouse-review','warehouseStatus','pending','warehouseAvailableQuantity','0','purchaseQuantity','0',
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
      'itemName',v_name,'quantity',v_quantity,'unit',v_unit,'requiredDate',v_required,'estimatedCost',v_cost,'purchaseReference',v_purchase_reference,'supplier','','status','warehouse-review','warehouseStatus','pending',
      'warehouseAvailableQuantity',0,'purchaseQuantity',0,'toolIssuedQuantity',0,'toolReturnedQuantity',0,'toolLoanStatus','not-issued','requestedBy',v_user.legacy_user_id,'createdAt',v_now,'updatedAt',v_now));
  END LOOP;
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'create',v_group_id,'Membuat satu pengajuan '||CASE WHEN v_item_type='tool' THEN 'tools' ELSE 'material' END||' berisi '||v_count||' jenis barang.');
  RETURN jsonb_build_object('success',true,'id',v_group_id,'requestGroupId',v_group_id,'records',v_records,'record',v_records->0,'message','Satu pengajuan berhasil dibuat dengan '||v_count||' jenis barang.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_material_request(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_item projectflow_import."Materials"%ROWTYPE; v_group text; v_patch jsonb; v_required text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials') OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat memperbarui pengajuan ini.' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_item FROM projectflow_import."Materials" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Pengajuan material/tools tidak ditemukan.'; END IF;
  IF NOT public.projectflow_material_request_visible(v_user,v_item) THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke konteks pengajuan ini.' USING ERRCODE='42501'; END IF;
  IF (v_roles && ARRAY['technician','rnd']) AND NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) AND v_item."requestedBy" IS DISTINCT FROM v_user.legacy_user_id THEN
    RAISE EXCEPTION 'Teknisi hanya dapat memperbarui pengajuan yang mereka buat.' USING ERRCODE='42501';
  END IF;
  v_patch:='{}'::jsonb;
  IF p_data ? 'requiredDate' THEN
    v_required:=coalesce(p_data->>'requiredDate','');
    IF v_required<>'' AND v_required !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal kebutuhan tidak valid.'; END IF;
    v_patch:=v_patch||jsonb_build_object('requiredDate',v_required);
  END IF;
  IF p_data ? 'notes' THEN v_patch:=v_patch||jsonb_build_object('notes',coalesce(p_data->>'notes','')); END IF;
  IF v_patch='{}'::jsonb THEN RAISE EXCEPTION 'Tidak ada perubahan pengajuan yang dapat disimpan.'; END IF;
  v_patch:=v_patch||jsonb_build_object('updatedAt',now()::text);
  v_group:=coalesce(nullif(v_item."requestGroupId",''),v_item."id");
  PERFORM public.projectflow_material_patch_group(v_group,v_patch);
  PERFORM public.projectflow_material_log(v_user.legacy_user_id,'update',v_group,'Memperbarui tanggal kebutuhan atau catatan pengajuan.');
  RETURN jsonb_build_object('success',true,'requestGroupId',v_group,'message','Pengajuan berhasil diperbarui.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_update_material_request(text,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_update_material_request(text,jsonb) TO authenticated;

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
