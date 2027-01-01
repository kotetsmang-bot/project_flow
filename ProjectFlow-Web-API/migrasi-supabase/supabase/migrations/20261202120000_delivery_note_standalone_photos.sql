-- Make Surat Jalan standalone and support Drive-backed evidence photos.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_save_delivery_note_form(p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_id text:=gen_random_uuid()::text;
  v_now text:=now()::text;
  v_date date;
  v_prefix text;
  v_form_no text;
  v_site text;
  v_title text;
  v_sender text;
  v_recipient text;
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
  v_file jsonb;
  v_quantity numeric;
  v_file_id text;
  v_file_name text;
  v_mime text;
  v_size bigint;
  v_total_bytes numeric:=0;
  v_seen_files text[]:=ARRAY[]::text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create()
    OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN
    RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501';
  END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Data Surat Jalan atau foto bukti tidak valid.';
  END IF;
  IF jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Maksimal 10 foto bukti untuk satu Surat Jalan.'; END IF;
  IF coalesce(p_data->>'issueDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END IF;
  BEGIN v_date:=(p_data->>'issueDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal Surat Jalan tidak valid.'; END;

  v_form_no:=trim(coalesce(p_data->>'formNo',''));
  v_sender:=trim(coalesce(p_data->>'senderName',''));
  v_recipient:=trim(coalesce(p_data->>'recipientName',''));
  v_reference:=trim(coalesce(p_data->>'referenceNo',''));
  v_address:=trim(coalesce(p_data->>'recipientAddress',p_data->>'destination',''));
  v_location:=trim(coalesce(p_data->>'location',''));
  v_phone:=trim(coalesce(p_data->>'recipientPhone',''));
  v_vehicle:=trim(coalesce(p_data->>'vehicle',''));
  v_driver:=trim(coalesce(p_data->>'driverName',''));
  v_notes:=trim(coalesce(p_data->>'notes',''));
  IF length(v_form_no)>100 OR v_sender='' OR length(v_sender)>200 OR v_recipient='' OR length(v_recipient)>200
    OR length(v_reference)>120 OR v_address='' OR length(v_address)>1000 OR length(v_location)>200 OR length(v_phone)>40
    OR length(v_vehicle)>160 OR length(v_driver)>160 OR length(v_notes)>2000 THEN
    RAISE EXCEPTION 'Lengkapi tanggal, pengirim, penerima, alamat dan periksa panjang data Surat Jalan.';
  END IF;
  v_items:=coalesce(p_data->'items','[]'::jsonb);
  IF jsonb_typeof(v_items) IS DISTINCT FROM 'array' OR jsonb_array_length(v_items)<1 OR jsonb_array_length(v_items)>40 THEN
    RAISE EXCEPTION 'Tambahkan 1 sampai 40 rincian barang.';
  END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(v_items) AS x(value) LOOP
    BEGIN v_quantity:=(v_item->>'quantity')::numeric; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Jumlah barang harus angka lebih dari nol.'; END;
    IF length(coalesce(v_item->>'koliNumber',''))>100 OR trim(coalesce(v_item->>'description',''))=''
      OR length(v_item->>'description')>300 OR v_quantity<=0 OR trim(coalesce(v_item->>'unit',''))=''
      OR length(v_item->>'unit')>40 THEN RAISE EXCEPTION 'Periksa nomor koli, nama, jumlah, dan unit barang.'; END IF;
    v_clean_items:=v_clean_items||jsonb_build_array(jsonb_build_object(
      'koliNumber',trim(coalesce(v_item->>'koliNumber','')),
      'description',trim(v_item->>'description'),'quantity',v_quantity,'unit',trim(v_item->>'unit')));
  END LOOP;

  v_prefix:='SJ-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  IF v_form_no='' THEN
    SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no
      FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN
    RAISE EXCEPTION 'Nomor Surat Jalan sudah digunakan. Kosongkan nomor agar dibuat otomatis.';
  END IF;
  v_title:='Surat Jalan · '||v_recipient;
  v_site:=left(coalesce(nullif(v_location,''),v_address),200);

  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'delivery-note',v_title,'','',v_site,v_vehicle,'',v_date::text,'[]','','[]','[]','[]',v_notes,'issued','',v_user.legacy_user_id,v_user.username,v_user.full_name,v_recipient,v_now,v_now,
    jsonb_build_object('senderName',v_sender,'recipientName',v_recipient,'referenceNo',v_reference,'recipientAddress',v_address,'destination',v_address,'location',v_location,'recipientPhone',v_phone,'vehicle',v_vehicle,'driverName',v_driver,'notes',v_notes,'showTelkomselLogo',lower(coalesce(p_data->>'showTelkomselLogo','true'))<>'false','items',v_clean_items)::text);

  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) AS x(value) LOOP
    v_file_id:=coalesce(v_file->>'fileId','');
    v_file_name:=left(coalesce(v_file->>'fileName',''),200);
    v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_file_id=ANY(v_seen_files) THEN RAISE EXCEPTION 'Foto bukti Surat Jalan duplikat.'; END IF;
    v_seen_files:=array_append(v_seen_files,v_file_id);
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR v_file_name=''
      OR v_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Lampiran foto Surat Jalan tidak valid.'; END IF;
    v_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),v_file_name,v_mime);
    IF v_size IS NULL OR v_size<=0 OR v_size>10*1024*1024 THEN RAISE EXCEPTION 'Foto Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    v_total_bytes:=v_total_bytes+v_size;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,v_file_id,v_file_name,v_mime,'','',coalesce(nullif(v_file->>'photoDate',''),v_date::text),left(coalesce(v_file->>'caption',''),500),v_user.legacy_user_id,v_now);
  END LOOP;
  IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto bukti maksimal 25 MB.'; END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
    VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Jalan '||v_form_no||' untuk '||v_recipient,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Jalan berhasil disimpan.');
END;
$$;

-- Preserve the single-argument RPC used by older clients while making it standalone.
CREATE OR REPLACE FUNCTION public.projectflow_save_delivery_note_form(p_data jsonb)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.projectflow_save_delivery_note_form(p_data,'[]'::jsonb)
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_delivery_note_form(p_form_id text,p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_form projectflow_import."FieldForms"%ROWTYPE;
  v_roles text[];
  v_remove jsonb;
  v_remove_ids text[]:=ARRAY[]::text[];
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
  v_recipient text;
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
  v_sender:=trim(coalesce(p_data->>'senderName','')); v_recipient:=trim(coalesce(p_data->>'recipientName',''));
  v_reference:=trim(coalesce(p_data->>'referenceNo','')); v_address:=trim(coalesce(p_data->>'recipientAddress',p_data->>'destination',''));
  v_location:=trim(coalesce(p_data->>'location','')); v_phone:=trim(coalesce(p_data->>'recipientPhone',''));
  v_vehicle:=trim(coalesce(p_data->>'vehicle','')); v_driver:=trim(coalesce(p_data->>'driverName','')); v_notes:=trim(coalesce(p_data->>'notes',''));
  IF v_sender='' OR length(v_sender)>200 OR v_recipient='' OR length(v_recipient)>200 OR length(v_reference)>120
    OR v_address='' OR length(v_address)>1000 OR length(v_location)>200 OR length(v_phone)>40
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
    "formDataJson"=jsonb_build_object('senderName',v_sender,'recipientName',v_recipient,'referenceNo',v_reference,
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
$$;

REVOKE ALL ON FUNCTION public.projectflow_save_delivery_note_form(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_delivery_note_form(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_delivery_note_form(text,jsonb,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_save_delivery_note_form(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_delivery_note_form(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_delivery_note_form(text,jsonb,jsonb) TO authenticated;

COMMIT;
