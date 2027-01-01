-- API pendukung UI lama ProjectFlow: Activity, Issues, Documents, R&D,
-- pengaturan role, dan payload Project Monitor.
-- Jalankan setelah 17_workflow_admin_actions_api.sql.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_get_supporting_module_data(p_options jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_module text := coalesce(p_options->>'module','');
  v_bootstrap boolean := coalesce((p_options->>'bootstrap')::boolean,false);
  v_full_load boolean := coalesce(v_module,'')='' AND NOT coalesce((p_options->>'bootstrap')::boolean,false);
  v_portfolio boolean;
  v_payload jsonb := '{}'::jsonb;
  v_rows jsonb;
  v_now_day text := to_char(now() AT TIME ZONE 'Asia/Jakarta','YYYY-MM-DD');
  v_now_time text := to_char(now() AT TIME ZONE 'Asia/Jakarta','HH24:MI');
  v_limit integer;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Akun tidak aktif atau sesi tidak terhubung.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_portfolio:=v_roles && ARRAY['admin','director','project_manager'];

  IF v_module<>'' AND v_module=ANY(ARRAY['activity','issues','documents','rnd','role-settings','monitoring'])
     AND NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,v_module) THEN
    RAISE EXCEPTION 'Menu ini belum diaktifkan untuk role Anda.' USING ERRCODE='42501';
  END IF;

  -- Audit/activity: role portofolio melihat semua, role lain hanya catatannya sendiri.
  IF (v_module='activity' OR ((v_full_load OR v_bootstrap) AND public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'activity'))) THEN
    v_limit:=CASE WHEN v_bootstrap THEN 10 ELSE 2147483647 END;
    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',a."id",'userId',a."userId",'action',a."action",'entity',a."entity",
      'entityId',a."entityId",'details',a."details",'createdAt',a."createdAt",
      'userName',coalesce(u.full_name,'Sistem')
    ) ORDER BY a."createdAt" DESC,a."id" DESC),'[]'::jsonb)
    INTO v_rows
    FROM (
      SELECT * FROM projectflow_import."Activity" a
      WHERE v_portfolio OR a."userId"=v_user.legacy_user_id
      ORDER BY a."createdAt" DESC,a."id" DESC LIMIT v_limit
    ) a
    LEFT JOIN public.projectflow_app_users u ON u.legacy_user_id=a."userId";
    v_payload:=v_payload||jsonb_build_object('activities',v_rows);
  END IF;

  -- Project scope একই membership/PIC/project-owner aturan dengan Apps Script.
  IF v_module='issues' OR v_module='documents' OR v_module='monitoring' OR v_full_load THEN
    IF v_module='issues' OR v_full_load THEN
      IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN
        SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i."createdAt" DESC,i."id"),'[]'::jsonb)
        INTO v_rows FROM projectflow_import."Issues" i
        WHERE EXISTS (
          SELECT 1 FROM projectflow_import."Projects" p
          WHERE p."id"=i."projectId" AND (
            v_portfolio OR 'supervisor'=ANY(v_roles)
            OR lower(coalesce(p."manager",''))=lower(v_user.username)
            OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
            OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
            OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
            OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
          )
        );
        v_payload:=v_payload||jsonb_build_object(CASE WHEN v_module='monitoring' THEN 'monitoringIssues' ELSE 'issues' END,v_rows);
      END IF;
    END IF;
    IF v_module='documents' OR v_full_load THEN
      IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN
        SELECT coalesce(jsonb_agg(to_jsonb(d) ORDER BY d."createdAt" DESC,d."id"),'[]'::jsonb)
        INTO v_rows FROM projectflow_import."Documents" d
        WHERE EXISTS (
          SELECT 1 FROM projectflow_import."Projects" p
          WHERE p."id"=d."projectId" AND (
            v_portfolio OR 'supervisor'=ANY(v_roles)
            OR lower(coalesce(p."manager",''))=lower(v_user.username)
            OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
            OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
            OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
            OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
          )
        );
        v_payload:=v_payload||jsonb_build_object('documents',v_rows);
      END IF;
    END IF;
  END IF;

  IF v_module='rnd' OR v_full_load THEN
    IF public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'rnd') THEN
      SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r."createdAt" DESC,r."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."RnDIntake" r;
      v_payload:=v_payload||jsonb_build_object('rndIntake',v_rows);
    END IF;
  END IF;

  IF v_module='role-settings' AND v_roles && ARRAY['admin','project_manager'] THEN
    SELECT coalesce(jsonb_agg(jsonb_build_object('role',r."role",'module',r."module",
      'enabled',lower(trim(r."enabled"))='true','updatedBy',r."updatedBy",'updatedAt',r."updatedAt")
      ORDER BY r."role",r."module"),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."RoleMenuPermissions" r
    WHERE r."role"=ANY(ARRAY['project_manager','supervisor','coordinator','technician','rnd','warehouse']);
    v_payload:=v_payload||jsonb_build_object('configurableRoles',to_jsonb(ARRAY['project_manager','supervisor','coordinator','technician','rnd','warehouse']::text[]),
      'roleMenuSettings',v_rows);
  END IF;

  IF v_module='monitoring' THEN
      SELECT coalesce(jsonb_agg(to_jsonb(i) ORDER BY i."createdAt" DESC,i."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."Issues" i
      WHERE EXISTS (
        SELECT 1 FROM projectflow_import."Projects" p WHERE p."id"=i."projectId" AND (
          v_portfolio OR 'supervisor'=ANY(v_roles) OR lower(coalesce(p."manager",''))=lower(v_user.username)
          OR lower(coalesce(p."supervisor",''))=lower(v_user.username)
          OR lower(v_user.username)=ANY(public.projectflow_project_member_list(p."members"))
          OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=p."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
          OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=p."id" AND lower(s."assignedTo")=lower(v_user.username))
        )
      );
      v_payload:=v_payload||jsonb_build_object('monitoringIssues',v_rows);

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',s."id",'taskId',s."taskId",'text',coalesce(nullif(s."text",''),'Subtask'),
      'parentSubtaskId',coalesce(s."parentSubtaskId",''),'assignedTo',coalesce(s."assignedTo",''),
      'startDate',coalesce(s."startDate",''),'dueDate',coalesce(s."dueDate",''),
      'progress',CASE WHEN lower(s."isCompleted")='true' THEN 100 WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,s."progress"::numeric) ELSE 0 END,
      'isCompleted',lower(s."isCompleted")='true','weight',CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END
    ) ORDER BY s."taskId",nullif(s."dueDate",''),s."id"),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."Subtasks" s
    JOIN projectflow_import."Tasks" t ON t."id"=s."taskId"
    WHERE (v_portfolio OR NOT EXISTS (
      SELECT 1 FROM public.projectflow_app_users parent_manager
      WHERE lower(parent_manager.username)=lower(trim(t."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(parent_manager.role,parent_manager.additional_roles))
    )) AND (v_portfolio OR NOT EXISTS (
      SELECT 1 FROM public.projectflow_app_users subtask_manager
      WHERE lower(subtask_manager.username)=lower(trim(s."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(subtask_manager.role,subtask_manager.additional_roles))
    ));
    v_payload:=v_payload||jsonb_build_object('monitoringSubtasks',v_rows);

    IF v_portfolio THEN
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'projectId',m."projectId",'itemName',coalesce(m."itemName",''),'itemType',coalesce(m."itemType",''),
        'quantity',CASE WHEN m."quantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."quantity"::numeric ELSE 0 END,
        'unit',coalesce(nullif(m."unit",''),'unit'),'status',coalesce(m."status",''),'requiredDate',coalesce(m."requiredDate",''),
        'warehouseAvailableQuantity',CASE WHEN m."warehouseAvailableQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."warehouseAvailableQuantity"::numeric ELSE 0 END,
        'purchaseQuantity',CASE WHEN m."purchaseQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."purchaseQuantity"::numeric ELSE 0 END,
        'receivedQuantity',CASE WHEN m."receivedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."receivedQuantity"::numeric ELSE 0 END,
        'toolLoanStatus',coalesce(m."toolLoanStatus",''),'toolIssuedQuantity',CASE WHEN m."toolIssuedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."toolIssuedQuantity"::numeric ELSE 0 END,
        'toolReturnedQuantity',CASE WHEN m."toolReturnedQuantity" ~ '^-?[0-9]+([.][0-9]+)?$' THEN m."toolReturnedQuantity"::numeric ELSE 0 END
      ) ORDER BY m."requiredDate",m."id"),'[]'::jsonb)
      INTO v_rows FROM projectflow_import."Materials" m
      WHERE EXISTS(SELECT 1 FROM projectflow_import."Projects" p WHERE p."id"=m."projectId")
        AND (lower(coalesce(m."status",''))=ANY(ARRAY['warehouse-review','requested','coordinator-review','supervisor-review','purchase-request','purchase-order','partially-received','purchase-needed','purchase-verification','purchase-approved','ready-for-handover'])
          OR (m."itemType"='tool' AND lower(coalesce(m."toolLoanStatus",'')) IN ('loaned','partially-returned')));
      v_payload:=v_payload||jsonb_build_object('monitoringMaterials',v_rows);
    ELSE
      v_payload:=v_payload||jsonb_build_object('monitoringMaterials','[]'::jsonb);
    END IF;

    SELECT coalesce(jsonb_agg(jsonb_build_object(
      'id',j."id",'jobOrderNo',coalesce(j."jobOrderNo",''),'title',coalesce(nullif(j."title",''),'Job Order'),
      'description',coalesce(j."description",''),'scheduledDate',coalesce(j."scheduledDate",''),
      'finishDate',coalesce(nullif(j."finishDate",''),j."scheduledDate",''),'startTime',coalesce(j."startTime",''),
      'targetTime',coalesce(j."targetTime",''),'priority',coalesce(nullif(j."priority",''),'medium'),
      'assignee',coalesce(pic.full_name,j."assignedTo",'—'),'issuer',coalesce(issuer.full_name,j."issuedBy",'—'),
      'status',coalesce(nullif(j."status",''),'assigned'),
      'progress',CASE WHEN j."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100,j."progress"::numeric) ELSE 0 END
    ) ORDER BY CASE lower(j."priority") WHEN 'high' THEN 0 WHEN 'medium' THEN 1 WHEN 'normal' THEN 1 WHEN 'low' THEN 2 ELSE 3 END,
       coalesce(nullif(j."finishDate",''),j."scheduledDate",'9999-12-31'),coalesce(nullif(j."targetTime",''),'99:99'),coalesce(pic.full_name,j."assignedTo",'')),'[]'::jsonb)
    INTO v_rows FROM projectflow_import."JobOrders" j
    LEFT JOIN public.projectflow_app_users pic ON lower(pic.username)=lower(trim(j."assignedTo"))
    LEFT JOIN public.projectflow_app_users issuer ON lower(issuer.username)=lower(trim(j."issuedBy"))
    WHERE (v_portfolio OR NOT EXISTS(
      SELECT 1 FROM public.projectflow_app_users m WHERE lower(m.username)=lower(trim(j."assignedTo"))
        AND 'project_manager'=ANY(public.projectflow_role_list(m.role,m.additional_roles))
    )) AND (
      CASE WHEN lower(regexp_replace(trim(coalesce(j."status",'')),'[[:space:]_]+','-','g'))='done'
        THEN left(coalesce(j."scheduledDate",''),10)=v_now_day
          OR to_char(projectflow_import.monitor_waktu_wib(coalesce(nullif(j."approvedAt",''),j."updatedAt")),'YYYY-MM-DD')=v_now_day
        WHEN lower(regexp_replace(trim(coalesce(j."status",'')),'[[:space:]_]+','-','g')) IN ('in-progress','revision','awaiting-job-approval')
          OR CASE WHEN j."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN j."progress"::numeric>0 ELSE false END THEN true
        WHEN coalesce(left(j."scheduledDate",10),'')='' OR left(j."scheduledDate",10)<v_now_day THEN true
        WHEN left(j."scheduledDate",10)>v_now_day THEN false
        WHEN coalesce(j."startTime",'') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN true
        ELSE j."startTime"<=v_now_time END
    );
    v_payload:=v_payload||jsonb_build_object('monitoringJobOrdersToday',v_rows);
  END IF;
  RETURN v_payload;
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_create_workflow_record(p_module text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_id text:=gen_random_uuid()::text; v_now text:=now()::text;
  v_project projectflow_import."Projects"%ROWTYPE; v_type text; v_title text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF p_module='rnd' THEN
    IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'rnd') THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat ide R&D.' USING ERRCODE='42501'; END IF;
    v_title:=left(trim(coalesce(p_data->>'title','')),200);
    IF v_title='' THEN RAISE EXCEPTION 'Judul ide R&D wajib diisi.'; END IF;
    INSERT INTO projectflow_import."RnDIntake" ("id","title","problemStatement","benefit","effortEstimate","priority","owner","status","decision","decisionBy","decisionAt","decisionComment","createdBy","createdAt","updatedAt")
    VALUES(v_id,v_title,left(coalesce(p_data->>'problemStatement',''),4000),left(coalesce(p_data->>'benefit',''),4000),left(coalesce(p_data->>'effortEstimate',''),500),coalesce(nullif(p_data->>'priority',''),'medium'),coalesce(nullif(p_data->>'owner',''),v_user.username),'submitted','pending','','','',v_user.legacy_user_id,v_now,v_now);
    INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','rnd',v_id,'Membuat catatan: '||v_title,v_now);
    RETURN jsonb_build_object('success',true,'id',v_id,'message','Catatan berhasil dibuat.');
  ELSIF p_module='issues' THEN
    IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat issue/risiko.' USING ERRCODE='42501'; END IF;
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_data->>'projectId';
    IF NOT FOUND OR NOT (
      v_roles && ARRAY['admin','director','project_manager'] OR
      lower(coalesce(v_project."manager",''))=lower(v_user.username) OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username) OR
      lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members")) OR
      EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username))) OR
      EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project."id" AND lower(s."assignedTo")=lower(v_user.username))
    ) THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    v_title:=left(trim(coalesce(p_data->>'title','')),200);
    IF v_title='' OR coalesce(p_data->>'owner','')='' OR coalesce(p_data->>'dueDate','')='' THEN RAISE EXCEPTION 'Issue/risiko wajib memiliki judul, PIC, dan target penyelesaian.'; END IF;
    v_type:=CASE WHEN p_data->>'recordType'='risk' THEN 'risk' ELSE 'issue' END;
    INSERT INTO projectflow_import."Issues" ("id","projectId","recordType","title","description","impact","probability","owner","dueDate","status","mitigation","createdBy","updatedBy","createdAt","updatedAt")
    VALUES(v_id,v_project."id",v_type,v_title,left(coalesce(p_data->>'description',''),4000),coalesce(nullif(p_data->>'impact',''),'medium'),coalesce(nullif(p_data->>'probability',''),'medium'),coalesce(nullif(p_data->>'owner',''),v_user.username),p_data->>'dueDate','open',left(coalesce(p_data->>'mitigation',''),4000),v_user.legacy_user_id,v_user.legacy_user_id,v_now,v_now);
    INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'create','issues',v_id,'Membuat catatan: '||v_title,v_now);
    RETURN jsonb_build_object('success',true,'id',v_id,'message','Catatan berhasil dibuat.');
  END IF;
  RAISE EXCEPTION 'Modul belum dipindahkan ke API Supabase.';
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_update_workflow_record(p_module text,p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_record projectflow_import."Issues"%ROWTYPE;
  v_project projectflow_import."Projects"%ROWTYPE; v_now text:=now()::text; v_patch_status text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF p_module<>'issues' OR NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator','technician','rnd']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'issues') THEN RAISE EXCEPTION 'Perubahan pada modul ini tidak tersedia.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_record FROM projectflow_import."Issues" WHERE "id"=p_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Catatan tidak ditemukan.'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_record."projectId";
  IF NOT FOUND OR NOT (
    v_roles && ARRAY['admin','director','project_manager'] OR lower(coalesce(v_project."manager",''))=lower(v_user.username) OR
    lower(coalesce(v_project."supervisor",''))=lower(v_user.username) OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members")) OR
    EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project."id" AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username))) OR
    EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project."id" AND lower(s."assignedTo")=lower(v_user.username))
  ) THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
  IF (v_roles && ARRAY['technician','rnd']) AND NOT (v_roles && ARRAY['admin','director','project_manager','supervisor','coordinator']) AND v_record."owner"<>v_user.username THEN RAISE EXCEPTION 'Teknisi/R&D hanya dapat memperbarui issue yang menjadi tanggung jawabnya.' USING ERRCODE='42501'; END IF;
  v_patch_status:=coalesce(p_data->>'status',v_record."status");
  IF p_data ? 'status' AND v_patch_status NOT IN ('open','in-progress','blocked','resolved','closed') THEN RAISE EXCEPTION 'Status issue tidak valid.'; END IF;
  IF v_patch_status='closed' AND trim(coalesce(p_data->>'mitigation',v_record."mitigation",''))='' THEN RAISE EXCEPTION 'Catat tindakan penyelesaian sebelum menutup issue.'; END IF;
  UPDATE projectflow_import."Issues" SET
    "recordType"=coalesce(p_data->>'recordType',"recordType"),"title"=left(coalesce(p_data->>'title',"title"),200),
    "description"=left(coalesce(p_data->>'description',"description"),4000),"status"=v_patch_status,
    "owner"=coalesce(p_data->>'owner',"owner"),"dueDate"=coalesce(p_data->>'dueDate',"dueDate"),
    "mitigation"=left(coalesce(p_data->>'mitigation',"mitigation"),4000),"impact"=coalesce(p_data->>'impact',"impact"),
    "probability"=coalesce(p_data->>'probability',"probability"),"updatedBy"=v_user.legacy_user_id,"updatedAt"=v_now
  WHERE "id"=p_id;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,'update','issues',p_id,'Memperbarui catatan',v_now);
  RETURN jsonb_build_object('success',true,'message','Catatan berhasil diperbarui.');
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_project_document(p_path text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project_id text; v_project projectflow_import."Projects"%ROWTYPE;
BEGIN
  IF p_path !~ '^project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR p_path ~ '\.\.' THEN RETURN false; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator'])
     OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RETURN false; END IF;
  v_project_id:=split_part(p_path,'/',2);
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_project_id;
  IF NOT FOUND THEN RETURN false; END IF;
  RETURN v_roles && ARRAY['admin','director','project_manager']
    OR lower(coalesce(v_project."manager",''))=lower(v_user.username)
    OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username)
    OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members"))
    OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project_id AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
    OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project_id AND lower(s."assignedTo")=lower(v_user.username));
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_read_project_document(p_path text)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project_id text; v_project projectflow_import."Projects"%ROWTYPE;
BEGIN
  IF p_path !~ '^project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR p_path ~ '\.\.' THEN RETURN false; END IF;
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_project_id:=split_part(p_path,'/',2);
  SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_project_id;
  IF NOT FOUND THEN RETURN false; END IF;
  RETURN v_roles && ARRAY['admin','director','project_manager','supervisor']
    OR lower(coalesce(v_project."manager",''))=lower(v_user.username)
    OR lower(coalesce(v_project."supervisor",''))=lower(v_user.username)
    OR lower(v_user.username)=ANY(public.projectflow_project_member_list(v_project."members"))
    OR EXISTS(SELECT 1 FROM projectflow_import."Tasks" t WHERE t."projectId"=v_project_id AND (lower(t."assignedTo")=lower(v_user.username) OR lower(t."coordinator")=lower(v_user.username)))
    OR EXISTS(SELECT 1 FROM projectflow_import."Subtasks" s JOIN projectflow_import."Tasks" t ON t."id"=s."taskId" WHERE t."projectId"=v_project_id AND lower(s."assignedTo")=lower(v_user.username));
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_save_workflow_document(p_id text,p_data jsonb,p_file jsonb DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project projectflow_import."Projects"%ROWTYPE;
  v_existing projectflow_import."Documents"%ROWTYPE; v_owner public.projectflow_app_users%ROWTYPE;
  v_id text:=coalesce(nullif(p_id,''),gen_random_uuid()::text); v_now text:=now()::text;
  v_category text:=coalesce(nullif(p_data->>'category',''),'technical'); v_status text:=coalesce(nullif(p_data->>'status',''),'draft');
  v_title text:=left(trim(coalesce(p_data->>'title','')),200); v_revision text:=left(trim(coalesce(p_data->>'revision','')),80);
  v_file_id text; v_file_name text; v_mime text; v_path text; v_size numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'documents') THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengelola dokumen.' USING ERRCODE='42501'; END IF;
  IF v_title='' OR v_revision='' THEN RAISE EXCEPTION 'Nama dokumen dan revisi wajib diisi.'; END IF;
  IF v_category NOT IN ('contract','technical','testing','handover','sop') THEN RAISE EXCEPTION 'Kategori dokumen tidak valid.'; END IF;
  IF v_status NOT IN ('draft','review','approved','obsolete') THEN RAISE EXCEPTION 'Status dokumen tidak valid.'; END IF;
  SELECT * INTO v_owner FROM public.projectflow_app_users WHERE lower(username)=lower(trim(coalesce(p_data->>'owner',''))) AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Pemilik dokumen harus pengguna aktif.'; END IF;

  IF coalesce(p_id,'')<>'' THEN
    SELECT * INTO v_existing FROM projectflow_import."Documents" WHERE "id"=p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Dokumen tidak ditemukan.'; END IF;
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=v_existing."projectId";
    IF NOT FOUND OR NOT public.projectflow_can_manage_project_document('project-documents/'||v_existing."projectId"||'/placeholder') THEN RAISE EXCEPTION 'Proyek dokumen tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    IF coalesce(p_data->>'projectId',v_existing."projectId")<>v_existing."projectId" THEN RAISE EXCEPTION 'Proyek dokumen tidak dapat dipindahkan.'; END IF;
  ELSE
    SELECT * INTO v_project FROM projectflow_import."Projects" WHERE "id"=p_data->>'projectId';
    IF NOT FOUND OR NOT public.projectflow_can_manage_project_document('project-documents/'||coalesce(v_project."id",'')||'/placeholder') THEN RAISE EXCEPTION 'Proyek tidak ditemukan atau Anda tidak memiliki akses.' USING ERRCODE='42501'; END IF;
    IF p_file IS NULL THEN RAISE EXCEPTION 'Unggah file atau ambil foto untuk membuat dokumen.'; END IF;
  END IF;

  IF p_file IS NOT NULL THEN
    v_file_id:=coalesce(p_file->>'fileId',''); v_file_name:=left(coalesce(p_file->>'fileName',p_file->>'name',''),180);
    v_mime:=lower(split_part(coalesce(p_file->>'mimeType','application/octet-stream'),';',1));
    IF v_file_id !~ '^storage:project-documents/[A-Za-z0-9._-]{1,120}/[A-Za-z0-9._-]{1,150}$' OR v_file_id ~ '\.\.' THEN RAISE EXCEPTION 'File dokumen tidak valid.'; END IF;
    v_path:=substr(v_file_id,9);
    IF split_part(v_path,'/',2)<>v_project."id" OR NOT public.projectflow_can_manage_project_document(v_path) THEN RAISE EXCEPTION 'Akses unggah dokumen ditolak.' USING ERRCODE='42501'; END IF;
    IF v_mime NOT IN ('application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document','application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet','application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation','text/plain','text/csv') AND v_mime NOT LIKE 'image/%' THEN RAISE EXCEPTION 'Format file tidak didukung.'; END IF;
    SELECT CASE WHEN o.metadata->>'size' ~ '^[0-9]+$' THEN (o.metadata->>'size')::numeric ELSE 0 END INTO v_size FROM storage.objects o WHERE o.bucket_id='projectflow-evidence' AND o.name=v_path;
    IF NOT FOUND OR coalesce(v_size,0)<=0 OR v_size>10485760 THEN RAISE EXCEPTION 'File belum terunggah atau ukuran melebihi 10 MB.'; END IF;
  END IF;

  IF coalesce(p_id,'')<>'' THEN
    UPDATE projectflow_import."Documents" SET "category"=v_category,"title"=v_title,"revision"=v_revision,"owner"=v_owner.username,"status"=v_status,"updatedBy"=v_user.legacy_user_id,"updatedAt"=v_now,
      "fileId"=CASE WHEN p_file IS NULL THEN "fileId" ELSE v_file_id END,
      "fileName"=CASE WHEN p_file IS NULL THEN "fileName" ELSE v_file_name END,
      "mimeType"=CASE WHEN p_file IS NULL THEN "mimeType" ELSE v_mime END,
      "fileUrl"=CASE WHEN p_file IS NULL THEN "fileUrl" ELSE '' END
    WHERE "id"=p_id;
  ELSE
    INSERT INTO projectflow_import."Documents" ("id","projectId","category","title","revision","fileId","fileName","mimeType","fileUrl","owner","status","createdBy","updatedBy","updatedAt","createdAt")
    VALUES(v_id,v_project."id",v_category,v_title,v_revision,v_file_id,v_file_name,v_mime,'',v_owner.username,v_status,v_user.legacy_user_id,v_user.legacy_user_id,v_now,v_now);
  END IF;
  INSERT INTO projectflow_import."Activity" ("id","userId","action","entity","entityId","details","createdAt") VALUES(gen_random_uuid()::text,v_user.legacy_user_id,CASE WHEN coalesce(p_id,'')='' THEN 'create' ELSE 'update' END,'documents',v_id,CASE WHEN coalesce(p_id,'')='' THEN 'Mengunggah dokumen proyek' ELSE 'Memperbarui dokumen proyek' END,v_now);
  RETURN jsonb_build_object('success',true,'id',v_id,'message','Dokumen berhasil disimpan.');
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_get_backup_data()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_result jsonb;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT ('admin'=ANY(v_roles)) THEN RAISE EXCEPTION 'Hanya Administrator yang dapat membuat backup.' USING ERRCODE='42501'; END IF;
  SELECT jsonb_build_object(
    'users',coalesce((SELECT jsonb_agg(jsonb_build_object(
      'id',u.legacy_user_id,'username',u.username,'fullName',u.full_name,'email',coalesce(u.email,''),
      'role',u.role,'avatar',u.avatar,'department',u.department,'position',u.position,'phone',u.phone,
      'status',u.status,'createdAt',u.imported_at::text,'additionalRoles',u.additional_roles
    ) ORDER BY u.username) FROM public.projectflow_app_users u),'[]'::jsonb),
    'projects',coalesce((SELECT jsonb_agg(to_jsonb(p) ORDER BY p."name") FROM projectflow_import."Projects" p),'[]'::jsonb),
    'tasks',coalesce((SELECT jsonb_agg(to_jsonb(t) ORDER BY t."projectId",t."title") FROM projectflow_import."Tasks" t),'[]'::jsonb),
    'subtasks',coalesce((SELECT jsonb_agg(to_jsonb(s) ORDER BY s."taskId",s."parentSubtaskId",s."text") FROM projectflow_import."Subtasks" s),'[]'::jsonb),
    'taskProgressUpdates',coalesce((SELECT jsonb_agg(to_jsonb(u) ORDER BY u."createdAt") FROM projectflow_import."TaskProgressUpdates" u),'[]'::jsonb),
    'taskProgressEvidence',coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY e."createdAt") FROM projectflow_import."TaskProgressEvidence" e),'[]'::jsonb),
    'taskProgressReviews',coalesce((SELECT jsonb_agg(to_jsonb(r) ORDER BY r."createdAt") FROM projectflow_import."TaskProgressReviews" r),'[]'::jsonb),
    'taskWorkReports',coalesce((SELECT jsonb_agg(to_jsonb(w) ORDER BY w."createdAt") FROM projectflow_import."TaskWorkReports" w),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.projectflow_can_manage_user_accounts(p_admin_only boolean DEFAULT false)
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_is_admin boolean;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RETURN false; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  v_is_admin:='admin'=ANY(v_roles);
  IF p_admin_only THEN RETURN v_is_admin AND public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'users'); END IF;
  IF v_is_admin THEN RETURN public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'users'); END IF;
  IF 'project_manager'=ANY(v_roles) THEN RETURN public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'team'); END IF;
  RETURN false;
END;
$function$;

DROP POLICY IF EXISTS projectflow_project_documents_insert ON storage.objects;
CREATE POLICY projectflow_project_documents_insert ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_project_document(name));
DROP POLICY IF EXISTS projectflow_project_documents_select ON storage.objects;
CREATE POLICY projectflow_project_documents_select ON storage.objects FOR SELECT TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_read_project_document(name));
DROP POLICY IF EXISTS projectflow_project_documents_delete ON storage.objects;
CREATE POLICY projectflow_project_documents_delete ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id='projectflow-evidence' AND public.projectflow_can_manage_project_document(name));

REVOKE ALL ON FUNCTION public.projectflow_get_supporting_module_data(jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_create_workflow_record(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_update_workflow_record(text,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_project_document(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_read_project_document(text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_save_workflow_document(text,jsonb,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_get_backup_data() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.projectflow_can_manage_user_accounts(boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_get_supporting_module_data(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_workflow_record(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_workflow_record(text,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_project_document(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_read_project_document(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_save_workflow_document(text,jsonb,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_get_backup_data() TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_can_manage_user_accounts(boolean) TO authenticated;
NOTIFY pgrst,'reload schema';
COMMIT;
