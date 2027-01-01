-- API BAPP dan Surat Izin Kerja, termasuk foto dokumentasi/identitas di Drive privat.
-- Jalankan setelah 06_job_order_api.sql dan impor tabel FieldForms/FieldFormEvidence.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_field_forms_created_idx
  ON projectflow_import."FieldForms" ("createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_field_forms_number_ci
  ON projectflow_import."FieldForms" (lower("formNo"));
CREATE INDEX IF NOT EXISTS projectflow_field_form_evidence_parent_idx
  ON projectflow_import."FieldFormEvidence" ("fieldFormId","createdAt");

CREATE OR REPLACE FUNCTION public.projectflow_field_form_actor_can_create()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.projectflow_app_users u
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'field-forms')
      AND public.projectflow_role_list(u.role,u.additional_roles)
        && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd','warehouse']
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_upload_field_form_evidence(p_name text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT public.projectflow_field_form_actor_can_create()
    AND coalesce(p_name,'') ~ '^field-forms/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]{1,140}$'
    AND p_name !~ '\.\.'
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_field_form_evidence(p_file_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."FieldFormEvidence" e ON e."fileId"=p_file_id
    JOIN projectflow_import."FieldForms" f ON f."id"=e."fieldFormId"
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'field-forms')
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_field_forms(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_query text;
  v_page integer;
  v_total integer;
  v_pages integer;
  v_forms jsonb;
  v_projects jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN
    RAISE EXCEPTION 'Menu Form Lapangan belum diaktifkan untuk role Anda.' USING ERRCODE='42501';
  END IF;
  v_query:=lower(trim(coalesce(p_options->'fieldFormFilters'->>'query','')));
  v_page:=greatest(1,coalesce(nullif(p_options->'fieldFormFilters'->>'page','')::integer,1));
  SELECT count(*)::integer INTO v_total
  FROM projectflow_import."FieldForms" f
  WHERE v_query='' OR lower(concat_ws(' ',f."formNo",f."title",f."projectName",f."siteName",f."unitName",f."equipmentName",f."technicianName")) LIKE '%'||v_query||'%';
  v_pages:=greatest(1,ceil(v_total::numeric/20)::integer);
  v_page:=least(v_page,v_pages);
  SELECT coalesce(jsonb_agg(
    jsonb_set(to_jsonb(page_form),'{evidence}',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'id',e."id",'fieldFormId',e."fieldFormId",'fileId',e."fileId",
        'fileName',e."fileName",'mimeType',e."mimeType",'photoDate',coalesce(e."photoDate",''),
        'caption',coalesce(e."caption",''),'fileUrl',coalesce(e."fileUrl",''),'previewUrl',coalesce(e."previewUrl",''),
        'uploadedBy',coalesce(e."uploadedBy",''),'createdAt',coalesce(e."createdAt",''))
        ORDER BY e."createdAt",e."id")
      FROM projectflow_import."FieldFormEvidence" e WHERE e."fieldFormId"=page_form."id"
    ),'[]'::jsonb)) ORDER BY page_form."createdAt" DESC,page_form."id" DESC),'[]'::jsonb)
  INTO v_forms
  FROM (
    SELECT f.* FROM projectflow_import."FieldForms" f
    WHERE v_query='' OR lower(concat_ws(' ',f."formNo",f."title",f."projectName",f."siteName",f."unitName",f."equipmentName",f."technicianName")) LIKE '%'||v_query||'%'
    ORDER BY f."createdAt" DESC,f."id" DESC
    OFFSET (v_page-1)*20 LIMIT 20
  ) page_form;
  SELECT coalesce(jsonb_agg(jsonb_build_object('id',p."id",'name',coalesce(nullif(p."name",''),'Proyek')) ORDER BY p."name"),'[]'::jsonb)
    INTO v_projects FROM projectflow_import."Projects" p;
  RETURN jsonb_build_object(
    'fieldForms',v_forms,'fieldFormProjects',v_projects,
    'fieldFormFilter',jsonb_build_object('query',coalesce(p_options->'fieldFormFilters'->>'query',''),'page',v_page,'pageSize',20),
    'fieldFormTotal',v_total,'fieldFormTotalPages',v_pages,'fieldFormLogos','[]'::jsonb
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_field_form(p_data jsonb,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_id text:=gen_random_uuid()::text;
  v_now text:=now()::text;
  v_date date;
  v_prefix text;
  v_form_no text;
  v_title text;
  v_site text;
  v_unit text;
  v_equipment text;
  v_project_id text;
  v_project_name text:='';
  v_work_types jsonb;
  v_activities jsonb;
  v_materials jsonb;
  v_inspections jsonb;
  v_status text;
  v_file jsonb;
  v_path text;
  v_file_id text;
  v_mime text;
  v_stage_size bigint;
  v_count integer;
  v_evidence_count integer;
  v_total_bytes numeric:=0;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_field_form_actor_can_create() THEN RAISE EXCEPTION 'Role Anda hanya dapat melihat Form Lapangan.' USING ERRCODE='42501'; END IF;
  IF jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data BAPP tidak valid.'; END IF;
  v_title:=left(trim(coalesce(p_data->>'title','')),200);
  v_site:=trim(coalesce(p_data->>'siteName',''));
  v_unit:=trim(coalesce(p_data->>'unitName',''));
  v_equipment:=trim(coalesce(p_data->>'equipmentName',''));
  IF coalesce(p_data->>'workDate','') !~ '^\d{4}-\d{2}-\d{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END IF;
  BEGIN v_date:=(p_data->>'workDate')::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal pekerjaan tidak valid.'; END;
  IF v_site='' OR length(v_site)>200 OR length(v_unit)>160 OR length(v_equipment)>200 THEN RAISE EXCEPTION 'Periksa nama lokasi, unit, dan perangkat.'; END IF;
  IF length(coalesce(p_data->>'formNo',''))>100 THEN RAISE EXCEPTION 'Nomor BAPP maksimal 100 karakter.'; END IF;
  v_work_types:=coalesce(p_data->'workTypes','[]'::jsonb);
  IF jsonb_typeof(v_work_types) IS DISTINCT FROM 'array' OR jsonb_array_length(v_work_types)=0 OR EXISTS (
    SELECT 1 FROM jsonb_array_elements_text(v_work_types) x(value)
    WHERE value NOT IN ('instalasi-baru','maintenance','preventive-maintenance','corrective-maintenance','replace-perangkat','relokasi-perangkat','upgrade','lainnya')
  ) THEN RAISE EXCEPTION 'Pilih setidaknya satu jenis pekerjaan yang valid.'; END IF;
  IF v_title='' THEN
    SELECT string_agg(CASE value WHEN 'instalasi-baru' THEN 'Instalasi Baru' WHEN 'maintenance' THEN 'Maintenance' WHEN 'preventive-maintenance' THEN 'Preventive Maintenance' WHEN 'corrective-maintenance' THEN 'Corrective Maintenance' WHEN 'replace-perangkat' THEN 'Replace Perangkat' WHEN 'relokasi-perangkat' THEN 'Relokasi Perangkat' WHEN 'upgrade' THEN 'Upgrade' ELSE 'Lainnya' END,', ')
    INTO v_title FROM jsonb_array_elements_text(v_work_types) x(value);
  END IF;
  IF length(coalesce(p_data->>'initialCondition','')) NOT BETWEEN 1 AND 4000 OR length(coalesce(p_data->>'conclusion','')) NOT BETWEEN 1 AND 4000 THEN RAISE EXCEPTION 'Kondisi awal dan kesimpulan wajib diisi (maksimal 4.000 karakter).'; END IF;
  v_status:=coalesce(p_data->>'workStatus','completed');
  IF v_status NOT IN ('completed','partial','follow-up') THEN RAISE EXCEPTION 'Status pekerjaan tidak valid.'; END IF;
  v_activities:=coalesce(p_data->'activities','[]'::jsonb);
  IF jsonb_typeof(v_activities) IS DISTINCT FROM 'array' OR jsonb_array_length(v_activities)=0 OR length(coalesce(v_activities->0->>'activity',''))=0 THEN RAISE EXCEPTION 'Isi setidaknya satu uraian aktivitas pekerjaan.'; END IF;
  IF jsonb_array_length(v_activities)>30 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_activities) x(value) WHERE greatest(length(coalesce(value->>'activity','')),length(coalesce(value->>'result','')),length(coalesce(value->>'note','')))>1000) THEN RAISE EXCEPTION 'Periksa uraian aktivitas, hasil, atau catatan (maksimal 1.000 karakter).'; END IF;
  v_materials:=coalesce(p_data->'materials','[]'::jsonb);
  IF jsonb_typeof(v_materials) IS DISTINCT FROM 'array' OR jsonb_array_length(v_materials)>50 OR EXISTS(SELECT 1 FROM jsonb_array_elements(v_materials) x(value) WHERE length(coalesce(value->>'item',''))>300 OR length(coalesce(value->>'quantity',''))>100 OR length(coalesce(value->>'note',''))>500) THEN RAISE EXCEPTION 'Periksa daftar material dan catatannya.'; END IF;
  v_inspections:=coalesce(p_data->'inspections','[]'::jsonb);
  IF jsonb_typeof(v_inspections) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Data pemeriksaan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)<1 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 foto dokumentasi pekerjaan.'; END IF;
  v_project_id:=trim(coalesce(p_data->>'projectId',''));
  IF v_project_id<>'' THEN SELECT coalesce(p."name",'') INTO v_project_name FROM projectflow_import."Projects" p WHERE p."id"=v_project_id; IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF; END IF;
  v_prefix:='BAPP-'||to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYYMMDD')||'-';
  PERFORM pg_advisory_xact_lock(hashtext(v_prefix),hashtext('projectflow-field-form-number'));
  v_form_no:=trim(coalesce(p_data->>'formNo',''));
  IF v_form_no='' THEN SELECT v_prefix||lpad((count(*)+1)::text,4,'0') INTO v_form_no FROM projectflow_import."FieldForms" f WHERE f."formNo" LIKE v_prefix||'%'; END IF;
  PERFORM pg_advisory_xact_lock(hashtext(lower(v_form_no)),hashtext('projectflow-field-form-number-exact'));
  IF EXISTS(SELECT 1 FROM projectflow_import."FieldForms" f WHERE lower(f."formNo")=lower(v_form_no)) THEN RAISE EXCEPTION 'Nomor BAPP sudah digunakan.'; END IF;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId',''); v_mime:=lower(coalesce(v_file->>'mimeType',''));
    IF v_mime NOT IN ('image/jpeg','image/png','image/webp','image/gif') OR length(coalesce(v_file->>'fileName',''))=0 THEN RAISE EXCEPTION 'Lampiran foto BAPP tidak valid.'; END IF;
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'field-form',coalesce(p_data->>'evidenceBatchId',''),left(v_file->>'fileName',200),v_mime);
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Foto Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
      v_total_bytes:=v_total_bytes+v_stage_size;
    ELSE
      v_path:=replace(v_file_id,'storage:','');
      IF v_path !~ '^field-forms/[0-9a-fA-F-]{36}/[A-Za-z0-9._-]{1,140}$' OR v_path ~ '\.\.' THEN RAISE EXCEPTION 'Lampiran foto BAPP tidak valid.'; END IF;
      IF NOT EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path) THEN RAISE EXCEPTION 'Unggahan foto belum selesai.'; END IF;
      v_total_bytes:=v_total_bytes+coalesce((SELECT (o.metadata->>'size')::numeric FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path),0);
    END IF;
  END LOOP;
  IF v_total_bytes>25*1024*1024 THEN RAISE EXCEPTION 'Total foto maksimal 25 MB.'; END IF;
  INSERT INTO projectflow_import."FieldForms" ("id","formNo","formType","title","projectId","projectName","siteName","unitName","equipmentName","workDate","workTypesJson","initialCondition","activitiesJson","materialsJson","inspectionsJson","conclusion","workStatus","statusNote","technicianId","technicianUsername","technicianName","approverName","createdAt","updatedAt","formDataJson")
  VALUES(v_id,v_form_no,'bapp',v_title,v_project_id,v_project_name,v_site,v_unit,v_equipment,v_date::text,v_work_types::text,trim(p_data->>'initialCondition'),v_activities::text,v_materials::text,v_inspections::text,trim(p_data->>'conclusion'),v_status,left(coalesce(p_data->>'statusNote',''),2000),v_user.legacy_user_id,v_user.username,v_user.full_name,left(coalesce(p_data->>'approverName',''),160),v_now,v_now,'');
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',coalesce(nullif(v_file->>'photoDate',''),v_date::text),left(coalesce(v_file->>'caption',''),500),v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat BAPP '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','BAPP berhasil disimpan.');
END;
$$;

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
  VALUES(v_id,v_form_no,'work-permit',v_title,v_project_id,v_project_name,v_site,'','INTANK',v_date::text,'[]',trim(v_data->>'openingText'),v_schedules::text,'[]','[]',trim(v_data->>'closingText'),'submitted',CASE WHEN coalesce(v_data->>'referenceNo','')<>'' THEN 'Rujukan: '||(v_data->>'referenceNo') ELSE '' END,v_user.legacy_user_id,v_user.username,v_user.full_name,trim(v_data->>'signerName'),v_now,v_now,jsonb_build_object('recipient',v_data->>'recipient','referenceNo',coalesce(v_data->>'referenceNo',''),'referenceDate',coalesce(v_data->>'referenceDate',''),'referenceSubject',coalesce(v_data->>'referenceSubject',''),'openingText',v_data->>'openingText','closingText',v_data->>'closingText','signerName',v_data->>'signerName','signerTitle',v_data->>'signerTitle','schedules',v_schedules,'identityDataFileId',v_identity_file_id)::text);
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_index:=(v_file->>'memberIndex')::integer;
    INSERT INTO projectflow_import."FieldFormEvidence" ("id","fieldFormId","fileId","fileName","mimeType","fileUrl","previewUrl","photoDate","caption","uploadedBy","createdAt")
    VALUES(gen_random_uuid()::text,v_id,coalesce(v_file->>'fileId',''),left(v_file->>'fileName',200),lower(v_file->>'mimeType'),'','',v_date::text,'IDENTITY:'||v_index,v_user.legacy_user_id,v_now);
  END LOOP;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','field_form',v_id,'Membuat Surat Izin Kerja '||v_form_no||' · '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'formNo',v_form_no,'message','Surat Izin Kerja berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_field_form_evidence(p_form_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_file record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'field-forms') THEN RAISE EXCEPTION 'Anda tidak memiliki akses ke Form Lapangan.' USING ERRCODE='42501'; END IF;
  SELECT e.* INTO v_file FROM projectflow_import."FieldFormEvidence" e JOIN projectflow_import."FieldForms" f ON f."id"=e."fieldFormId"
  WHERE f."id"=p_form_id AND e."fileId"=p_file_id AND lower(coalesce(e."mimeType",'')) LIKE 'image/%';
  IF NOT FOUND THEN RAISE EXCEPTION 'Foto tidak tercatat pada Form Lapangan ini.' USING ERRCODE='42501'; END IF;
  RETURN jsonb_build_object('fileId',v_file."fileId",'mimeType',v_file."mimeType",'fileUrl',coalesce(v_file."fileUrl",''),'previewUrl',coalesce(v_file."previewUrl",''));
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_field_form_actor_can_create() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_upload_field_form_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_field_form_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_field_forms(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_field_form(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_work_permit_form(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_field_form_evidence(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_field_form_actor_can_create() TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_upload_field_form_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_field_form_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_field_forms(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_field_form(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_work_permit_form(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_field_form_evidence(text,text) TO authenticated;

DROP POLICY IF EXISTS projectflow_field_form_evidence_insert ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_field_form_evidence(name));
DROP POLICY IF EXISTS projectflow_field_form_evidence_select ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_field_form_evidence('storage:'||name));
DROP POLICY IF EXISTS projectflow_field_form_evidence_delete ON storage.objects;
CREATE POLICY projectflow_field_form_evidence_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_upload_field_form_evidence(name));

NOTIFY pgrst,'reload schema';
COMMIT;
