-- Store SIK roster details, including NIK, in private Google Drive; keep only the Drive reference in Supabase.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_save_work_permit_form(p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_data jsonb; v_schedules jsonb; v_file jsonb;
  v_id text:=gen_random_uuid()::text; v_now text:=now()::text; v_date date; v_prefix text; v_form_no text;
  v_title text; v_project_id text; v_project_name text:=''; v_site text; v_index integer; v_file_id text; v_mime text; v_stage_size bigint; v_identity_file_id text;
  v_count integer; v_evidence_count integer; v_total_bytes numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() THEN RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501'; END IF;
  v_data:=coalesce(p_data->'formData','{}'::jsonb); v_title:=trim(coalesce(p_data->>'title',''));
  IF v_title='' OR length(v_title)>300 OR coalesce(p_data->>'letterDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Perihal dan tanggal surat wajib diisi.'; END IF;
  BEGIN v_date:=(p_data->>'letterDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal surat tidak valid.'; END;
  IF length(coalesce(p_data->>'formNo',''))>100 OR length(coalesce(v_data->>'recipient','')) NOT BETWEEN 1 AND 300 OR length(coalesce(v_data->>'openingText','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(v_data->>'closingText','')) NOT BETWEEN 1 AND 3000 OR length(coalesce(v_data->>'signerName','')) NOT BETWEEN 1 AND 160 OR length(coalesce(v_data->>'signerTitle','')) NOT BETWEEN 1 AND 200 THEN RAISE EXCEPTION 'Lengkapi penerima, redaksi pembuka/penutup, serta penandatangan.'; END IF;
  IF length(coalesce(v_data->>'referenceNo',''))>120 OR length(coalesce(v_data->>'referenceSubject',''))>300 OR (coalesce(v_data->>'referenceDate','')<>'' AND coalesce(v_data->>'referenceDate','') !~ '^\d{4}-\d{2}-\d{2}$') THEN RAISE EXCEPTION 'Data surat rujukan tidak valid.'; END IF;
  v_schedules:=coalesce(v_data->'schedules','[]'::jsonb); v_identity_file_id:=coalesce(v_data->>'identityDataFileId','');
  IF jsonb_typeof(v_schedules) IS DISTINCT FROM 'array' OR jsonb_array_length(v_schedules)<1 OR jsonb_array_length(v_schedules)>20 THEN RAISE EXCEPTION 'Tambahkan 1 sampai 20 jadwal lokasi pekerjaan.'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(v_schedules) x(value) WHERE length(coalesce(value->>'location','')) NOT BETWEEN 1 AND 160 OR length(coalesce(value->>'region','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'province','')) NOT BETWEEN 1 AND 100 OR length(coalesce(value->>'tankNo','')) NOT BETWEEN 1 AND 80 OR length(coalesce(value->>'activity','')) NOT BETWEEN 1 AND 300 OR coalesce(value->>'startDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR coalesce(value->>'endDate','') !~ '^\d{4}-\d{2}-\d{2}$' OR (value->>'startDate')>(value->>'endDate')) THEN RAISE EXCEPTION 'Lengkapi detail lokasi, tangki, aktivitas dan rentang tanggal setiap jadwal.'; END IF;
  IF jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' OR jsonb_array_length(p_evidence)<2 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Foto identitas wajib dilampirkan untuk koordinator dan 1 sampai 9 anggota.'; END IF;
  IF v_identity_file_id !~ '^drive:[A-Za-z0-9_-]{15,200}$' THEN RAISE EXCEPTION 'Data identitas tim harus tersimpan di Google Drive.'; END IF;
  v_stage_size:=public.projectflow_consume_drive_evidence(v_identity_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),'sik-team.json','application/json');
  IF v_stage_size IS NULL OR v_stage_size>256*1024 THEN RAISE EXCEPTION 'Data identitas tim Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
  v_total_bytes:=v_stage_size;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id; IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF; END IF;
  v_prefix:='SIK-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  v_form_no:=trim(coalesce(p_data->>'formNo',''));
  IF v_form_no='' THEN SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor surat sudah digunakan.'; END IF;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    BEGIN v_index:=(v_file->>'memberIndex')::integer; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Urutan identitas tim tidak valid.'; END;
    IF v_index<0 OR v_index>=jsonb_array_length(p_evidence) OR (SELECT count(*) FROM jsonb_array_elements(p_evidence) x(value) WHERE (x.value->>'memberIndex')::integer=v_index)<>1 THEN RAISE EXCEPTION 'Lampiran identitas tim tidak cocok.'; END IF;
    v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR length(coalesce(v_file->>'fileName',''))=0 THEN RAISE EXCEPTION 'Lampiran identitas tidak valid.'; END IF;
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),left(v_file->>'fileName',200),v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto identitas Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_stage_size;
    ELSE RAISE EXCEPTION 'Foto identitas harus disimpan ke Google Drive.';
    END IF;
  END LOOP;
  SELECT count(DISTINCT (value->>'memberIndex')::integer)::integer INTO v_evidence_count FROM jsonb_array_elements(p_evidence);
  IF v_evidence_count<>jsonb_array_length(p_evidence) OR v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Pastikan foto identitas setiap anggota tersedia; total berkas maksimal 25 MB.'; END IF;
  v_site:=left((SELECT string_agg(value->>'location',', ') FROM jsonb_array_elements(v_schedules)),200);
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'work-permit',v_title,v_project_id,v_project_name,v_site,'','INTANK',v_date::text,'[]',trim(v_data->>'openingText'),v_schedules::text,'[]','[]',trim(v_data->>'closingText'),'submitted',CASE WHEN coalesce(v_data->>'referenceNo','')<>'' THEN 'Rujukan: '||v_data->>'referenceNo' ELSE '' END,v_user.legacy_user_id,v_user.username,v_user.full_name,trim(v_data->>'signerName'),v_now,v_now,jsonb_build_object('recipient',v_data->>'recipient','referenceNo',coalesce(v_data->>'referenceNo',''),'referenceDate',coalesce(v_data->>'referenceDate',''),'referenceSubject',coalesce(v_data->>'referenceSubject',''),'openingText',v_data->>'openingText','closingText',v_data->>'closingText','signerName',v_data->>'signerName','signerTitle',v_data->>'signerTitle','schedules',v_schedules,'identityDataFileId',v_identity_file_id)::text);
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_index:=(v_file->>'memberIndex')::integer;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',v_date::text,'IDENTITY:'||v_index,v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Izin Kerja '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Izin Kerja berhasil disimpan.');
END;
$$;

COMMIT;
