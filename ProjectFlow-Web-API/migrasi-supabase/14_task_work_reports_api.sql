-- API laporan pekerjaan, kop, template, dan logo.
-- Jalankan setelah 13_weekly_reports_api.sql.
BEGIN;

CREATE INDEX IF NOT EXISTS projectflow_work_reports_task_created_idx
  ON projectflow_import."TaskWorkReports" ("taskId", "createdAt" DESC);
CREATE INDEX IF NOT EXISTS projectflow_work_reports_reporter_date_idx
  ON projectflow_import."TaskWorkReports" ("reporterId", "reportDate" DESC);

CREATE OR REPLACE FUNCTION public.projectflow_work_report_safe_jsonb(p_value text,p_fallback jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
BEGIN
  IF coalesce(trim(p_value),'')='' THEN RETURN p_fallback; END IF;
  RETURN p_value::jsonb;
EXCEPTION WHEN others THEN RETURN p_fallback;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_work_report_template_snapshot(p_template jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_template jsonb:=coalesce(p_template,'{}'::jsonb); v_color text;
BEGIN
  v_color:=coalesce(nullif(v_template->>'accentColor',''),'#0891b2');
  IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN v_color:='#0891b2'; END IF;
  RETURN jsonb_build_object(
    'id',coalesce(nullif(v_template->>'id',''),'default-standard'),
    'name',coalesce(nullif(v_template->>'name',''),'Standar Laporan Pekerjaan'),
    'headerLayout',CASE WHEN v_template->>'headerLayout' IN ('left','center','right') THEN v_template->>'headerLayout' ELSE 'left' END,
    'pageOrientation',CASE WHEN v_template->>'pageOrientation'='landscape' THEN 'landscape' ELSE 'portrait' END,
    'accentColor',v_color,
    'introHeading',coalesce(nullif(v_template->>'introHeading',''),'PENDAHULUAN'),
    'workHeading',coalesce(nullif(v_template->>'workHeading',''),'URAIAN PEKERJAAN DAN BUKTI'),
    'closingHeading',coalesce(nullif(v_template->>'closingHeading',''),'PENUTUP'),
    'picSignatureLabel',coalesce(nullif(v_template->>'picSignatureLabel',''),'PIC'),
    'responsibleSignatureLabel',coalesce(nullif(v_template->>'responsibleSignatureLabel',''),'Penanggung Jawab')
  );
END;
$$;

-- Mengembalikan hanya bukti completion terbaru yang sudah disetujui. Data Drive
-- legacy tetap disertakan sebagai metadata; file lama perlu dipindah ke Storage.
CREATE OR REPLACE FUNCTION public.projectflow_work_report_completion_evidence(
  p_task_id text,p_target_type text,p_target_id text
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_update record; v_files jsonb; v_legacy record; v_found boolean:=false;
BEGIN
  SELECT u.* INTO v_update FROM projectflow_import."TaskProgressUpdates" u
  WHERE u."taskId"=p_task_id AND u."targetType"=p_target_type AND u."targetId"=p_target_id
  ORDER BY u."createdAt" DESC,u."id" DESC LIMIT 1;
  v_found:=FOUND;
  IF v_found THEN
    IF (CASE WHEN v_update."requestedProgress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,v_update."requestedProgress"::numeric) ELSE 0 END)<100
       OR public.projectflow_task_progress_state(v_update."id")->>'state'<>'approved' THEN RETURN NULL; END IF;
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'fileId',coalesce(e."fileId",''),'fileName',coalesce(nullif(e."fileName",''),'Bukti pekerjaan'),
      'mimeType',coalesce(e."mimeType",''),'fileUrl',coalesce(e."fileUrl",''),
      'previewUrl',coalesce(e."previewUrl",''),'caption',coalesce(e."caption",'')
    ) ORDER BY e."createdAt",e."id"),'[]'::jsonb) INTO v_files
    FROM projectflow_import."TaskProgressEvidence" e WHERE e."updateId"=v_update."id";
    IF jsonb_array_length(v_files)=0 THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate',coalesce(v_update."workDate",''),
      'workDescription',coalesce(nullif(v_update."resultSummary",''),nullif(v_update."note",''),''),
      'issuesAndResolution',coalesce(v_update."issuesAndResolution",''),'evidence',v_files);
  END IF;

  IF p_target_type='task' THEN
    SELECT t.* INTO v_legacy FROM projectflow_import."Tasks" t WHERE t."id"=p_target_id AND t."id"=p_task_id;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF coalesce(v_legacy."evidenceFileId",'')='' AND coalesce(v_legacy."evidenceUrl",'')=''
       AND coalesce(v_legacy."evidenceFileUrl",'')='' AND coalesce(v_legacy."approvalEvidenceFileId",'')=''
       AND coalesce(v_legacy."approvalEvidenceUrl",'')='' AND coalesce(v_legacy."approvalEvidenceFileUrl",'')='' THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate','','workDescription',coalesce(v_legacy."completionNote",''),'issuesAndResolution','',
      'evidence',jsonb_build_array(jsonb_build_object(
        'fileId',coalesce(nullif(v_legacy."evidenceFileId",''),v_legacy."approvalEvidenceFileId",''),
        'fileName',coalesce(nullif(v_legacy."evidenceFileName",''),nullif(v_legacy."approvalEvidenceFileName",''),'Bukti pekerjaan'),
        'mimeType',coalesce(nullif(v_legacy."evidenceMimeType",''),v_legacy."approvalEvidenceMimeType",''),
        'fileUrl',coalesce(nullif(v_legacy."evidenceFileUrl",''),nullif(v_legacy."evidenceUrl",''),nullif(v_legacy."approvalEvidenceFileUrl",''),v_legacy."approvalEvidenceUrl",''),
        'previewUrl',coalesce(nullif(v_legacy."evidencePreviewUrl",''),v_legacy."approvalEvidencePreviewUrl",''),'caption','')));
  ELSIF p_target_type='subtask' THEN
    SELECT s.* INTO v_legacy FROM projectflow_import."Subtasks" s WHERE s."id"=p_target_id AND s."taskId"=p_task_id;
    IF NOT FOUND OR (coalesce(v_legacy."evidenceFileId",'')='' AND coalesce(v_legacy."evidenceUrl",'')=''
       AND coalesce(v_legacy."evidencePreviewUrl",'')='') THEN RETURN NULL; END IF;
    RETURN jsonb_build_object('workDate','','workDescription','','issuesAndResolution','',
      'evidence',jsonb_build_array(jsonb_build_object('fileId',coalesce(v_legacy."evidenceFileId",''),
        'fileName',coalesce(nullif(v_legacy."evidenceFileName",''),'Bukti pekerjaan'),'mimeType',coalesce(v_legacy."evidenceMimeType",''),
        'fileUrl',coalesce(v_legacy."evidenceUrl",''),'previewUrl',coalesce(v_legacy."evidencePreviewUrl",''),'caption','')));
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_snapshot(p_task_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_task record; v_project record; v_completion jsonb;
  v_items jsonb:='[]'::jsonb; v_subtask record; v_depth integer; v_responsible text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RETURN NULL; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t
  WHERE t."id"=p_task_id AND lower(trim(t."assignedTo"))=lower(v_user.username) AND lower(trim(t."status"))='done';
  IF NOT FOUND OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN RETURN NULL; END IF;
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT FOUND OR NOT public.projectflow_material_can_access_project(v_user,v_project."id") THEN RETURN NULL; END IF;
  v_completion:=public.projectflow_work_report_completion_evidence(p_task_id,'task',p_task_id);
  IF v_completion IS NULL THEN RETURN NULL; END IF;
  SELECT nullif(u.full_name,'') INTO v_responsible
  FROM public.projectflow_app_users u WHERE lower(u.username)=lower(coalesce(v_task."coordinator",'')) LIMIT 1;
  IF coalesce(v_responsible,'')='' THEN
    SELECT nullif(u.full_name,'') INTO v_responsible FROM public.projectflow_app_users u
    WHERE lower(u.username)=lower(coalesce(v_project."manager",'')) LIMIT 1;
  END IF;
  IF coalesce(v_responsible,'')='' THEN
    SELECT nullif(u.full_name,'') INTO v_responsible FROM public.projectflow_app_users u
    WHERE lower(u.username)=lower(coalesce(v_project."supervisor",'')) LIMIT 1;
  END IF;
  v_items:=v_items||jsonb_build_array(jsonb_build_object(
    'id',v_task."id",'type','task','title',coalesce(nullif(v_task."title",''),'Task'),'parentTitle','',
    'assignedTo',coalesce(v_task."assignedTo",''),'assignedName',coalesce(nullif((SELECT u.full_name FROM public.projectflow_app_users u WHERE lower(u.username)=lower(v_task."assignedTo") LIMIT 1),''),v_task."assignedTo",'—'),
    'startDate',coalesce(v_task."startDate",''),'dueDate',coalesce(v_task."dueDate",''),'workDate',coalesce(v_completion->>'workDate',''),
    'workDescription',coalesce(v_completion->>'workDescription',''),'issuesAndResolution',coalesce(v_completion->>'issuesAndResolution',''),
    'progress',100,'evidence',coalesce(v_completion->'evidence','[]'::jsonb)));

  FOR v_subtask IN
    WITH RECURSIVE tree(root_id,node_id,path) AS (
      SELECT s."id",s."id",ARRAY[s."id"]::text[] FROM projectflow_import."Subtasks" s WHERE s."taskId"=p_task_id
      UNION ALL
      SELECT tree.root_id,child."id",tree.path||child."id"
      FROM tree JOIN projectflow_import."Subtasks" child ON child."taskId"=p_task_id AND child."parentSubtaskId"=tree.node_id
      WHERE NOT child."id"=ANY(tree.path) AND cardinality(tree.path)<50
    ), complete_nodes AS (
      SELECT tree.root_id,bool_and(lower(coalesce(node."isCompleted",'false'))='true' AND
        CASE WHEN node."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,node."progress"::numeric) ELSE 0 END>=100) AS complete
      FROM tree JOIN projectflow_import."Subtasks" node ON node."id"=tree.node_id GROUP BY tree.root_id
    )
    SELECT s.*,
      coalesce(parent."text",v_task."title",'') AS report_parent_title,
      coalesce(nullif(pic.full_name,''),s."assignedTo",'Belum ditentukan') AS pic_name,
      coalesce(depths.depth,0) AS depth
    FROM projectflow_import."Subtasks" s JOIN complete_nodes ON complete_nodes.root_id=s."id" AND complete_nodes.complete
    LEFT JOIN projectflow_import."Subtasks" parent ON parent."id"=s."parentSubtaskId" AND parent."taskId"=p_task_id
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(s."assignedTo")
    LEFT JOIN LATERAL (
      WITH RECURSIVE ancestors(node_id,parent_id,depth,path) AS (
        SELECT s."id",s."parentSubtaskId",0,ARRAY[s."id"]::text[]
        UNION ALL
        SELECT parent_node."id",parent_node."parentSubtaskId",ancestors.depth+1,ancestors.path||parent_node."id"
        FROM ancestors JOIN projectflow_import."Subtasks" parent_node ON parent_node."id"=ancestors.parent_id AND parent_node."taskId"=p_task_id
        WHERE NOT parent_node."id"=ANY(ancestors.path) AND ancestors.depth<50
      ) SELECT max(depth) AS depth FROM ancestors
    ) depths ON true
    WHERE s."taskId"=p_task_id AND public.projectflow_subtask_visible_to_user(v_user,s."id")
    ORDER BY s."createdAt",s."id"
  LOOP
    v_completion:=public.projectflow_work_report_completion_evidence(p_task_id,'subtask',v_subtask."id");
    IF v_completion IS NULL THEN CONTINUE; END IF;
    v_items:=v_items||jsonb_build_array(jsonb_build_object(
      'id',v_subtask."id",'type','subtask','title',coalesce(nullif(v_subtask."text",''),'Subtask'),
      'parentTitle',v_subtask.report_parent_title,'assignedTo',coalesce(v_subtask."assignedTo",''),'assignedName',v_subtask.pic_name,
      'startDate',coalesce(v_subtask."startDate",''),'dueDate',coalesce(v_subtask."dueDate",''),'workDate',coalesce(v_completion->>'workDate',''),
      'workDescription',coalesce(v_completion->>'workDescription',''),'issuesAndResolution',coalesce(v_completion->>'issuesAndResolution',''),
      'progress',100,'depth',v_subtask.depth,'weight',CASE WHEN v_subtask."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN v_subtask."weight"::numeric ELSE 1 END,
      'evidence',coalesce(v_completion->'evidence','[]'::jsonb)));
  END LOOP;
  RETURN jsonb_build_object('projectId',v_project."id",'projectName',coalesce(v_project."name",'Project'),
    'taskId',v_task."id",'taskTitle',coalesce(v_task."title",'Task'),'startDate',coalesce(v_task."startDate",''),
    'dueDate',coalesce(v_task."dueDate",''),'progress',100,'responsibleName',coalesce(v_responsible,''),'items',v_items);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_can_manage boolean;
  v_options jsonb:='[]'::jsonb; v_reports jsonb:='[]'::jsonb; v_letterheads jsonb:='[]'::jsonb; v_templates jsonb:='[]'::jsonb;
  v_task record; v_report record; v_letterhead record; v_template record; v_snapshot jsonb; v_option jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN
    RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501';
  END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_can_manage:=v_roles && ARRAY['admin','project_manager'];
  FOR v_task IN SELECT t."id" FROM projectflow_import."Tasks" t
    WHERE lower(trim(t."assignedTo"))=lower(v_user.username) AND lower(trim(t."status"))='done'
    ORDER BY t."dueDate" DESC,t."title" LOOP
    v_option:=public.projectflow_get_task_work_report_snapshot(v_task."id");
    IF v_option IS NOT NULL THEN v_options:=v_options||jsonb_build_array(v_option); END IF;
  END LOOP;
  FOR v_report IN SELECT r.* FROM projectflow_import."TaskWorkReports" r
    LEFT JOIN projectflow_import."Tasks" t ON t."id"=r."taskId"
    WHERE r."reporterId"=v_user.legacy_user_id OR
      (t."id" IS NOT NULL AND public.projectflow_task_visible_to_user(v_user,t."id"))
    ORDER BY r."reportDate" DESC,r."createdAt" DESC LOOP
    v_reports:=v_reports||jsonb_build_array(jsonb_build_object(
      'id',v_report."id",'title',v_report."title",'reportDate',v_report."reportDate",'projectId',v_report."projectId",
      'projectName',v_report."projectName",'taskId',v_report."taskId",'taskTitle',v_report."taskTitle",
      'reporterName',v_report."reporterName",'responsibleName',v_report."responsibleName",'openingText',v_report."openingText",
      'closingText',v_report."closingText",'items',public.projectflow_work_report_safe_jsonb(v_report."itemsSnapshot",'[]'::jsonb),
      'letterheadSnapshot',public.projectflow_work_report_safe_jsonb(v_report."letterheadSnapshot",'null'::jsonb),
      'templateSnapshot',public.projectflow_work_report_template_snapshot(public.projectflow_work_report_safe_jsonb(v_report."templateSnapshot",'{}'::jsonb)),
      'createdAt',v_report."createdAt"));
  END LOOP;
  FOR v_letterhead IN SELECT l.* FROM projectflow_import."TaskWorkReportLetterheads" l ORDER BY l."name" LOOP
    v_letterheads:=v_letterheads||jsonb_build_array(to_jsonb(v_letterhead));
  END LOOP;
  FOR v_template IN SELECT t.* FROM projectflow_import."TaskWorkReportTemplates" t ORDER BY t."name" LOOP
    v_templates:=v_templates||jsonb_build_array(public.projectflow_work_report_template_snapshot(to_jsonb(v_template))||jsonb_build_object('createdBy',v_template."createdBy",'updatedAt',v_template."updatedAt"));
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"='default-standard') THEN
    v_templates:=jsonb_build_array(public.projectflow_work_report_template_snapshot(NULL))||v_templates;
  END IF;
  RETURN jsonb_build_object('actor',jsonb_build_object('id',v_user.legacy_user_id,'username',v_user.username,'fullName',coalesce(v_user.full_name,v_user.username)),
    'canManageTemplates',v_can_manage,'taskOptions',v_options,'reports',v_reports,'letterheads',v_letterheads,'templates',v_templates);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_snapshot jsonb; v_template jsonb; v_letterhead jsonb;
  v_template_row record; v_letterhead_row record; v_title text; v_report_date text; v_opening text; v_closing text; v_responsible text; v_id text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_title:=trim(coalesce(p_data->>'title','')); v_report_date:=coalesce(p_data->>'reportDate','');
  v_opening:=trim(coalesce(p_data->>'openingText','')); v_closing:=trim(coalesce(p_data->>'closingText','')); v_responsible:=trim(coalesce(p_data->>'responsibleName',''));
  IF v_title='' OR length(v_title)>200 THEN RAISE EXCEPTION 'Judul laporan wajib diisi (maksimal 200 karakter).'; END IF;
  IF v_report_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal laporan tidak valid.'; END IF;
  BEGIN PERFORM v_report_date::date; EXCEPTION WHEN others THEN RAISE EXCEPTION 'Tanggal laporan tidak valid.'; END;
  IF length(v_opening)>4000 OR length(v_closing)>4000 OR length(v_responsible)>160 THEN RAISE EXCEPTION 'Redaksi atau nama penanggung jawab terlalu panjang.'; END IF;
  IF v_opening='' OR v_closing='' OR v_responsible='' THEN RAISE EXCEPTION 'Redaksi pembukaan, penutupan, dan nama penanggung jawab wajib diisi.'; END IF;
  v_snapshot:=public.projectflow_get_task_work_report_snapshot(coalesce(p_data->>'taskId',''));
  IF v_snapshot IS NULL THEN RAISE EXCEPTION 'Task belum selesai dan disetujui beserta bukti pekerjaannya, atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  SELECT t.* INTO v_template_row FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"=coalesce(p_data->>'templateId','') LIMIT 1;
  IF coalesce(p_data->>'templateId','') NOT IN ('','default-standard') AND NOT FOUND THEN RAISE EXCEPTION 'Template laporan tidak ditemukan. Muat ulang halaman lalu pilih template yang tersedia.'; END IF;
  IF FOUND THEN v_template:=public.projectflow_work_report_template_snapshot(to_jsonb(v_template_row));
  ELSE v_template:=public.projectflow_work_report_template_snapshot(NULL); END IF;
  IF coalesce(p_data->>'letterheadId','')<>'' THEN
    SELECT l.* INTO v_letterhead_row FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=p_data->>'letterheadId' LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat tidak ditemukan. Muat ulang halaman lalu pilih kop yang tersedia.'; END IF;
    v_letterhead:=jsonb_build_object('id',v_letterhead_row."id",'name',v_letterhead_row."name",'companyName',v_letterhead_row."companyName",
      'subtitle',v_letterhead_row."subtitle",'address',v_letterhead_row."address",'contact',v_letterhead_row."contact",
      'logoFileId',v_letterhead_row."logoFileId",'logoFileName',v_letterhead_row."logoFileName",'logoMimeType',v_letterhead_row."logoMimeType");
  ELSE v_letterhead:='null'::jsonb; END IF;
  v_id:=gen_random_uuid()::text; v_now:=now()::text;
  INSERT INTO projectflow_import."TaskWorkReports" ("id","title","reportDate","projectId","projectName","taskId","taskTitle","reporterId","reporterUsername","reporterName","responsibleName","openingText","closingText","itemsSnapshot","letterheadSnapshot","templateSnapshot","createdAt")
  VALUES (v_id,v_title,v_report_date,v_snapshot->>'projectId',v_snapshot->>'projectName',v_snapshot->>'taskId',v_snapshot->>'taskTitle',v_user.legacy_user_id,v_user.username,coalesce(v_user.full_name,v_user.username),v_responsible,v_opening,v_closing,(v_snapshot->'items')::text,v_letterhead::text,v_template::text,v_now);
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt")
  VALUES (gen_random_uuid()::text,v_user.legacy_user_id,'create','task_work_report',v_id,'Menyimpan laporan pekerjaan '||v_title,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Laporan pekerjaan berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report_template(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_existing record; v_template jsonb; v_id text; v_name text; v_now text; v_is_new boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Manager yang dapat mengelola template laporan.' USING ERRCODE='42501'; END IF;
  v_name:=trim(coalesce(p_data->>'name',''));
  IF v_name='' OR length(v_name)>120 THEN RAISE EXCEPTION 'Nama template wajib diisi (maksimal 120 karakter).'; END IF;
  IF coalesce(p_data->>'headerLayout','') NOT IN ('left','center','right') OR coalesce(p_data->>'pageOrientation','') NOT IN ('portrait','landscape') THEN RAISE EXCEPTION 'Posisi kop atau orientasi halaman tidak valid.'; END IF;
  IF coalesce(p_data->>'accentColor','') !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna aksen template tidak valid.'; END IF;
  IF length(coalesce(p_data->>'introHeading',''))>100 OR length(coalesce(p_data->>'workHeading',''))>120 OR length(coalesce(p_data->>'closingHeading',''))>100 OR length(coalesce(p_data->>'picSignatureLabel',''))>80 OR length(coalesce(p_data->>'responsibleSignatureLabel',''))>100 THEN RAISE EXCEPTION 'Label template terlalu panjang.'; END IF;
  v_id:=coalesce(nullif(p_data->>'id',''),'');
  IF v_id='default-standard' THEN v_id:=''; END IF;
  IF v_id<>'' THEN
    SELECT t.* INTO v_existing FROM projectflow_import."TaskWorkReportTemplates" t WHERE t."id"=v_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Template yang akan diperbarui tidak ditemukan.'; END IF;
  END IF;
  v_now:=now()::text; v_template:=public.projectflow_work_report_template_snapshot(p_data);
  v_is_new:=v_id='';
  IF v_is_new THEN v_id:=gen_random_uuid()::text;
    INSERT INTO projectflow_import."TaskWorkReportTemplates" ("id","name","headerLayout","pageOrientation","accentColor","introHeading","workHeading","closingHeading","picSignatureLabel","responsibleSignatureLabel","createdBy","createdAt","updatedAt")
    VALUES (v_id,v_name,v_template->>'headerLayout',v_template->>'pageOrientation',v_template->>'accentColor',v_template->>'introHeading',v_template->>'workHeading',v_template->>'closingHeading',v_template->>'picSignatureLabel',v_template->>'responsibleSignatureLabel',v_user.legacy_user_id,v_now,v_now);
  ELSE
    UPDATE projectflow_import."TaskWorkReportTemplates" SET "name"=v_name,"headerLayout"=v_template->>'headerLayout',"pageOrientation"=v_template->>'pageOrientation',"accentColor"=v_template->>'accentColor',"introHeading"=v_template->>'introHeading',"workHeading"=v_template->>'workHeading',"closingHeading"=v_template->>'closingHeading',"picSignatureLabel"=v_template->>'picSignatureLabel',"responsibleSignatureLabel"=v_template->>'responsibleSignatureLabel',"updatedAt"=v_now WHERE "id"=v_id;
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES (gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN v_is_new THEN 'create' ELSE 'update' END,'task_work_report_template',v_id,'Mengatur template laporan '||v_name,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Template berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_task_work_report_logo(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status='active'
    AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'reports')
    AND public.projectflow_role_list(u.role,u.additional_roles) && ARRAY['admin','project_manager']
    AND p_path LIKE 'letterheads/%' AND p_path !~ '(^|/)\.\.?(/|$)')
$$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_task_work_report_logo(p_path text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE u.auth_user_id=auth.uid() AND u.status='active'
    AND public.projectflow_user_menu_enabled(u.role,u.additional_roles,'reports') AND p_path LIKE 'letterheads/%')
$$;

CREATE OR REPLACE FUNCTION public.projectflow_save_task_work_report_letterhead(p_data jsonb,p_file jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_existing record; v_id text; v_name text; v_company text; v_logo_id text; v_logo_name text; v_logo_mime text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Manager yang dapat mengelola kop laporan.' USING ERRCODE='42501'; END IF;
  v_name:=trim(coalesce(p_data->>'name','')); v_company:=trim(coalesce(p_data->>'companyName',''));
  IF v_name='' OR v_company='' THEN RAISE EXCEPTION 'Nama kop dan nama perusahaan wajib diisi.'; END IF;
  IF length(v_name)>120 OR length(v_company)>180 OR length(coalesce(p_data->>'subtitle',''))>180 OR length(coalesce(p_data->>'address',''))>500 OR length(coalesce(p_data->>'contact',''))>240 THEN RAISE EXCEPTION 'Informasi kop melebihi batas panjang.'; END IF;
  v_id:=coalesce(nullif(p_data->>'id',''),'');
  IF v_id<>'' THEN SELECT l.* INTO v_existing FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=v_id FOR UPDATE; IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat yang akan diperbarui tidak ditemukan.'; END IF; END IF;
  v_logo_id:=''; v_logo_name:=''; v_logo_mime:='';
  IF v_id<>'' THEN
    v_logo_id:=coalesce(v_existing."logoFileId",''); v_logo_name:=coalesce(v_existing."logoFileName",''); v_logo_mime:=coalesce(v_existing."logoMimeType",'');
  END IF;
  IF coalesce(p_file->>'fileId','')<>'' THEN
    v_logo_id:=p_file->>'fileId'; v_logo_name:=coalesce(p_file->>'fileName',''); v_logo_mime:=lower(coalesce(p_file->>'mimeType',''));
    IF v_logo_id !~ '^storage:letterheads/[A-Za-z0-9._/-]+$' OR v_logo_id ~ '\.\.' OR v_logo_mime NOT IN ('image/png','image/jpeg','image/webp','image/gif') THEN RAISE EXCEPTION 'Berkas logo tidak valid.'; END IF;
    IF NOT EXISTS (SELECT 1 FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=substr(v_logo_id,9)) THEN RAISE EXCEPTION 'Logo belum selesai terunggah.'; END IF;
  END IF;
  v_now:=now()::text;
  IF v_id='' THEN v_id:=gen_random_uuid()::text;
    INSERT INTO projectflow_import."TaskWorkReportLetterheads" ("id","name","companyName","subtitle","address","contact","logoFileId","logoFileName","logoMimeType","createdBy","createdAt","updatedAt")
    VALUES (v_id,v_name,v_company,trim(coalesce(p_data->>'subtitle','')),trim(coalesce(p_data->>'address','')),trim(coalesce(p_data->>'contact','')),v_logo_id,v_logo_name,v_logo_mime,v_user.legacy_user_id,v_now,v_now);
  ELSE
    UPDATE projectflow_import."TaskWorkReportLetterheads" SET "name"=v_name,"companyName"=v_company,"subtitle"=trim(coalesce(p_data->>'subtitle','')),"address"=trim(coalesce(p_data->>'address','')),"contact"=trim(coalesce(p_data->>'contact','')),"logoFileId"=v_logo_id,"logoFileName"=v_logo_name,"logoMimeType"=v_logo_mime,"updatedAt"=v_now WHERE "id"=v_id;
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES (gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN p_data->>'id' IS NULL OR p_data->>'id'='' THEN 'create' ELSE 'update' END,'task_work_report_letterhead',v_id,'Mengatur kop laporan '||v_name,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Kop surat berhasil disimpan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_get_task_work_report_logo(p_letterhead_id text,p_report_id text DEFAULT '')
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_report record; v_letterhead record; v_snapshot jsonb; v_file_id text; v_file_name text; v_mime text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'reports') THEN RAISE EXCEPTION 'Sesi tidak valid atau menu laporan belum aktif.' USING ERRCODE='42501'; END IF;
  IF coalesce(p_report_id,'')<>'' THEN
    SELECT r.* INTO v_report FROM projectflow_import."TaskWorkReports" r LEFT JOIN projectflow_import."Tasks" t ON t."id"=r."taskId"
    WHERE r."id"=p_report_id AND (r."reporterId"=v_user.legacy_user_id OR (t."id" IS NOT NULL AND public.projectflow_task_visible_to_user(v_user,t."id")));
    IF NOT FOUND THEN RAISE EXCEPTION 'Laporan tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    v_snapshot:=public.projectflow_work_report_safe_jsonb(v_report."letterheadSnapshot",'null'::jsonb);
    IF v_snapshot='null'::jsonb OR v_snapshot->>'id' IS DISTINCT FROM p_letterhead_id THEN RAISE EXCEPTION 'Logo tidak cocok dengan kop laporan ini.' USING ERRCODE='42501'; END IF;
    v_file_id:=coalesce(v_snapshot->>'logoFileId',''); v_file_name:=coalesce(v_snapshot->>'logoFileName',''); v_mime:=coalesce(v_snapshot->>'logoMimeType','');
  ELSE
    SELECT l.* INTO v_letterhead FROM projectflow_import."TaskWorkReportLetterheads" l WHERE l."id"=p_letterhead_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kop surat tidak ditemukan.'; END IF;
    v_file_id:=coalesce(v_letterhead."logoFileId",''); v_file_name:=coalesce(v_letterhead."logoFileName",''); v_mime:=coalesce(v_letterhead."logoMimeType",'');
  END IF;
  RETURN jsonb_build_object('letterheadId',p_letterhead_id,'fileId',v_file_id,'fileName',v_file_name,'mimeType',v_mime);
END;
$$;

-- Mempertahankan akses ke bukti lama yang masih menunjuk ke Google Drive,
-- selain bukti baru yang sudah tersimpan di projectflow-evidence.
CREATE OR REPLACE FUNCTION public.projectflow_get_task_progress_evidence(p_task_id text,p_file_id text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_file jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'my-tasks') OR public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'projects'))
    OR NOT public.projectflow_task_visible_to_user(v_user,p_task_id) THEN
    RAISE EXCEPTION 'Task tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501';
  END IF;
  SELECT to_jsonb(e)||jsonb_build_object('targetType',u."targetType",'targetId',u."targetId") INTO v_file
  FROM projectflow_import."TaskProgressEvidence" e JOIN projectflow_import."TaskProgressUpdates" u ON u."id"=e."updateId"
  WHERE u."taskId"=p_task_id AND e."fileId"=p_file_id AND lower(coalesce(e."mimeType",'')) LIKE 'image/%'
    AND (u."targetType"='task' OR (u."targetType"='subtask' AND public.projectflow_subtask_visible_to_user(v_user,u."targetId")))
  LIMIT 1;
  IF FOUND THEN RETURN v_file; END IF;

  SELECT jsonb_build_object('fileId',p_file_id,'fileName',coalesce(nullif(t."evidenceFileName",''),nullif(t."approvalEvidenceFileName",''),'Bukti pekerjaan'),
    'mimeType',coalesce(nullif(t."evidenceMimeType",''),t."approvalEvidenceMimeType",''),
    'fileUrl',coalesce(nullif(t."evidenceFileUrl",''),nullif(t."evidenceUrl",''),nullif(t."approvalEvidenceFileUrl",''),nullif(t."approvalEvidenceUrl",''),'https://drive.google.com/uc?export=view&id='||p_file_id),
    'previewUrl',coalesce(nullif(t."evidencePreviewUrl",''),t."approvalEvidencePreviewUrl",'')) INTO v_file
  FROM projectflow_import."Tasks" t
  WHERE t."id"=p_task_id AND p_file_id IN (t."evidenceFileId",t."approvalEvidenceFileId")
    AND public.projectflow_task_visible_to_user(v_user,t."id");
  IF FOUND THEN RETURN v_file; END IF;

  SELECT jsonb_build_object('fileId',p_file_id,'fileName',coalesce(nullif(s."evidenceFileName",''),'Bukti pekerjaan'),
    'mimeType',coalesce(s."evidenceMimeType",''),
    'fileUrl',coalesce(nullif(s."evidenceUrl",''),'https://drive.google.com/uc?export=view&id='||p_file_id),
    'previewUrl',coalesce(s."evidencePreviewUrl",'')) INTO v_file
  FROM projectflow_import."Subtasks" s
  WHERE s."taskId"=p_task_id AND p_file_id=s."evidenceFileId"
    AND public.projectflow_subtask_visible_to_user(v_user,s."id");
  IF FOUND THEN RETURN v_file; END IF;
  RAISE EXCEPTION 'Foto tidak terhubung ke pekerjaan yang dapat Anda lihat.' USING ERRCODE='42501';
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_work_report_safe_jsonb(text,jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_work_report_template_snapshot(jsonb) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_work_report_completion_evidence(text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_snapshot(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_task_work_report_logo(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_task_work_report_logo(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_data(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report_template(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_task_work_report_letterhead(jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_work_report_logo(text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_task_work_report_logo(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_task_work_report_logo(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_work_report_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report_template(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_task_work_report_letterhead(jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_work_report_logo(text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_task_progress_evidence(text,text) TO authenticated;

DROP POLICY IF EXISTS projectflow_work_report_logo_insert ON storage.objects;
CREATE POLICY projectflow_work_report_logo_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_task_work_report_logo(name));
DROP POLICY IF EXISTS projectflow_work_report_logo_read ON storage.objects;
CREATE POLICY projectflow_work_report_logo_read ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_task_work_report_logo(name));
DROP POLICY IF EXISTS projectflow_work_report_logo_delete ON storage.objects;
CREATE POLICY projectflow_work_report_logo_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_task_work_report_logo(name));

NOTIFY pgrst,'reload schema';
COMMIT;
