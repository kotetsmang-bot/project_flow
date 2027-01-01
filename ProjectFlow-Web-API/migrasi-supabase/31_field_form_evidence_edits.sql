-- Migration 31: Support inline editing of saved photo captions and dates (evidenceEdits)
-- on BAPP (projectflow_update_field_form) and Surat Jalan (projectflow_update_delivery_note_form).
-- SIK (work-permit) IDENTITY:* rows are intentionally untouched.

CREATE OR REPLACE FUNCTION public.projectflow_update_delivery_note_form(p_form_id text, p_data jsonb, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_form projectflow_import."FieldForms"%ROWTYPE;
  v_roles text[];
  v_remove jsonb;
  v_remove_ids text[]:=ARRAY[]::text[];
  v_edits jsonb;
  v_edit jsonb;
  v_edit_id text;
  v_edit_caption text;
  v_edit_date text;
  v_file jsonb;
  v_file_id text;
  v_file_name text;
  v_mime text;
  v_size bigint;
  v_total_bytes numeric:=0;
  v_date date;
  v_now text:=now()::text;
  v_form_no text;
  v_title text;
  v_sender text;
  v_sender_pic text;
  v_sender_phone text;
  v_recipient text;
  v_recipient_pic text;
  v_reference text;
  v_address text;
  v_location text;
  v_phone text;
  v_vehicle text;
  v_driver text;
  v_notes text;
  v_items jsonb;
  v_clean_items jsonb:='[]'::jsonb;
  v_item jsonb;
  v_quantity numeric;
  v_existing_count integer;
  v_seen_files text[]:=ARRAY[]::text[];
  v_cleanup_drive jsonb:='[]'::jsonb;
  v_cleanup_storage jsonb:='[]'::jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms')
    OR NOT public.projectflow_field_form_actor_can_create() THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses untuk mengubah Surat Jalan.' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_form FROM projectflow_import."FieldForms" WHERE "id"=p_form_id FOR UPDATE;
  IF NOT FOUND OR v_form."formType"<>'delivery-note' THEN RAISE EXCEPTION 'Surat Jalan tidak ditemukan.'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF v_form."technicianId" IS DISTINCT FROM v_user.legacy_user_id AND NOT (v_roles && ARRAY['admin','project_manager']) THEN
    RAISE EXCEPTION 'Hanya pembuat dokumen, administrator, atau project manager yang dapat mengubah Surat Jalan.' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data Surat Jalan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Maksimal 10 foto bukti untuk satu Surat Jalan.'; END IF;
  v_remove:=coalesce(p_data->'removeEvidenceIds','[]'::jsonb);
  IF jsonb_typeof(v_remove) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar foto yang dihapus tidak valid.'; END IF;
  SELECT coalesce(array_agg(value),ARRAY[]::text[]) INTO v_remove_ids FROM jsonb_array_elements_text(v_remove) AS x(value);
  IF EXISTS(SELECT 1 FROM unnest(v_remove_ids) AS r(id) WHERE NOT EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=r.id)) THEN
    RAISE EXCEPTION 'Daftar foto tidak cocok dengan Surat Jalan ini.' USING ERRCODE='42501';
  END IF;
  v_form_no:=trim(coalesce(p_data->>'formNo',v_form."formNo",''));
  IF v_form_no='' OR length(v_form_no)>100 THEN RAISE EXCEPTION 'Nomor Surat Jalan wajib diisi (maksimal 100 karakter).'; END IF;
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE f."id"<>p_form_id AND lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor Surat Jalan sudah digunakan.'; END IF;
  IF coalesce(p_data->>'issueDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END IF;
  BEGIN v_date:=(p_data->>'issueDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END;
  v_sender:=trim(coalesce(p_data->>'senderName','')); v_sender_pic:=trim(coalesce(p_data->>'senderPic','')); v_sender_phone:=trim(coalesce(p_data->>'senderPhone',''));
  v_recipient:=trim(coalesce(p_data->>'recipientName','')); v_recipient_pic:=trim(coalesce(p_data->>'recipientPic',''));
  v_reference:=trim(coalesce(p_data->>'referenceNo','')); v_address:=trim(coalesce(p_data->>'recipientAddress',p_data->>'destination',''));
  v_location:=trim(coalesce(p_data->>'location','')); v_phone:=trim(coalesce(p_data->>'recipientPhone',''));
  v_vehicle:=trim(coalesce(p_data->>'vehicle','')); v_driver:=trim(coalesce(p_data->>'driverName','')); v_notes:=trim(coalesce(p_data->>'notes',''));
  IF v_sender='' OR length(v_sender)>200 OR length(v_sender_pic)>160 OR length(v_sender_phone)>40 OR v_recipient='' OR length(v_recipient)>200 OR length(v_recipient_pic)>160
    OR length(v_reference)>120 OR v_address='' OR length(v_address)>1000 OR length(v_location)>200 OR length(v_phone)>40
    OR length(v_vehicle)>160 OR length(v_driver)>160 OR length(v_notes)>2000 THEN RAISE EXCEPTION 'Lengkapi pengirim, penerima, alamat dan periksa panjang data Surat Jalan.'; END IF;
  v_items:=coalesce(p_data->'items','[]'::jsonb);
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items)<1 OR jsonb_array_length(v_items)>40 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 40 rincian barang.'; END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) AS x(value) LOOP
    BEGIN v_quantity:=(v_item->>'quantity')::numeric; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Jumlah barang harus angka lebih dari nol.'; END;
    IF length(coalesce(v_item->>'koliNumber',''))>100 OR trim(coalesce(v_item->>'description',''))=''
      OR length(v_item->>'description')>300 OR v_quantity<=0 OR trim(coalesce(v_item->>'unit',''))=''
      OR length(v_item->>'unit')>40 THEN RAISE EXCEPTION 'Periksa nomor koli, nama, jumlah, dan unit barang.'; END IF;
    v_clean_items:=v_clean_items||jsonb_build_array(jsonb_build_object('koliNumber',trim(coalesce(v_item->>'koliNumber','')),
      'description',trim(v_item->>'description'),'quantity',v_quantity,'unit',trim(v_item->>'unit')));
  END LOOP;
  SELECT count(*)::integer INTO v_existing_count FROM projectflow_import."FieldFormEvidence" e
    WHERE e."fieldFormId"=p_form_id AND NOT (e."id"=ANY(v_remove_ids));
  IF v_existing_count+jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Maksimal 10 foto bukti untuk satu Surat Jalan.'; END IF;

  v_title:='Surat Jalan · '||v_recipient;
  UPDATE projectflow_import."FieldForms" SET "formNo"=v_form_no,"projectId"='',"projectName"='',"title"=v_title,
    "siteName"=left(coalesce(nullif(v_location,''),v_address),200),"unitName"=v_vehicle,"workDate"=v_date::text,
    "conclusion"=v_notes,"approverName"=v_recipient,
    "formDataJson"=jsonb_build_object('senderName',v_sender,'senderPic',v_sender_pic,'senderPhone',v_sender_phone,'recipientName',v_recipient,'recipientPic',v_recipient_pic,'referenceNo',v_reference,
      'recipientAddress',v_address,'destination',v_address,'location',v_location,'recipientPhone',v_phone,'vehicle',v_vehicle,
      'driverName',v_driver,'notes',v_notes,'showTelkomselLogo',lower(coalesce(p_data->>'showTelkomselLogo','true'))<>'false','items',v_clean_items)::text,
    "updatedAt"=v_now WHERE "id"=p_form_id;

  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) AS x(value) LOOP
    v_file_id:=coalesce(v_file->>'fileId',''); v_file_name:=left(coalesce(v_file->>'fileName',''),200); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_file_id=ANY(v_seen_files) THEN RAISE EXCEPTION 'Foto bukti Surat Jalan duplikat.'; END IF;
    v_seen_files:=array_append(v_seen_files,v_file_id);
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR v_file_name='' OR v_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN
      RAISE EXCEPTION 'Lampiran foto Surat Jalan tidak valid.';
    END IF;
    v_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),v_file_name,v_mime);
    IF v_size IS NULL OR v_size<=0 OR v_size>10*1024*1024 THEN RAISE EXCEPTION 'Foto Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    v_total_bytes:=v_total_bytes+v_size;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,p_form_id,v_file_id,v_file_name,v_mime,'','',coalesce(nullif(v_file->>'photoDate',''),v_date::text),left(coalesce(v_file->>'caption',''),500),v_user.legacy_user_id,v_now);
  END LOOP;
  IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto bukti maksimal 25 MB.'; END IF;

  v_edits:=coalesce(p_data->'evidenceEdits','[]'::jsonb);
  IF jsonb_typeof(v_edits) IS DISTINCT FROM 'array' OR jsonb_array_length(v_edits)>20 THEN
    RAISE EXCEPTION 'Daftar perubahan keterangan foto tidak valid.';
  END IF;
  FOR v_edit IN SELECT value FROM jsonb_array_elements(v_edits) AS x(value) LOOP
    IF jsonb_typeof(v_edit) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Daftar perubahan keterangan foto tidak valid.';
    END IF;
    v_edit_id:=trim(coalesce(v_edit->>'id',''));
    CONTINUE WHEN v_edit_id='' OR v_edit_id=ANY(v_remove_ids);
    IF NOT EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=v_edit_id) THEN
      RAISE EXCEPTION 'Daftar lampiran yang diubah tidak cocok dengan dokumen ini.' USING ERRCODE='42501';
    END IF;
    v_edit_caption:=trim(coalesce(v_edit->>'caption',''));
    IF length(v_edit_caption)>500 THEN
      RAISE EXCEPTION 'Keterangan foto maksimal 500 karakter.';
    END IF;
    v_edit_date:=trim(coalesce(v_edit->>'photoDate',''));
    IF v_edit_date<>'' THEN
      IF v_edit_date !~ '^\d{4}-\d{2}-\d{2}$' THEN
        RAISE EXCEPTION 'Tanggal foto tidak valid.';
      END IF;
      BEGIN PERFORM v_edit_date::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal foto tidak valid.'; END;
    END IF;
    UPDATE projectflow_import."FieldFormEvidence"
       SET "caption"=v_edit_caption,
           "photoDate"=CASE WHEN v_edit_date<>'' THEN v_edit_date ELSE "photoDate" END
     WHERE "id"=v_edit_id AND "fieldFormId"=p_form_id;
  END LOOP;

  SELECT coalesce(jsonb_agg(CASE WHEN e."fileId" LIKE 'drive:%' THEN substr(e."fileId",7) ELSE e."fileId" END)
           FILTER(WHERE e."fileId" LIKE 'drive:%' OR (e."fileId" !~ '^storage:' AND e."fileId" ~ '^[A-Za-z0-9_-]{15,200}$')),'[]'::jsonb),
         coalesce(jsonb_agg(substr(e."fileId",9)) FILTER(WHERE e."fileId" LIKE 'storage:%'),'[]'::jsonb)
    INTO v_cleanup_drive,v_cleanup_storage
    FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=ANY(v_remove_ids);
  DELETE FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=ANY(v_remove_ids);
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
    VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','field_form',p_form_id,'Memperbarui Surat Jalan '||v_form_no,v_now);
  RETURN jsonb_build_object('success',true,'id',p_form_id,'formNo',v_form_no,'message','Perubahan Surat Jalan berhasil disimpan.',
    'cleanupDriveFileIds',v_cleanup_drive,'cleanupStoragePaths',v_cleanup_storage);
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_update_field_form(p_form_id text, p_data jsonb, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_form projectflow_import."FieldForms"%ROWTYPE;
  v_roles text[];
  v_remove jsonb;
  v_edits jsonb;
  v_edit jsonb;
  v_edit_id text;
  v_edit_caption text;
  v_edit_date text;
  v_file jsonb;
  v_form_data jsonb;
  v_schedules jsonb;
  v_items jsonb;
  v_work_types jsonb;
  v_activities jsonb;
  v_materials jsonb;
  v_inspections jsonb;
  v_new_indices integer[] := ARRAY[]::integer[];
  v_index integer;
  v_file_id text;
  v_mime text;
  v_name text;
  v_size bigint;
  v_total_bytes numeric := 0;
  v_identity_size bigint;
  v_identity_id text;
  v_old_identity_id text;
  v_cleanup_drive jsonb := '[]'::jsonb;
  v_cleanup_storage jsonb := '[]'::jsonb;
  v_removed_drive jsonb := '[]'::jsonb;
  v_removed_storage jsonb := '[]'::jsonb;
  v_now text := now()::text;
  v_date date;
  v_form_no text;
  v_title text;
  v_project_id text;
  v_project_name text := '';
  v_site text;
  v_unit text;
  v_sender text;
  v_recipient text;
  v_destination text;
  v_vehicle text;
  v_driver text;
  v_notes text;
  v_quantity numeric;
  v_team_count integer;
  v_existing_count integer;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
    WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms')
    OR NOT public.projectflow_field_form_actor_can_create() THEN
    RAISE EXCEPTION 'Anda tidak memiliki akses untuk mengubah Form Lapangan.' USING ERRCODE='42501';
  END IF;
  SELECT * INTO v_form FROM projectflow_import."FieldForms" WHERE "id"=p_form_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Dokumen tidak ditemukan.'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF v_form."technicianId" IS DISTINCT FROM v_user.legacy_user_id
    AND NOT (v_roles && ARRAY['admin','project_manager']) THEN
    RAISE EXCEPTION 'Hanya pembuat dokumen, administrator, atau project manager yang dapat mengubah form ini.' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Data form tidak valid.';
  END IF;
  v_remove:=coalesce(p_data->'removeEvidenceIds','[]'::jsonb);
  IF jsonb_typeof(v_remove) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar lampiran yang dihapus tidak valid.'; END IF;
  IF EXISTS(
    SELECT 1 FROM jsonb_array_elements_text(v_remove) r(id)
    WHERE NOT EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=r.id)
  ) THEN RAISE EXCEPTION 'Daftar lampiran tidak cocok dengan dokumen ini.' USING ERRCODE='42501'; END IF;
  v_form_no:=trim(coalesce(p_data->>'formNo',v_form."formNo",''));
  IF v_form_no='' OR length(v_form_no)>100 THEN RAISE EXCEPTION 'Nomor dokumen wajib diisi (maksimal 100 karakter).'; END IF;
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE f."id"<>p_form_id AND lower(f."formNo")=lower(v_form_no)) THEN
    RAISE EXCEPTION 'Nomor dokumen sudah digunakan.';
  END IF;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN
    SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
  END IF;

  IF v_form."formType"='delivery-note' THEN
    IF jsonb_array_length(p_evidence)>0 THEN RAISE EXCEPTION 'Surat Jalan tidak menerima lampiran pada bagian ini.'; END IF;
    IF coalesce(p_data->>'issueDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END IF;
    BEGIN v_date:=(p_data->>'issueDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END;
    v_sender:=trim(coalesce(p_data->>'senderName','')); v_recipient:=trim(coalesce(p_data->>'recipientName',''));
    v_destination:=trim(coalesce(p_data->>'destination','')); v_vehicle:=trim(coalesce(p_data->>'vehicle',''));
    v_driver:=trim(coalesce(p_data->>'driverName','')); v_notes:=trim(coalesce(p_data->>'notes',''));
    IF v_sender='' OR length(v_sender)>200 OR v_recipient='' OR length(v_recipient)>200 OR v_destination='' OR length(v_destination)>1000 OR length(v_vehicle)>160 OR length(v_driver)>160 OR length(v_notes)>2000 THEN
      RAISE EXCEPTION 'Lengkapi pengirim, penerima, tujuan, serta periksa panjang isian.';
    END IF;
    v_items:=coalesce(p_data->'items','[]'::jsonb);
    IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items)<1 OR jsonb_array_length(v_items)>40 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 40 rincian barang.'; END IF;
    FOR v_file IN SELECT value FROM jsonb_array_elements(v_items) LOOP
      BEGIN v_quantity:=(v_file->>'quantity')::numeric; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Jumlah barang harus angka lebih dari nol.'; END;
      IF trim(coalesce(v_file->>'description',''))='' OR length(v_file->>'description')>300 OR v_quantity<=0 OR trim(coalesce(v_file->>'unit',''))='' OR length(v_file->>'unit')>40 OR length(coalesce(v_file->>'condition',''))>160 THEN RAISE EXCEPTION 'Periksa nama, jumlah, satuan, dan kondisi barang.'; END IF;
    END LOOP;
    UPDATE projectflow_import."FieldForms" SET "formNo"=v_form_no,"projectId"=v_project_id,"projectName"=v_project_name,
      "title"='Surat Jalan · '||v_recipient,"siteName"=left(v_destination,200),"unitName"=v_vehicle,"workDate"=v_date::text,
      "conclusion"=v_notes,"approverName"=v_recipient,"formDataJson"=jsonb_build_object('senderName',v_sender,'recipientName',v_recipient,'destination',v_destination,'vehicle',v_vehicle,'driverName',v_driver,'notes',v_notes,'items',v_items)::text,
      "updatedAt"=v_now WHERE "id"=p_form_id;
    v_title:='Surat Jalan · '||v_recipient;

  ELSIF v_form."formType"='bapp' THEN
    v_title:=left(trim(coalesce(p_data->>'title','')),200);
    v_site:=trim(coalesce(p_data->>'siteName','')); v_unit:=trim(coalesce(p_data->>'unitName',''));
    IF coalesce(p_data->>'workDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END IF;
    BEGIN v_date:=(p_data->>'workDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END;
    IF v_site='' OR length(v_site)>200 OR length(v_unit)>160 OR length(coalesce(p_data->>'equipmentName',''))>200 THEN RAISE EXCEPTION 'Periksa nama lokasi, unit, dan perangkat.'; END IF;
    v_work_types:=coalesce(p_data->'workTypes','[]'::jsonb);
    IF jsonb_typeof(v_work_types) IS DISTINCT FROM 'array' OR jsonb_array_length(v_work_types)=0 OR EXISTS(SELECT 1 FROM jsonb_array_elements_text(v_work_types) x(value) WHERE value NOT IN ('instalasi-baru','maintenance','preventive-maintenance','corrective-maintenance','replace-perangkat','relokasi-perangkat','upgrade','lainnya')) THEN RAISE EXCEPTION 'Pilih setidaknya satu jenis pekerjaan yang valid.'; END IF;
    IF v_title='' THEN SELECT string_agg(CASE value WHEN 'instalasi-baru' THEN 'Instalasi Baru' WHEN 'maintenance' THEN 'Maintenance' WHEN 'preventive-maintenance' THEN 'Preventive Maintenance' WHEN 'corrective-maintenance' THEN 'Corrective Maintenance' WHEN 'replace-perangkat' THEN 'Replace Perangkat' WHEN 'relokasi-perangkat' THEN 'Relokasi Perangkat' WHEN 'upgrade' THEN 'Upgrade' ELSE 'Lainnya' END,', ') INTO v_title FROM jsonb_array_elements_text(v_work_types) x(value); END IF;
    IF length(coalesce(p_data->>'initialCondition','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(p_data->>'conclusion','')) NOT BETWEEN 1 AND 4000 THEN RAISE EXCEPTION 'Kondisi awal dan kesimpulan wajib diisi.'; END IF;
    IF coalesce(p_data->>'workStatus','completed') NOT IN ('completed','partial','follow-up') THEN RAISE EXCEPTION 'Status pekerjaan tidak valid.'; END IF;
    v_activities:=coalesce(p_data->'activities','[]'::jsonb); v_materials:=coalesce(p_data->'materials','[]'::jsonb); v_inspections:=coalesce(p_data->'inspections','[]'::jsonb);
    IF jsonb_typeof(v_activities) IS DISTINCT FROM 'array' OR jsonb_array_length(v_activities)<1 OR jsonb_array_length(v_activities)>30 OR length(coalesce(v_activities->0->>'activity',''))=0 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_activities) x(value) WHERE greatest(length(coalesce(value->>'activity','')),length(coalesce(value->>'result','')),length(coalesce(value->>'note','')))>1000) THEN RAISE EXCEPTION 'Isi uraian aktivitas pekerjaan dengan benar.'; END IF;
    IF jsonb_typeof(v_materials) IS DISTINCT FROM 'array' OR jsonb_array_length(v_materials)>50 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_materials) x(value) WHERE length(coalesce(value->>'item','')) NOT BETWEEN 1 AND 300 OR length(coalesce(value->>'quantity',''))>100 OR length(coalesce(value->>'note',''))>500) THEN RAISE EXCEPTION 'Periksa daftar material dan catatannya.'; END IF;
    IF jsonb_typeof(v_inspections) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data pemeriksaan tidak valid.'; END IF;
    SELECT count(*)::integer INTO v_existing_count FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND NOT (e."id" IN (SELECT jsonb_array_elements_text(v_remove)));
    IF v_existing_count+jsonb_array_length(p_evidence)<1 OR v_existing_count+jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 foto dokumentasi pekerjaan.'; END IF;
    FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
      v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType','')); v_name:=left(coalesce(v_file->>'fileName',''),200);
      IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR v_name='' OR v_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Lampiran foto BAPP tidak valid.'; END IF;
      v_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),v_name,v_mime);
      IF v_size IS NULL THEN RAISE EXCEPTION 'Foto Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_size;
      INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
      VALUES(gen_random_uuid()::text,p_form_id,v_file_id,v_name,v_mime,'','',coalesce(nullif(v_file->>'photoDate',''),v_date::text),left(coalesce(v_file->>'caption',''),500),v_user.legacy_user_id,v_now);
    END LOOP;
    IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto maksimal 25 MB.'; END IF;
    v_edits:=coalesce(p_data->'evidenceEdits','[]'::jsonb);
    IF jsonb_typeof(v_edits) IS DISTINCT FROM 'array' OR jsonb_array_length(v_edits)>20 THEN
      RAISE EXCEPTION 'Daftar perubahan keterangan foto tidak valid.';
    END IF;
    FOR v_edit IN SELECT value FROM jsonb_array_elements(v_edits) AS x(value) LOOP
      IF jsonb_typeof(v_edit) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Daftar perubahan keterangan foto tidak valid.';
      END IF;
      v_edit_id:=trim(coalesce(v_edit->>'id',''));
      CONTINUE WHEN v_edit_id='' OR v_edit_id IN (SELECT jsonb_array_elements_text(v_remove));
      IF NOT EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id"=v_edit_id) THEN
        RAISE EXCEPTION 'Daftar lampiran yang diubah tidak cocok dengan dokumen ini.' USING ERRCODE='42501';
      END IF;
      v_edit_caption:=trim(coalesce(v_edit->>'caption',''));
      IF v_edit_caption='' OR length(v_edit_caption)>500 THEN
        RAISE EXCEPTION 'Keterangan foto wajib diisi (maksimal 500 karakter).';
      END IF;
      v_edit_date:=trim(coalesce(v_edit->>'photoDate',''));
      IF v_edit_date<>'' THEN
        IF v_edit_date !~ '^\d{4}-\d{2}-\d{2}$' THEN
          RAISE EXCEPTION 'Tanggal foto tidak valid.';
        END IF;
        BEGIN PERFORM v_edit_date::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal foto tidak valid.'; END;
      END IF;
      UPDATE projectflow_import."FieldFormEvidence"
         SET "caption"=v_edit_caption,
             "photoDate"=CASE WHEN v_edit_date<>'' THEN v_edit_date ELSE "photoDate" END
       WHERE "id"=v_edit_id AND "fieldFormId"=p_form_id;
    END LOOP;
    UPDATE projectflow_import."FieldForms" SET "formNo"=v_form_no,"projectId"=v_project_id,"projectName"=v_project_name,"title"=v_title,
      "siteName"=v_site,"unitName"=v_unit,"equipmentName"=left(coalesce(p_data->>'equipmentName',''),200),"workDate"=v_date::text,
      "workTypesJson"=v_work_types::text,"initialCondition"=trim(p_data->>'initialCondition'),"activitiesJson"=v_activities::text,
      "materialsJson"=v_materials::text,"inspectionsJson"=v_inspections::text,"conclusion"=trim(p_data->>'conclusion'),
      "workStatus"=coalesce(p_data->>'workStatus','completed'),"statusNote"=left(coalesce(p_data->>'statusNote',''),2000),
      "approverName"=left(coalesce(p_data->>'approverName',''),160),"updatedAt"=v_now WHERE "id"=p_form_id;

  ELSIF v_form."formType"='work-permit' THEN
    v_form_data:=coalesce(p_data->'formData','{}'::jsonb);
    v_title:=trim(coalesce(p_data->>'title',''));
    IF v_title='' OR length(v_title)>300 OR coalesce(p_data->>'letterDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Perihal dan tanggal surat wajib diisi.'; END IF;
    BEGIN v_date:=(p_data->>'letterDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal surat tidak valid.'; END;
    IF length(coalesce(v_form_data->>'recipient','')) NOT BETWEEN 1 AND 300 OR length(coalesce(v_form_data->>'openingText','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(v_form_data->>'closingText','')) NOT BETWEEN 1 AND 3000 OR length(coalesce(v_form_data->>'signerName','')) NOT BETWEEN 1 AND 160 OR length(coalesce(v_form_data->>'signerTitle','')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Lengkapi penerima, redaksi pembuka/penutup, serta penandatangan.'; END IF;
    IF length(coalesce(v_form_data->>'referenceNo',''))>120 OR length(coalesce(v_form_data->>'referenceSubject',''))>300 OR (coalesce(v_form_data->>'referenceDate','')<>'' AND coalesce(v_form_data->>'referenceDate','') !~ '^\d{4}-\d{2}-\d{2}$') THEN RAISE EXCEPTION 'Data surat rujukan tidak valid.'; END IF;
    v_schedules:=coalesce(v_form_data->'schedules','[]'::jsonb);
    IF jsonb_typeof(v_schedules) IS DISTINCT FROM 'array' OR jsonb_array_length(v_schedules)<1 OR jsonb_array_length(v_schedules)>20 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_schedules) x(value) WHERE length(coalesce(value->>'location','')) NOT BETWEEN 1 AND 160 OR length(coalesce(value->>'region','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'province','')) NOT BETWEEN 1 AND 100 OR length(coalesce(value->>'tankNo','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'activity','')) NOT BETWEEN 1 AND 300 OR coalesce(value->>'startDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR coalesce(value->>'endDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR (value->>'startDate')>(value->>'endDate')) THEN RAISE EXCEPTION 'Periksa lokasi dan rentang tanggal jadwal.'; END IF;
    BEGIN v_team_count:=(v_form_data->>'identityMemberCount')::integer; EXCEPTION WHEN others THEN v_team_count:=0; END;
    IF v_team_count<2 OR v_team_count>10 THEN RAISE EXCEPTION 'Data anggota Surat Izin Kerja tidak valid.'; END IF;
    v_identity_id:=coalesce(v_form_data->>'identityDataFileId','');
    IF v_identity_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Data identitas tim harus tersimpan di Google Drive.'; END IF;
    v_identity_size:=public.projectflow_consume_drive_evidence(v_identity_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),'sik-team.json','application/json');
    IF v_identity_size IS NULL OR v_identity_size>256*1024 THEN RAISE EXCEPTION 'Data identitas tim Drive tidak valid atau kedaluwarsa.' USING ERRCODE='42501'; END IF;
    v_total_bytes:=v_identity_size;
    FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
      BEGIN v_index:=(v_file->>'memberIndex')::integer; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Urutan foto identitas tidak valid.'; END;
      IF v_index<0 OR v_index>=v_team_count OR v_index=ANY(v_new_indices) THEN RAISE EXCEPTION 'Foto identitas tim tidak cocok dengan daftar anggota.'; END IF;
      v_new_indices:=array_append(v_new_indices,v_index);
      v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType','')); v_name:=left(coalesce(v_file->>'fileName',''),200);
      IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR v_name='' OR v_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Lampiran identitas tidak valid.'; END IF;
      v_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),v_name,v_mime);
      IF v_size IS NULL THEN RAISE EXCEPTION 'Foto identitas Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_size;
      INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
      VALUES(gen_random_uuid()::text,p_form_id,v_file_id,v_name,v_mime,'','',v_date::text,'IDENTITY:'||v_index,v_user.legacy_user_id,v_now);
    END LOOP;
    IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total berkas identitas maksimal 25 MB.'; END IF;
    FOR v_index IN 0..v_team_count-1 LOOP
      IF NOT (v_index=ANY(v_new_indices)) AND NOT EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."caption"='IDENTITY:'||v_index AND NOT (e."id" IN (SELECT jsonb_array_elements_text(v_remove)))) THEN
        RAISE EXCEPTION 'Foto identitas anggota nomor % wajib tersedia.',v_index+1;
      END IF;
    END LOOP;
    IF EXISTS(SELECT 1 FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id
      AND e."caption" ~ '^IDENTITY:[0-9]+$' AND NOT (e."id" IN (SELECT jsonb_array_elements_text(v_remove)))
      AND substring(e."caption" from 10)::integer>=v_team_count) THEN RAISE EXCEPTION 'Hapus foto identitas anggota yang sudah tidak tercantum.'; END IF;
    BEGIN v_old_identity_id:=coalesce((v_form."formDataJson"::jsonb)->>'identityDataFileId',''); EXCEPTION WHEN others THEN v_old_identity_id:=''; END;
    IF v_old_identity_id LIKE 'drive:%' AND v_old_identity_id<>v_identity_id THEN v_cleanup_drive:=v_cleanup_drive||jsonb_build_array(substr(v_old_identity_id,7));
    ELSIF v_old_identity_id ~ '^[A-Za-z0-9_-]{15,200}$' THEN v_cleanup_drive:=v_cleanup_drive||jsonb_build_array(v_old_identity_id); END IF;
    v_site:=left((SELECT string_agg(value->>'location',', ') FROM jsonb_array_elements(v_schedules)),200);
    v_form_data:=jsonb_build_object('recipient',trim(v_form_data->>'recipient'),'referenceNo',coalesce(v_form_data->>'referenceNo',''),'referenceDate',coalesce(v_form_data->>'referenceDate',''),'referenceSubject',coalesce(v_form_data->>'referenceSubject',''),'openingText',trim(v_form_data->>'openingText'),'closingText',trim(v_form_data->>'closingText'),'signerName',trim(v_form_data->>'signerName'),'signerTitle',trim(v_form_data->>'signerTitle'),'schedules',v_schedules,'identityDataFileId',v_identity_id,'identityMemberCount',v_team_count);
    UPDATE projectflow_import."FieldForms" SET "formNo"=v_form_no,"projectId"=v_project_id,"projectName"=v_project_name,"title"=v_title,
      "siteName"=v_site,"unitName"='',"equipmentName"='INTANK',"workDate"=v_date::text,"initialCondition"=trim(v_form_data->>'openingText'),
      "activitiesJson"=v_schedules::text,"conclusion"=trim(v_form_data->>'closingText'),"statusNote"=CASE WHEN coalesce(v_form_data->>'referenceNo','')<>'' THEN 'Rujukan: '||(v_form_data->>'referenceNo') ELSE '' END,
      "approverName"=trim(v_form_data->>'signerName'),"formDataJson"=v_form_data::text,"updatedAt"=v_now WHERE "id"=p_form_id;
  ELSE
    RAISE EXCEPTION 'Jenis form tidak didukung untuk diedit.';
  END IF;

  SELECT coalesce(jsonb_agg(CASE WHEN e."fileId" LIKE 'drive:%' THEN substr(e."fileId",7) ELSE e."fileId" END)
           FILTER (WHERE e."fileId" LIKE 'drive:%' OR (e."fileId" !~ '^storage:' AND e."fileId" ~ '^[A-Za-z0-9_-]{15,200}$')),'[]'::jsonb),
         coalesce(jsonb_agg(substr(e."fileId",9)) FILTER (WHERE e."fileId" LIKE 'storage:%'),'[]'::jsonb)
    INTO v_removed_drive,v_removed_storage
  FROM projectflow_import."FieldFormEvidence" e
  WHERE e."fieldFormId"=p_form_id AND e."id" IN (SELECT jsonb_array_elements_text(v_remove));
  v_cleanup_drive:=v_cleanup_drive||v_removed_drive;
  v_cleanup_storage:=v_cleanup_storage||v_removed_storage;
  DELETE FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=p_form_id AND e."id" IN (SELECT jsonb_array_elements_text(v_remove));
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
    VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','field_form',p_form_id,'Memperbarui form '||v_form_no||' · '||coalesce(v_title,v_form."title"),v_now);
  RETURN jsonb_build_object('success',true,'id',p_form_id,'formNo',v_form_no,'message','Perubahan dokumen berhasil disimpan.',
    'cleanupDriveFileIds',v_cleanup_drive,'cleanupStoragePaths',v_cleanup_storage);
END;
$function$;

NOTIFY pgrst, 'reload schema';
