-- API Job Order: daftar, terbitkan, edit, kirim progres+bukti, dan persetujuan.
-- Jalankan setelah 03_auth_profiles.sql, 04_core_read_api.sql, dan 05_core_write_api.sql.
BEGIN;

-- Indeks agar monitor harian dan daftar JO per PIC tetap responsif.
CREATE INDEX IF NOT EXISTS projectflow_job_orders_status_finish_idx
  ON projectflow_import."JobOrders" ("status", "finishDate", "targetTime");
CREATE INDEX IF NOT EXISTS projectflow_job_orders_assignee_finish_idx
  ON projectflow_import."JobOrders" (lower("assignedTo"), "status", "finishDate", "targetTime");
CREATE INDEX IF NOT EXISTS projectflow_job_order_evidence_parent_idx
  ON projectflow_import."JobOrderEvidence" ("jobOrderId", "createdAt");

CREATE OR REPLACE FUNCTION public.projectflow_user_menu_enabled(p_primary_role text,p_additional_roles text,p_module text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(bool_or(
    CASE WHEN EXISTS (
      SELECT 1 FROM projectflow_import."RoleMenuPermissions" configured
      WHERE lower(trim(configured."role"))=role_name
    ) THEN EXISTS (
      SELECT 1 FROM projectflow_import."RoleMenuPermissions" enabled
      WHERE lower(trim(enabled."role"))=role_name AND enabled."module"=p_module AND lower(trim(enabled."enabled"))='true'
    ) ELSE p_module=ANY(default_modules) END
  ),false)
  FROM unnest(public.projectflow_role_list(p_primary_role,p_additional_roles)) role_name
  CROSS JOIN LATERAL (
    SELECT CASE role_name
      WHEN 'admin' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','users','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings']::text[]
      WHEN 'director' THEN ARRAY['dashboard','projects','reports','monitoring','job-orders','field-forms']::text[]
      WHEN 'project_manager' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','archive','team','reports','activity','settings','help','monitoring','job-orders','field-forms','issues','documents','materials','rnd','roadmap','role-settings']::text[]
      WHEN 'supervisor' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']::text[]
      WHEN 'coordinator' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','team','reports','activity','help','job-orders','field-forms','issues','documents','materials','roadmap']::text[]
      WHEN 'technician' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']::text[]
      WHEN 'rnd' THEN ARRAY['dashboard','projects','my-tasks','kanban','calendar','reports','help','job-orders','field-forms','issues','materials','roadmap']::text[]
      WHEN 'warehouse' THEN ARRAY['dashboard','projects','reports','materials','field-forms','help','roadmap']::text[]
      ELSE ARRAY[]::text[] END AS default_modules
  ) defaults
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_view_job_order(
  p_username text,p_user_id text,p_email text,p_full_name text,p_roles text[],
  p_issued_by text,p_assigned_to text,p_approver text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT coalesce(p_roles && ARRAY['admin','director','project_manager','supervisor','coordinator'],false)
    OR lower(trim(coalesce(p_issued_by,'')))=lower(trim(coalesce(p_username,'')))
    OR lower(trim(coalesce(p_assigned_to,'')))=lower(trim(coalesce(p_username,'')))
    OR lower(trim(coalesce(p_approver,''))) IN (lower(trim(coalesce(p_username,''))),lower(trim(coalesce(p_user_id,''))),lower(trim(coalesce(p_email,''))))
    OR (lower(trim(coalesce(p_full_name,'')))=lower(trim(coalesce(p_approver,''))) AND (
      SELECT count(*)=1 FROM public.projectflow_app_users u WHERE lower(trim(u.full_name))=lower(trim(coalesce(p_approver,''))) AND u.status='active'
    ))
$$;

CREATE OR REPLACE FUNCTION public.projectflow_job_order_approver_is(
  p_approver text,p_username text,p_user_id text,p_email text,p_full_name text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT lower(trim(coalesce(p_approver,''))) IN (
      lower(trim(coalesce(p_username,''))),lower(trim(coalesce(p_user_id,''))),lower(trim(coalesce(p_email,'')))
    )
    OR (lower(trim(coalesce(p_full_name,'')))=lower(trim(coalesce(p_approver,''))) AND (
      SELECT count(*)=1 FROM public.projectflow_app_users u
      WHERE lower(trim(u.full_name))=lower(trim(coalesce(p_approver,''))) AND u.status='active'
    ))
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_job_orders(p_filters jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_status text; v_query text; v_period text;
  v_page integer; v_total integer; v_pages integer; v_active integer; v_done integer; v_jobs jsonb; v_ids text[]; v_evidence jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan untuk role Anda.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_status:=CASE WHEN p_filters->'jobOrderFilters'->>'status' IN ('active','done','all') THEN p_filters->'jobOrderFilters'->>'status' ELSE 'active' END;
  v_query:=lower(trim(coalesce(p_filters->'jobOrderFilters'->>'query','')));
  v_period:=CASE WHEN coalesce(p_filters->'jobOrderFilters'->>'period','') ~ '^[0-9]{4}-[0-9]{2}$' THEN p_filters->'jobOrderFilters'->>'period' ELSE '' END;
  v_page:=greatest(1,coalesce(nullif(p_filters->'jobOrderFilters'->>'page','')::integer,1));

  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  )
  SELECT count(*) FILTER (WHERE lower(status)='done')::integer,
         count(*) FILTER (WHERE lower(status)<>'done')::integer
  INTO v_done,v_active FROM visible;

  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  ), filtered AS (
    SELECT j.* FROM visible j
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(j."issuedBy")
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(j."assignedTo")
    WHERE (v_status='all' OR (v_status='done' AND lower(j."status")='done') OR (v_status='active' AND lower(j."status")<>'done'))
      AND (v_period='' OR left(j."createdAt",7)=v_period)
      AND (v_query='' OR concat_ws(' ',j."jobOrderNo",j."title",j."description",j."issuedBy",j."assignedTo",issuer.full_name,pic.full_name) ILIKE '%'||v_query||'%')
  )
  SELECT count(*)::integer INTO v_total FROM filtered;
  v_pages:=greatest(1,ceil(v_total::numeric/20)::integer);
  v_page:=least(v_page,v_pages);
  WITH visible AS (
    SELECT j.* FROM projectflow_import."JobOrders" j
    WHERE public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,j."issuedBy",j."assignedTo",j."approverUsername")
  ), filtered AS (
    SELECT j.* FROM visible j
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(j."issuedBy")
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(j."assignedTo")
    WHERE (v_status='all' OR (v_status='done' AND lower(j."status")='done') OR (v_status='active' AND lower(j."status")<>'done'))
      AND (v_period='' OR left(j."createdAt",7)=v_period)
      AND (v_query='' OR concat_ws(' ',j."jobOrderNo",j."title",j."description",j."issuedBy",j."assignedTo",issuer.full_name,pic.full_name) ILIKE '%'||v_query||'%')
  )
  SELECT coalesce(jsonb_agg(to_jsonb(page_row) ORDER BY page_row."scheduledDate" DESC,page_row."targetTime",page_row."createdAt" DESC),'[]'::jsonb)
  INTO v_jobs FROM (
    SELECT * FROM filtered ORDER BY "scheduledDate" DESC,"targetTime","createdAt" DESC LIMIT 20 OFFSET ((v_page-1)*20)
  ) page_row;
  SELECT coalesce(array_agg(item->>'id'),ARRAY[]::text[]) INTO v_ids FROM jsonb_array_elements(v_jobs) item;
  SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e."createdAt"),'[]'::jsonb) INTO v_evidence
  FROM projectflow_import."JobOrderEvidence" e WHERE e."jobOrderId"=ANY(v_ids);
  RETURN jsonb_build_object(
    'jobOrders',v_jobs,'jobOrderEvidence',v_evidence,
    'jobOrderCounts',jsonb_build_object('active',coalesce(v_active,0),'done',coalesce(v_done,0)),
    'jobOrderTotal',v_total,'jobOrderTotalPages',v_pages,
    'jobOrderFilter',jsonb_build_object('status',v_status,'query',coalesce(p_filters->'jobOrderFilters'->>'query',''),'period',v_period,'page',v_page,'pageSize',20)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_job_order(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_assignee public.projectflow_app_users%ROWTYPE; v_approver public.projectflow_app_users%ROWTYPE;
  v_title text; v_description text; v_scheduled text; v_finish text; v_start_time text; v_target_time text; v_priority text; v_prefix text; v_num integer; v_id text; v_now text; v_job jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin menerbitkan Job Order.' USING ERRCODE='42501'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_description:=trim(coalesce(p_data->>'description',''));
  v_scheduled:=p_data->>'scheduledDate'; v_finish:=p_data->>'finishDate'; v_start_time:=coalesce(p_data->>'startTime',''); v_target_time:=p_data->>'targetTime';
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_title='' OR length(v_title)>200 OR length(v_description)>4000 THEN RAISE EXCEPTION 'Judul wajib diisi; maksimal 200 karakter dan uraian maksimal 4.000 karakter.'; END IF;
  IF coalesce(v_scheduled,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_finish,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal pekerjaan dan tanggal selesai wajib diisi.'; END IF;
  IF v_finish::date<v_scheduled::date THEN RAISE EXCEPTION 'Tanggal selesai tidak boleh sebelum tanggal pekerjaan.'; END IF;
  IF coalesce(v_target_time,'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR (v_start_time<>'' AND v_start_time !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') THEN RAISE EXCEPTION 'Format jam Job Order tidak valid.'; END IF;
  IF v_finish=v_scheduled AND v_start_time<>'' AND v_start_time>v_target_time THEN RAISE EXCEPTION 'Jam target selesai harus setelah jam mulai.'; END IF;
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Job Order tidak valid.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'assignedTo',''))) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee.role,v_assignee.additional_roles) && ARRAY['project_manager','supervisor','coordinator','technician','rnd']) THEN RAISE EXCEPTION 'Penerima Job Order harus pengguna operasional aktif.'; END IF;
  SELECT * INTO v_approver FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'approverUsername',''))) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_approver.role,v_approver.additional_roles) && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Pilih penanggung jawab yang berwenang menyetujui hasil.'; END IF;
  IF v_approver.username=v_assignee.username THEN RAISE EXCEPTION 'Penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  PERFORM pg_advisory_xact_lock(0,hashtext('projectflow-jo-'||v_scheduled));
  v_prefix:='JO-'||replace(v_scheduled,'-','')||'-';
  SELECT coalesce(max(substring(j."jobOrderNo" from length(v_prefix)+1)::integer),0)+1 INTO v_num
  FROM projectflow_import."JobOrders" j WHERE j."jobOrderNo" LIKE v_prefix||'%' AND substring(j."jobOrderNo" from length(v_prefix)+1) ~ '^[0-9]+$';
  v_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."JobOrders" ("id","jobOrderNo","title","description","scheduledDate","startTime","targetTime","issuedBy","assignedTo","approverUsername","status","progress","progressNote","approvalNote","createdAt","updatedAt","approvedBy","approvedAt","finishDate","priority")
  VALUES (v_id,v_prefix||lpad(v_num::text,3,'0'),v_title,v_description,v_scheduled,v_start_time,v_target_time,v_user.username,v_assignee.username,v_approver.username,'assigned','0','','',v_now,v_now,'','',v_finish,v_priority);
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,v_id,'created','0','Job Order diterbitkan.',v_user.username,v_user.full_name,v_now);
  SELECT to_jsonb(j) INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=v_id;
  RETURN jsonb_build_object('success',true,'jobOrder',v_job,'message','Job Order '||v_prefix||lpad(v_num::text,3,'0')||' berhasil dibuat.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_item record; v_assignee public.projectflow_app_users%ROWTYPE; v_approver public.projectflow_app_users%ROWTYPE;
  v_title text; v_desc text; v_sched text; v_finish text; v_start text; v_target text; v_priority text; v_changed text[]:=ARRAY[]::text[]; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND OR lower(trim(v_item."issuedBy"))<>lower(v_user.username) THEN RAISE EXCEPTION 'Hanya pemberi Job Order yang dapat mengedit data ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status") IN ('done','awaiting-job-approval') THEN RAISE EXCEPTION 'Job Order selesai atau menunggu persetujuan tidak dapat diedit.'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_desc:=trim(coalesce(p_data->>'description',''));
  v_sched:=p_data->>'scheduledDate'; v_finish:=p_data->>'finishDate'; v_start:=coalesce(p_data->>'startTime',''); v_target:=p_data->>'targetTime'; v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_title='' OR length(v_title)>200 OR length(v_desc)>4000 THEN RAISE EXCEPTION 'Judul wajib diisi; maksimal 200 karakter dan uraian maksimal 4.000 karakter.'; END IF;
  IF coalesce(v_sched,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_finish,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_finish::date<v_sched::date THEN RAISE EXCEPTION 'Rentang tanggal Job Order tidak valid.'; END IF;
  IF coalesce(v_target,'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' OR (v_start<>'' AND v_start !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$') THEN RAISE EXCEPTION 'Format jam Job Order tidak valid.'; END IF;
  IF v_finish=v_sched AND v_start<>'' AND v_start>v_target THEN RAISE EXCEPTION 'Jam target selesai harus setelah jam mulai.'; END IF;
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Job Order tidak valid.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'assignedTo',''))) AND (status='active' OR username=v_item."assignedTo");
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee.role,v_assignee.additional_roles) && ARRAY['project_manager','supervisor','coordinator','technician','rnd']) THEN RAISE EXCEPTION 'Penerima Job Order harus pengguna operasional aktif.'; END IF;
  SELECT * INTO v_approver FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'approverUsername',''))) AND (status='active' OR username=v_item."approverUsername");
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_approver.role,v_approver.additional_roles) && ARRAY['admin','project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Pilih penanggung jawab yang berwenang menyetujui hasil.'; END IF;
  IF v_approver.username=v_assignee.username THEN RAISE EXCEPTION 'Penerima Job Order tidak dapat menyetujui hasil pekerjaannya sendiri.'; END IF;
  IF coalesce(nullif(v_item."progress",'')::numeric,0)>0 AND v_assignee.username<>v_item."assignedTo" THEN RAISE EXCEPTION 'PIC penerima tidak dapat diganti setelah progres dimulai.'; END IF;
  IF v_title IS DISTINCT FROM v_item."title" THEN v_changed:=array_append(v_changed,'judul'); END IF;
  IF v_desc IS DISTINCT FROM v_item."description" THEN v_changed:=array_append(v_changed,'uraian'); END IF;
  IF v_sched IS DISTINCT FROM v_item."scheduledDate" THEN v_changed:=array_append(v_changed,'tanggal mulai'); END IF;
  IF v_finish IS DISTINCT FROM v_item."finishDate" THEN v_changed:=array_append(v_changed,'tanggal selesai'); END IF;
  IF v_start IS DISTINCT FROM v_item."startTime" THEN v_changed:=array_append(v_changed,'jam mulai'); END IF;
  IF v_target IS DISTINCT FROM v_item."targetTime" THEN v_changed:=array_append(v_changed,'jam selesai'); END IF;
  IF v_priority IS DISTINCT FROM v_item."priority" THEN v_changed:=array_append(v_changed,'prioritas'); END IF;
  IF v_assignee.username IS DISTINCT FROM v_item."assignedTo" THEN v_changed:=array_append(v_changed,'penerima'); END IF;
  IF v_approver.username IS DISTINCT FROM v_item."approverUsername" THEN v_changed:=array_append(v_changed,'penanggung jawab persetujuan'); END IF;
  IF cardinality(v_changed)=0 THEN RETURN jsonb_build_object('success',true,'message','Tidak ada perubahan pada Job Order.'); END IF;
  v_now:=now()::text;
  UPDATE projectflow_import."JobOrders" SET "title"=v_title,"description"=v_desc,"scheduledDate"=v_sched,"finishDate"=v_finish,"startTime"=v_start,"targetTime"=v_target,"priority"=v_priority,"assignedTo"=v_assignee.username,"approverUsername"=v_approver.username,"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,'edited',coalesce(v_item."progress",'0'),'Data Job Order diperbarui: '||array_to_string(v_changed,', ')||'.',v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'message','Job Order '||v_item."jobOrderNo"||' berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_job_order_progress(p_id text,p_progress integer,p_note text,p_evidence jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_item record; v_status text; v_now text; v_file jsonb; v_file_id text; v_stage_size bigint;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND OR lower(trim(v_item."assignedTo"))<>lower(v_user.username) THEN RAISE EXCEPTION 'Hanya PIC penerima Job Order yang dapat memperbarui progres.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status") IN ('done','awaiting-job-approval') THEN RAISE EXCEPTION 'Job Order menunggu persetujuan atau sudah selesai.'; END IF;
  IF p_progress IS NULL OR p_progress NOT BETWEEN 0 AND 100 THEN RAISE EXCEPTION 'Progres harus berupa angka 0 sampai 100.'; END IF;
  IF length(coalesce(p_note,''))>2000 THEN RAISE EXCEPTION 'Catatan progres maksimal 2.000 karakter.'; END IF;
  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'Daftar bukti pekerjaan tidak valid.'; END IF;
  IF jsonb_array_length(p_evidence)<1 OR jsonb_array_length(p_evidence)>10 THEN RAISE EXCEPTION 'Lampirkan 1 sampai 10 file bukti.'; END IF;
  v_status:=CASE WHEN p_progress=100 THEN 'awaiting-job-approval' ELSE 'in-progress' END; v_now:=now()::text;
  UPDATE projectflow_import."JobOrders" SET "progress"=p_progress::text,"progressNote"=coalesce(p_note,''),"status"=v_status,"approvalNote"='',"updatedAt"=v_now WHERE "id"=p_id;
  FOR v_file IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    v_file_id:=coalesce(v_file->>'fileId','');
    IF v_file_id LIKE 'drive:%' THEN
      v_stage_size:=public.projectflow_consume_drive_evidence(v_file_id,'job-order',p_id,
        left(v_file->>'fileName',255),lower(coalesce(v_file->>'mimeType','')));
      IF v_stage_size IS NULL THEN RAISE EXCEPTION 'Bukti Drive tidak valid, kedaluwarsa, atau bukan milik sesi ini.' USING ERRCODE='42501'; END IF;
    ELSIF v_file_id NOT LIKE 'storage:'||p_id||'/%' OR v_file_id LIKE '%..%' THEN
      RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.';
    END IF;
    IF coalesce(v_file->>'fileName','')='' OR length(coalesce(v_file->>'fileName',''))>255 OR length(coalesce(v_file->>'caption',''))>500 THEN RAISE EXCEPTION 'Metadata bukti Job Order tidak valid.'; END IF;
    INSERT INTO projectflow_import."JobOrderEvidence" ("id","jobOrderId","fileId","fileName","mimeType","fileUrl","previewUrl","uploadedBy","createdAt","caption")
    VALUES (gen_random_uuid()::text,p_id,v_file_id,v_file->>'fileName',coalesce(v_file->>'mimeType','application/octet-stream'),coalesce(v_file->>'fileUrl',''),coalesce(v_file->>'previewUrl',''),v_user.legacy_user_id,v_now,coalesce(v_file->>'caption',''));
  END LOOP;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,CASE WHEN p_progress=100 THEN 'submitted-for-approval' ELSE 'progress-updated' END,p_progress::text,coalesce(p_note,'')||' · '||jsonb_array_length(p_evidence)||' bukti dilampirkan.',v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'status',v_status,'message',CASE WHEN p_progress=100 THEN 'Hasil pekerjaan dikirim untuk persetujuan.' ELSE 'Progres Job Order berhasil diperbarui.' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_review_job_order(p_id text,p_decision text,p_comment text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_item record; v_visible boolean; v_now text; v_status text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF 'director'=ANY(v_roles) AND NOT 'admin'=ANY(v_roles) THEN RAISE EXCEPTION 'Direksi hanya dapat memantau Job Order.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_item FROM projectflow_import."JobOrders" j WHERE j."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Job Order tidak ditemukan.'; END IF;
  v_visible:=public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,v_item."issuedBy",v_item."assignedTo",v_item."approverUsername");
  IF NOT v_visible OR (NOT public.projectflow_job_order_approver_is(v_item."approverUsername",v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name) AND NOT 'admin'=ANY(v_roles)) THEN RAISE EXCEPTION 'Persetujuan hanya dapat dilakukan oleh penanggung jawab yang ditunjuk.' USING ERRCODE='42501'; END IF;
  IF lower(v_item."status")<>'awaiting-job-approval' THEN RAISE EXCEPTION 'Job Order belum menunggu persetujuan hasil.'; END IF;
  IF p_decision IS NULL OR p_decision NOT IN ('approved','revision') THEN RAISE EXCEPTION 'Keputusan persetujuan tidak valid.'; END IF;
  IF length(coalesce(p_comment,''))>2000 OR (p_decision='revision' AND trim(coalesce(p_comment,''))='') THEN RAISE EXCEPTION 'Catatan revisi wajib diisi dan maksimal 2.000 karakter.'; END IF;
  v_now:=now()::text; v_status:=CASE WHEN p_decision='approved' THEN 'done' ELSE 'revision' END;
  UPDATE projectflow_import."JobOrders" SET "status"=v_status,"progress"=CASE WHEN p_decision='approved' THEN '100' ELSE "progress" END,"approvalNote"=coalesce(p_comment,''),"approvedBy"=CASE WHEN p_decision='approved' THEN v_user.username ELSE '' END,"approvedAt"=CASE WHEN p_decision='approved' THEN v_now ELSE '' END,"updatedAt"=v_now WHERE "id"=p_id;
  INSERT INTO projectflow_import."JobOrderHistory" ("id","jobOrderId","action","progress","note","actorUsername","actorName","createdAt")
  VALUES (gen_random_uuid()::text,p_id,p_decision,CASE WHEN p_decision='approved' THEN '100' ELSE coalesce(v_item."progress",'0') END,coalesce(p_comment,''),v_user.username,v_user.full_name,v_now);
  RETURN jsonb_build_object('success',true,'status',v_status,'message',CASE WHEN p_decision='approved' THEN 'Hasil Job Order disetujui.' ELSE 'Job Order dikembalikan untuk revisi.' END);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_job_order_evidence(p_job_order_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_job record; v_file record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'job-orders') THEN RAISE EXCEPTION 'Menu Job Order belum diaktifkan.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT * INTO v_job FROM projectflow_import."JobOrders" j WHERE j."id"=p_job_order_id;
  IF NOT FOUND OR NOT public.projectflow_can_view_job_order(v_user.username,v_user.legacy_user_id,v_user.email,v_user.full_name,v_roles,v_job."issuedBy",v_job."assignedTo",v_job."approverUsername") THEN RAISE EXCEPTION 'Job Order tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_file FROM projectflow_import."JobOrderEvidence" e WHERE e."jobOrderId"=p_job_order_id AND e."fileId"=p_file_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Berkas tidak tercatat sebagai bukti Job Order.'; END IF;
  RETURN to_jsonb(v_file);
END;
$$;

-- Storage policies bind an uploaded object to the assigned PIC and job ID.
CREATE OR REPLACE FUNCTION public.projectflow_can_upload_job_order_evidence(p_job_order_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."JobOrders" j ON lower(j."assignedTo")=lower(u.username)
    WHERE u.auth_user_id=auth.uid() AND u.status='active' AND j."id"=p_job_order_id
      AND lower(j."status") NOT IN ('done','awaiting-job-approval')
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'job-orders')
  )
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_job_order_evidence(p_job_order_id text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.projectflow_app_users u
    JOIN projectflow_import."JobOrders" j ON j."id"=p_job_order_id
    WHERE u.auth_user_id=auth.uid() AND u.status='active'
      AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'job-orders')
      AND public.projectflow_can_view_job_order(
        u.username,u.legacy_user_id,u.email,u.full_name,
        public.projectflow_role_list(u.role,u.additional_roles),j."issuedBy",j."assignedTo",j."approverUsername"
      )
  )
$$;

INSERT INTO storage.buckets (id,name,public,file_size_limit,allowed_mime_types)
VALUES ('projectflow-evidence','projectflow-evidence',false,10485760,ARRAY['image/*','application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation','text/plain','text/csv'])
ON CONFLICT (id) DO UPDATE SET public=false,file_size_limit=10485760,allowed_mime_types=EXCLUDED.allowed_mime_types;

REVOKE ALL ON FUNCTION public.projectflow_user_menu_enabled(text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_can_view_job_order(text,text,text,text,text[],text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_job_order_approver_is(text,text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_job_orders(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_job_order(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_job_order_progress(text,integer,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_review_job_order(text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_job_order_evidence(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_upload_job_order_evidence(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_job_order_evidence(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_job_orders(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_job_order(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_job_order_progress(text,integer,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_review_job_order(text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_job_order_evidence(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_upload_job_order_evidence(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_job_order_evidence(text) TO authenticated;

DROP POLICY IF EXISTS projectflow_job_order_evidence_insert ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_insert ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_upload_job_order_evidence(split_part(name,'/',1))
  );
DROP POLICY IF EXISTS projectflow_job_order_evidence_select ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_select ON storage.objects
  FOR SELECT TO authenticated
  USING (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_read_job_order_evidence(split_part(name,'/',1))
  );
DROP POLICY IF EXISTS projectflow_job_order_evidence_delete ON storage.objects;
CREATE POLICY projectflow_job_order_evidence_delete ON storage.objects
  FOR DELETE TO authenticated
  USING (
    bucket_id='projectflow-evidence'
    AND public.projectflow_can_upload_job_order_evidence(split_part(name,'/',1))
  );

NOTIFY pgrst, 'reload schema';
COMMIT;
