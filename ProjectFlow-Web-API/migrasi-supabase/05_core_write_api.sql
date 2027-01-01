-- Operasi tulis inti ProjectFlow. Jalankan sesudah 03_auth_profiles.sql dan 04_core_read_api.sql.
-- Fungsi menerima sesi Supabase pengguna; tabel impor tetap tidak dapat ditulis langsung oleh browser.
BEGIN;

CREATE OR REPLACE FUNCTION public.projectflow_project_member_list(p_members text)
RETURNS text[] LANGUAGE plpgsql IMMUTABLE SET search_path = '' AS $$
DECLARE v_json jsonb;
BEGIN
  v_json := coalesce(nullif(trim(p_members), ''), '[]')::jsonb;
  IF jsonb_typeof(v_json) = 'array' THEN
    RETURN ARRAY(SELECT jsonb_array_elements_text(v_json));
  END IF;
  RETURN ARRAY[]::text[];
EXCEPTION WHEN others THEN
  RETURN ARRAY[]::text[];
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_project(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_manager public.projectflow_app_users%ROWTYPE;
  v_supervisor public.projectflow_app_users%ROWTYPE; v_members text[]; v_id text; v_project jsonb;
  v_start text; v_end text; v_priority text; v_color text; v_budget numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'Hanya Admin atau Project Manager yang dapat membuat proyek.' USING ERRCODE='42501'; END IF;
  IF trim(coalesce(p_data->>'name',''))='' OR length(trim(p_data->>'name'))>200 THEN RAISE EXCEPTION 'Nama proyek wajib diisi (maksimal 200 karakter).'; END IF;
  v_start:=p_data->>'startDate'; v_end:=p_data->>'endDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_end,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_end::date<v_start::date THEN RAISE EXCEPTION 'Rentang tanggal proyek tidak valid.'; END IF;
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium');
  IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas proyek tidak valid.'; END IF;
  v_color:=coalesce(nullif(p_data->>'color',''),'#4361ee');
  IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna proyek tidak valid.'; END IF;
  BEGIN v_budget:=coalesce(nullif(p_data->>'requestedBudget','')::numeric,0); EXCEPTION WHEN others THEN RAISE EXCEPTION 'Estimasi anggaran tidak valid.'; END;
  IF v_budget<0 THEN RAISE EXCEPTION 'Estimasi anggaran tidak boleh negatif.'; END IF;
  SELECT * INTO v_manager FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(nullif(p_data->>'manager',''),v_user.username)) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_manager.role,v_manager.additional_roles) && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'PIC proyek harus Admin atau Project Manager aktif.'; END IF;
  SELECT * INTO v_supervisor FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'supervisor','')) AND status='active';
  IF NOT FOUND OR NOT ('supervisor'=ANY(public.projectflow_role_list(v_supervisor.role,v_supervisor.additional_roles))) THEN RAISE EXCEPTION 'Pilih Supervisor aktif.'; END IF;
  IF jsonb_typeof(p_data->'members')='array' THEN
    SELECT coalesce(array_agg(DISTINCT lower(value)),ARRAY[]::text[]) INTO v_members FROM jsonb_array_elements_text(p_data->'members') AS valueset(value);
  ELSE v_members:=ARRAY[lower(v_user.username)]; END IF;
  v_members:=ARRAY(SELECT DISTINCT m FROM unnest(v_members || ARRAY[lower(v_manager.username),lower(v_supervisor.username)]) m WHERE m<>'');
  IF EXISTS (SELECT 1 FROM unnest(v_members) m WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=m AND u.status='active')) THEN RAISE EXCEPTION 'Semua anggota proyek harus akun aktif.'; END IF;
  v_id:=gen_random_uuid()::text;
  INSERT INTO projectflow_import."Projects" ("id","name","description","startDate","endDate","status","priority","manager","members","progress","color","createdAt","customerName","contractNumber","clientPic","sponsor","supervisor","requestedBudget","requiredResources")
  VALUES (v_id,trim(p_data->>'name'),coalesce(p_data->>'description',''),v_start,v_end,'ready',v_priority,v_manager.username,to_jsonb(v_members)::text,'0',v_color,now()::text,coalesce(p_data->>'customerName',''),coalesce(p_data->>'contractNumber',''),coalesce(p_data->>'clientPic',''),coalesce(p_data->>'sponsor',''),v_supervisor.username,v_budget::text,coalesce(p_data->>'requiredResources',''));
  SELECT to_jsonb(p) INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_id;
  RETURN jsonb_build_object('success',true,'id',v_id,'project',v_project,'message','Proyek dibuat dan siap digunakan.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_project(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_manager public.projectflow_app_users%ROWTYPE; v_supervisor public.projectflow_app_users%ROWTYPE; v_members text[]; v_is_team_supervisor boolean; v_start text; v_end text; v_priority text; v_color text; v_budget numeric;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor']) THEN RAISE EXCEPTION 'Role ini tidak dapat mengubah proyek.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
  v_is_team_supervisor:='supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username AND NOT (v_roles && ARRAY['admin','project_manager']);
  IF 'supervisor'=ANY(v_roles) AND NOT (v_roles && ARRAY['admin','project_manager']) AND NOT v_is_team_supervisor THEN RAISE EXCEPTION 'Hanya Supervisor penanggung jawab proyek yang dapat mengatur proyek ini.' USING ERRCODE='42501'; END IF;
  IF v_is_team_supervisor AND (p_data - 'members' - 'sessionToken') <> '{}'::jsonb THEN RAISE EXCEPTION 'Supervisor hanya dapat memperbarui anggota tim proyek.'; END IF;
  v_start:=coalesce(p_data->>'startDate',v_project."startDate"); v_end:=coalesce(p_data->>'endDate',v_project."endDate");
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_end,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_end::date<v_start::date THEN RAISE EXCEPTION 'Rentang tanggal proyek tidak valid.'; END IF;
  v_priority:=coalesce(p_data->>'priority',v_project."priority"); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas proyek tidak valid.'; END IF;
  v_color:=coalesce(p_data->>'color',v_project."color"); IF v_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION 'Warna proyek tidak valid.'; END IF;
  IF p_data ? 'manager' THEN
    SELECT * INTO v_manager FROM public.projectflow_app_users WHERE lower(username)=lower(p_data->>'manager') AND status='active';
    IF NOT FOUND OR NOT (public.projectflow_role_list(v_manager.role,v_manager.additional_roles) && ARRAY['admin','project_manager']) THEN RAISE EXCEPTION 'PIC proyek harus Admin atau Project Manager aktif.'; END IF;
  END IF;
  IF p_data ? 'supervisor' THEN
    SELECT * INTO v_supervisor FROM public.projectflow_app_users WHERE lower(username)=lower(p_data->>'supervisor') AND status='active';
    IF NOT FOUND OR NOT ('supervisor'=ANY(public.projectflow_role_list(v_supervisor.role,v_supervisor.additional_roles))) THEN RAISE EXCEPTION 'Supervisor proyek harus pengguna aktif.'; END IF;
  END IF;
  IF p_data ? 'members' THEN
    IF jsonb_typeof(p_data->'members')<>'array' THEN RAISE EXCEPTION 'Daftar anggota proyek tidak valid.'; END IF;
    SELECT coalesce(array_agg(DISTINCT lower(value)),ARRAY[]::text[]) INTO v_members FROM jsonb_array_elements_text(p_data->'members') AS valueset(value);
    IF EXISTS (SELECT 1 FROM unnest(v_members) m WHERE NOT EXISTS (SELECT 1 FROM public.projectflow_app_users u WHERE lower(u.username)=m AND u.status='active')) THEN RAISE EXCEPTION 'Anggota proyek harus merupakan pengguna aktif.'; END IF;
    v_members:=ARRAY(SELECT DISTINCT m FROM unnest(v_members || ARRAY[lower(coalesce(p_data->>'manager',v_project."manager")),lower(coalesce(p_data->>'supervisor',v_project."supervisor"))]) m WHERE m<>'');
  END IF;
  IF p_data ? 'requestedBudget' THEN BEGIN v_budget:=coalesce(nullif(p_data->>'requestedBudget','')::numeric,0); EXCEPTION WHEN others THEN RAISE EXCEPTION 'Estimasi anggaran tidak valid.'; END; IF v_budget<0 THEN RAISE EXCEPTION 'Estimasi anggaran tidak boleh negatif.'; END IF; ELSE v_budget:=coalesce(nullif(v_project."requestedBudget",'')::numeric,0); END IF;
  UPDATE projectflow_import."Projects" SET
    "name"=CASE WHEN p_data ? 'name' THEN trim(p_data->>'name') ELSE v_project."name" END,
    "description"=CASE WHEN p_data ? 'description' THEN p_data->>'description' ELSE v_project."description" END,
    "startDate"=v_start,"endDate"=v_end,"priority"=v_priority,"color"=v_color,
    "manager"=CASE WHEN p_data ? 'manager' THEN v_manager.username ELSE v_project."manager" END,
    "supervisor"=CASE WHEN p_data ? 'supervisor' THEN v_supervisor.username ELSE v_project."supervisor" END,
    "members"=CASE WHEN p_data ? 'members' THEN to_jsonb(v_members)::text ELSE v_project."members" END,
    "customerName"=CASE WHEN p_data ? 'customerName' THEN p_data->>'customerName' ELSE v_project."customerName" END,
    "contractNumber"=CASE WHEN p_data ? 'contractNumber' THEN p_data->>'contractNumber' ELSE v_project."contractNumber" END,
    "clientPic"=CASE WHEN p_data ? 'clientPic' THEN p_data->>'clientPic' ELSE v_project."clientPic" END,
    "sponsor"=CASE WHEN p_data ? 'sponsor' THEN p_data->>'sponsor' ELSE v_project."sponsor" END,
    "requestedBudget"=CASE WHEN p_data ? 'requestedBudget' THEN v_budget::text ELSE v_project."requestedBudget" END,
    "requiredResources"=CASE WHEN p_data ? 'requiredResources' THEN p_data->>'requiredResources' ELSE v_project."requiredResources" END,
    "status"=CASE WHEN v_project."status"='pending-approval' THEN 'ready' ELSE v_project."status" END
  WHERE "id"=p_id;
  RETURN jsonb_build_object('success',true,'id',p_id,'message','Data proyek berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_create_task(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_project record; v_assignee public.projectflow_app_users%ROWTYPE; v_coordinator public.projectflow_app_users%ROWTYPE; v_task jsonb; v_id text; v_status text; v_priority text; v_type text; v_start text; v_due text; v_task_members text[];
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=p_data->>'projectId';
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tidak ditemukan.'; END IF;
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) OR ('coordinator'=ANY(v_roles) AND v_user.username=ANY(public.projectflow_project_member_list(v_project."members")))) THEN RAISE EXCEPTION 'Anda tidak memiliki izin membuat Task pada proyek ini.' USING ERRCODE='42501'; END IF;
  IF trim(coalesce(p_data->>'title',''))='' OR length(trim(p_data->>'title'))>200 THEN RAISE EXCEPTION 'Judul Task wajib diisi (maksimal 200 karakter).'; END IF;
  v_start:=p_data->>'startDate'; v_due:=p_data->>'dueDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Task tidak valid.'; END IF;
  v_status:=coalesce(nullif(p_data->>'status',''),'todo'); IF v_status NOT IN ('todo','in-progress') THEN RAISE EXCEPTION 'Task baru harus dimulai dari To Do atau In Progress.'; END IF;
  v_priority:=coalesce(nullif(p_data->>'priority',''),'medium'); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Task tidak valid.'; END IF;
  v_type:=coalesce(nullif(p_data->>'taskType',''),'project_management');
  IF v_type NOT IN ('project_management','survey_engineering','procurement_warehouse','production_assembly','installation','software_integration','testing_commissioning','handover_documentation','maintenance_support') THEN RAISE EXCEPTION 'Pilih Workstream Task yang tersedia.'; END IF;
  SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'assignedTo','')) AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'PIC tidak ditemukan atau akunnya tidak aktif.'; END IF;
  SELECT * INTO v_coordinator FROM public.projectflow_app_users WHERE lower(username)=lower(coalesce(p_data->>'coordinator','')) AND status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_coordinator.role,v_coordinator.additional_roles) && ARRAY['project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Penanggung jawab Task harus Manager, Supervisor, atau Koordinator aktif.'; END IF;
  v_task_members:=public.projectflow_project_member_list(v_project."members") || ARRAY[lower(v_project."manager"),lower(v_project."supervisor")];
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND (NOT (lower(v_assignee.username)=ANY(v_task_members)) OR NOT (lower(v_coordinator.username)=ANY(v_task_members))) THEN RAISE EXCEPTION 'PIC dan penanggung jawab Task harus menjadi anggota tim proyek.'; END IF;
  v_id:=gen_random_uuid()::text;
  INSERT INTO projectflow_import."Tasks" ("id","projectId","title","description","assignedTo","status","priority","dueDate","startDate","createdAt","completionNote","evidenceUrl","evidenceFileId","evidenceFileName","evidenceMimeType","evidenceFileUrl","evidencePreviewUrl","taskType","milestone","progress","updatedAt","coordinator","approvedBy","approvedAt","approvalNote","approvalEvidenceUrl","approvalEvidenceFileId","approvalEvidenceFileName","approvalEvidenceMimeType","approvalEvidenceFileUrl","approvalEvidencePreviewUrl")
  VALUES (v_id,v_project."id",trim(p_data->>'title'),coalesce(p_data->>'description',''),v_assignee.username,v_status,v_priority,v_due,v_start,now()::text,'','','','','','','',v_type,coalesce(p_data->>'milestone',''),'0',now()::text,v_coordinator.username,'','','','','','','','','');
  SELECT to_jsonb(t) INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_id;
  RETURN jsonb_build_object('success',true,'id',v_id,'task',v_task,'message','Task berhasil dibuat.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_task(p_id text,p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record; v_target_project record; v_assignee public.projectflow_app_users%ROWTYPE; v_coordinator public.projectflow_app_users%ROWTYPE; v_members text[]; v_assignee_name text; v_coordinator_name text; v_start text; v_due text; v_priority text; v_type text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF 'director'=ANY(v_roles) OR NOT (v_roles && ARRAY['admin','project_manager','supervisor']) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah Task.' USING ERRCODE='42501'; END IF;
  SELECT * INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  SELECT * INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT ('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah metadata Task ini.' USING ERRCODE='42501'; END IF;
  IF p_data ? 'status' AND (coalesce(p_data->>'status','') NOT IN ('todo','in-progress') AND p_data->>'status' IS DISTINCT FROM v_task."status") THEN RAISE EXCEPTION 'Status review dan selesai harus diperbarui melalui alur progres Task.'; END IF;
  IF p_data ? 'title' AND (trim(coalesce(p_data->>'title',''))='' OR length(trim(p_data->>'title'))>200) THEN RAISE EXCEPTION 'Judul Task wajib diisi (maksimal 200 karakter).'; END IF;
  SELECT * INTO v_target_project FROM projectflow_import."Projects" p WHERE p."id"=coalesce(p_data->>'projectId',v_task."projectId");
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek tujuan tidak ditemukan.'; END IF;
  IF 'supervisor'=ANY(v_roles) AND NOT (v_roles && ARRAY['admin','project_manager']) AND v_target_project."supervisor"<>v_user.username THEN RAISE EXCEPTION 'Task hanya dapat dipindahkan ke proyek yang Anda tangani.' USING ERRCODE='42501'; END IF;
  v_start:=coalesce(p_data->>'startDate',v_task."startDate"); v_due:=coalesce(p_data->>'dueDate',v_task."dueDate");
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Task tidak valid.'; END IF;
  v_priority:=coalesce(p_data->>'priority',v_task."priority"); IF v_priority NOT IN ('low','medium','high') THEN RAISE EXCEPTION 'Prioritas Task tidak valid.'; END IF;
  v_type:=coalesce(p_data->>'taskType',v_task."taskType"); IF v_type NOT IN ('project_management','survey_engineering','procurement_warehouse','production_assembly','installation','software_integration','testing_commissioning','handover_documentation','maintenance_support') THEN RAISE EXCEPTION 'Pilih Workstream Task yang tersedia.'; END IF;
  v_assignee_name:=v_task."assignedTo";
  IF p_data ? 'assignedTo' THEN
    SELECT * INTO v_assignee FROM public.projectflow_app_users WHERE lower(username)=lower(trim(p_data->>'assignedTo')) AND status='active';
    IF NOT FOUND OR trim(coalesce(p_data->>'assignedTo',''))='' THEN RAISE EXCEPTION 'PIC Task harus pengguna aktif.'; END IF;
    v_assignee_name:=v_assignee.username;
  END IF;
  v_coordinator_name:=coalesce(v_task."coordinator",'');
  IF p_data ? 'coordinator' THEN
    v_coordinator_name:=lower(trim(coalesce(p_data->>'coordinator','')));
    IF v_coordinator_name<>'' THEN
      SELECT * INTO v_coordinator FROM public.projectflow_app_users WHERE lower(username)=v_coordinator_name AND status='active';
      IF NOT FOUND OR NOT (public.projectflow_role_list(v_coordinator.role,v_coordinator.additional_roles) && ARRAY['project_manager','supervisor','coordinator']) THEN RAISE EXCEPTION 'Penanggung jawab Task harus Manager, Supervisor, atau Koordinator aktif.'; END IF;
      v_coordinator_name:=v_coordinator.username;
    END IF;
  END IF;
  v_members:=public.projectflow_project_member_list(v_target_project."members") || ARRAY[lower(v_target_project."manager"),lower(v_target_project."supervisor")];
  IF cardinality(public.projectflow_project_member_list(v_target_project."members"))>0 AND ((p_data ? 'assignedTo' AND NOT (lower(v_assignee_name)=ANY(v_members))) OR (p_data ? 'coordinator' AND v_coordinator_name<>'' AND NOT (lower(v_coordinator_name)=ANY(v_members)))) THEN RAISE EXCEPTION 'PIC dan penanggung jawab Task harus menjadi anggota tim proyek.'; END IF;
  UPDATE projectflow_import."Tasks" SET "projectId"=v_target_project."id","title"=CASE WHEN p_data ? 'title' THEN trim(p_data->>'title') ELSE v_task."title" END,
    "description"=CASE WHEN p_data ? 'description' THEN p_data->>'description' ELSE v_task."description" END,
    "assignedTo"=v_assignee_name,"coordinator"=v_coordinator_name,"status"=CASE WHEN p_data ? 'status' THEN p_data->>'status' ELSE v_task."status" END,
    "priority"=v_priority,"startDate"=v_start,"dueDate"=v_due,
    "taskType"=v_type,"milestone"=CASE WHEN p_data ? 'milestone' THEN p_data->>'milestone' ELSE v_task."milestone" END,"updatedAt"=now()::text
  WHERE "id"=p_id;
  RETURN jsonb_build_object('success',true,'id',p_id,'message','Task berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_recalculate_task_progress(p_task_id text)
RETURNS numeric LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_progress numeric;
BEGIN
  WITH RECURSIVE descendants(ancestor_id, node_id, task_id, factor, path) AS (
    SELECT s."id", s."id", s."taskId", 1::numeric, ARRAY[s."id"]::text[]
    FROM projectflow_import."Subtasks" s WHERE s."taskId" = p_task_id
    UNION ALL
    SELECT d.ancestor_id, child."id", child."taskId",
      d.factor * (
        CASE WHEN coalesce(sibling_weights.total, 0) > 0 THEN
          CASE WHEN child."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN child."weight"::numeric ELSE 1 END / sibling_weights.total
        ELSE 1 END
      ), d.path || child."id"
    FROM descendants d
    JOIN projectflow_import."Subtasks" child
      ON child."taskId" = d.task_id AND child."parentSubtaskId" = d.node_id
    CROSS JOIN LATERAL (
      SELECT sum(CASE WHEN sibling."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN sibling."weight"::numeric ELSE 1 END) AS total
      FROM projectflow_import."Subtasks" sibling
      WHERE sibling."taskId" = d.task_id AND sibling."parentSubtaskId" = d.node_id
    ) sibling_weights
    WHERE NOT child."id" = ANY(d.path) AND cardinality(d.path) < 50
  ), leaf_progress AS (
    SELECT d.ancestor_id,
      sum((CASE WHEN lower(leaf."isCompleted") = 'true' THEN 100
                WHEN leaf."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, leaf."progress"::numeric)
                ELSE 0 END) * d.factor) AS progress
    FROM descendants d
    JOIN projectflow_import."Subtasks" leaf ON leaf."id" = d.node_id AND leaf."taskId" = d.task_id
    WHERE NOT EXISTS (
      SELECT 1 FROM projectflow_import."Subtasks" child
      WHERE child."taskId" = leaf."taskId" AND child."parentSubtaskId" = leaf."id"
    )
    GROUP BY d.ancestor_id
  ), roots AS (
    SELECT s."id", coalesce(lp.progress,
      CASE WHEN lower(s."isCompleted") = 'true' THEN 100
           WHEN s."progress" ~ '^\\d{1,4}([.]\\d{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END) AS progress,
      CASE WHEN s."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN s."weight"::numeric ELSE 1 END AS weight
    FROM projectflow_import."Subtasks" s
    LEFT JOIN leaf_progress lp ON lp.ancestor_id = s."id"
    WHERE s."taskId" = p_task_id AND coalesce(s."parentSubtaskId", '') = ''
  ), total AS (
    SELECT CASE WHEN sum(weight) > 0 THEN round(sum(progress * weight) / sum(weight)) ELSE 0 END AS progress
    FROM roots
  )
  SELECT progress INTO v_progress FROM total;

  IF v_progress IS NULL THEN RETURN NULL; END IF;

  WITH RECURSIVE descendants(ancestor_id, node_id, task_id, factor, path) AS (
    SELECT s."id", s."id", s."taskId", 1::numeric, ARRAY[s."id"]::text[]
    FROM projectflow_import."Subtasks" s WHERE s."taskId" = p_task_id
    UNION ALL
    SELECT d.ancestor_id, child."id", child."taskId",
      d.factor * (CASE WHEN coalesce(sibling_weights.total, 0) > 0 THEN
        (CASE WHEN child."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN child."weight"::numeric ELSE 1 END) / sibling_weights.total
        ELSE 1 END), d.path || child."id"
    FROM descendants d
    JOIN projectflow_import."Subtasks" child ON child."taskId" = d.task_id AND child."parentSubtaskId" = d.node_id
    CROSS JOIN LATERAL (
      SELECT sum(CASE WHEN sibling."weight" ~ '^[0-9]{1,10}([.][0-9]{1,10})?$' THEN sibling."weight"::numeric ELSE 1 END) AS total
      FROM projectflow_import."Subtasks" sibling WHERE sibling."taskId" = d.task_id AND sibling."parentSubtaskId" = d.node_id
    ) sibling_weights
    WHERE NOT child."id" = ANY(d.path) AND cardinality(d.path) < 50
  ), leaf_progress AS (
    SELECT d.ancestor_id, sum((CASE WHEN lower(leaf."isCompleted") = 'true' THEN 100
      WHEN leaf."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, leaf."progress"::numeric) ELSE 0 END) * d.factor) AS progress
    FROM descendants d JOIN projectflow_import."Subtasks" leaf ON leaf."id" = d.node_id AND leaf."taskId" = d.task_id
    WHERE NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId" = leaf."taskId" AND child."parentSubtaskId" = leaf."id")
    GROUP BY d.ancestor_id
  )
  UPDATE projectflow_import."Subtasks" s
  SET "progress" = round(coalesce(lp.progress,
        CASE WHEN lower(s."isCompleted") = 'true' THEN 100
             WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END))::text,
      "isCompleted" = (round(coalesce(lp.progress,
        CASE WHEN lower(s."isCompleted") = 'true' THEN 100
             WHEN s."progress" ~ '^[0-9]{1,4}([.][0-9]{1,10})?$' THEN least(100, s."progress"::numeric) ELSE 0 END)) >= 100)::text,
      "updatedAt" = now()::text
  FROM leaf_progress lp WHERE s."id" = lp.ancestor_id;

  UPDATE projectflow_import."Tasks" t
  SET "progress" = v_progress::text,
      "status" = CASE WHEN lower(t."status") = 'done' AND v_progress >= 100 THEN 'done'
                      WHEN v_progress >= 100 THEN 'review' WHEN v_progress > 0 THEN 'in-progress' ELSE 'todo' END,
      "updatedAt" = now()::text
  WHERE t."id" = p_task_id;
  RETURN v_progress;
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_add_subtask(p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_task record; v_project record;
  v_username text; v_assignee text; v_assignee_user public.projectflow_app_users%ROWTYPE;
  v_parent text; v_id text; v_weight integer; v_start text; v_due text; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id = auth.uid() AND status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_username := v_user.username; v_roles := public.projectflow_role_list(v_user.role, v_user.additional_roles);
  IF NOT (v_roles && ARRAY['admin','project_manager','supervisor','coordinator']) OR 'director' = ANY(v_roles) THEN
    RAISE EXCEPTION 'Role ini tidak dapat membuat Subtask.' USING ERRCODE='42501';
  END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id" = p_data->>'taskId';
  IF NOT FOUND THEN RAISE EXCEPTION 'Task tidak ditemukan.'; END IF;
  IF lower(v_task."status") = 'done' THEN RAISE EXCEPTION 'Buka kembali Task sebelum menambahkan Subtask.'; END IF;
  IF lower(v_task."status") = 'review' THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres Task sebelum mengubah struktur Subtask.'; END IF;
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id" = v_task."projectId";
  IF NOT FOUND THEN RAISE EXCEPTION 'Proyek induk Task tidak ditemukan.'; END IF;
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor' = ANY(v_roles) AND v_project."supervisor" = v_username) OR ('coordinator' = ANY(v_roles) AND v_task."coordinator" = v_username)) THEN
    RAISE EXCEPTION 'Anda tidak memiliki izin untuk membuat Subtask pada Task ini.' USING ERRCODE='42501';
  END IF;
  v_parent := trim(coalesce(p_data->>'parentSubtaskId',''));
  IF v_parent <> '' AND NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" s WHERE s."id"=v_parent AND s."taskId"=v_task."id") THEN RAISE EXCEPTION 'Subtask induk tidak valid.'; END IF;
  IF trim(coalesce(p_data->>'text','')) = '' THEN RAISE EXCEPTION 'Nama Subtask wajib diisi.'; END IF;
  v_assignee := lower(trim(coalesce(p_data->>'assignedTo','')));
  SELECT * INTO v_assignee_user FROM public.projectflow_app_users u WHERE lower(u.username)=v_assignee AND u.status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles) && ARRAY['technician','rnd','coordinator','project_manager','supervisor']) THEN RAISE EXCEPTION 'PIC Subtask harus pengguna aktif dengan role yang sesuai.'; END IF;
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND NOT (v_assignee = ANY(public.projectflow_project_member_list(v_project."members")) OR v_assignee=lower(v_project."manager") OR v_assignee=lower(v_project."supervisor")) THEN RAISE EXCEPTION 'PIC Subtask harus anggota tim proyek.'; END IF;
  v_start := p_data->>'startDate'; v_due := p_data->>'dueDate';
  IF coalesce(v_start,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR coalesce(v_due,'') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN RAISE EXCEPTION 'Tanggal mulai dan selesai Subtask wajib diisi dengan format YYYY-MM-DD.'; END IF;
  IF v_start::date > v_due::date THEN RAISE EXCEPTION 'Tanggal mulai Subtask tidak boleh melewati tanggal selesai.'; END IF;
  IF coalesce(p_data->>'weight','1') !~ '^[0-9]{1,3}$' THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  IF coalesce(nullif(p_data->>'weight','')::integer,1) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  v_weight := coalesce(nullif(p_data->>'weight','')::integer,1); v_id := gen_random_uuid()::text; v_now := now()::text;
  INSERT INTO projectflow_import."Subtasks" ("id","taskId","text","isCompleted","createdAt","parentSubtaskId","startDate","dueDate","assignedTo","progress","updatedAt","weight")
  VALUES (v_id,v_task."id",trim(p_data->>'text'),'false',v_now,v_parent,v_start,v_due,v_assignee,'0',v_now,v_weight::text);
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'id',v_id,'taskId',v_task."id",'text',trim(p_data->>'text'),'assignedTo',v_assignee,'parentSubtaskId',v_parent,'progress',0,'weight',v_weight);
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_update_subtask(p_id text, p_data jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_s record; v_task record; v_project record; v_assignee_user public.projectflow_app_users%ROWTYPE;
  v_text text; v_assignee text; v_parent text; v_start text; v_due text; v_weight integer; v_now text;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT s.* INTO v_s FROM projectflow_import."Subtasks" s WHERE s."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_s."taskId";
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (v_roles && ARRAY['admin','project_manager']) AND NOT (('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username) OR ('coordinator'=ANY(v_roles) AND v_task."coordinator"=v_user.username)) THEN RAISE EXCEPTION 'Anda tidak memiliki izin mengubah Subtask ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_task."status")='review' AND ((p_data ? 'parentSubtaskId' AND coalesce(p_data->>'parentSubtaskId','') IS DISTINCT FROM coalesce(v_s."parentSubtaskId",'')) OR (p_data ? 'weight' AND coalesce(p_data->>'weight','') IS DISTINCT FROM coalesce(v_s."weight",''))) THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres sebelum mengubah bobot atau hierarki Subtask.'; END IF;
  v_text:=coalesce(p_data->>'text',v_s."text"); v_assignee:=lower(coalesce(p_data->>'assignedTo',v_s."assignedTo"));
  v_parent:=coalesce(p_data->>'parentSubtaskId',v_s."parentSubtaskId",''); v_start:=coalesce(p_data->>'startDate',v_s."startDate"); v_due:=coalesce(p_data->>'dueDate',v_s."dueDate");
  v_weight:=coalesce(nullif(p_data->>'weight','')::integer,CASE WHEN v_s."weight" ~ '^[0-9]{1,3}$' THEN v_s."weight"::integer ELSE 1 END);
  IF trim(v_text)='' OR trim(v_assignee)='' THEN RAISE EXCEPTION 'Nama Subtask dan PIC wajib diisi.'; END IF;
  IF v_start !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_due !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' OR v_start::date>v_due::date THEN RAISE EXCEPTION 'Rentang tanggal Subtask tidak valid.'; END IF;
  IF v_weight NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'Bobot Subtask harus angka bulat 1 sampai 100.'; END IF;
  SELECT * INTO v_assignee_user FROM public.projectflow_app_users u WHERE lower(u.username)=v_assignee AND u.status='active';
  IF NOT FOUND OR NOT (public.projectflow_role_list(v_assignee_user.role,v_assignee_user.additional_roles) && ARRAY['technician','rnd','coordinator','project_manager','supervisor']) THEN RAISE EXCEPTION 'PIC Subtask harus pengguna aktif dengan role yang sesuai.'; END IF;
  IF cardinality(public.projectflow_project_member_list(v_project."members"))>0 AND NOT (v_assignee = ANY(public.projectflow_project_member_list(v_project."members")) OR v_assignee=lower(v_project."manager") OR v_assignee=lower(v_project."supervisor")) THEN RAISE EXCEPTION 'PIC Subtask harus anggota tim proyek.'; END IF;
  IF v_parent<>'' AND NOT EXISTS (SELECT 1 FROM projectflow_import."Subtasks" p WHERE p."id"=v_parent AND p."taskId"=v_task."id" AND p."id"<>p_id) THEN RAISE EXCEPTION 'Subtask induk tidak valid.'; END IF;
  IF v_parent=p_id THEN RAISE EXCEPTION 'Subtask tidak dapat menjadi induk bagi dirinya sendiri.'; END IF;
  IF v_parent<>'' THEN
    IF EXISTS (
      WITH RECURSIVE ancestors(id,parent_id,path) AS (
        SELECT s."id",s."parentSubtaskId",ARRAY[s."id"]::text[] FROM projectflow_import."Subtasks" s WHERE s."id"=v_parent AND s."taskId"=v_task."id"
        UNION ALL
        SELECT parent."id",parent."parentSubtaskId",a.path||parent."id" FROM ancestors a
        JOIN projectflow_import."Subtasks" parent ON parent."id"=a.parent_id AND parent."taskId"=v_task."id"
        WHERE NOT parent."id"=ANY(a.path) AND cardinality(a.path)<50
      ) SELECT 1 FROM ancestors WHERE id=p_id
    ) THEN RAISE EXCEPTION 'Perubahan hierarki Subtask membentuk siklus.'; END IF;
  END IF;
  v_now:=now()::text;
  UPDATE projectflow_import."Subtasks" SET "text"=trim(v_text),"assignedTo"=v_assignee,"parentSubtaskId"=v_parent,"startDate"=v_start,"dueDate"=v_due,"weight"=v_weight::text,"updatedAt"=v_now WHERE "id"=p_id;
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'id',p_id,'taskId',v_task."id",'message','Subtask berhasil diperbarui.');
END;
$$;

CREATE OR REPLACE FUNCTION public.projectflow_delete_subtask(p_id text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_user public.projectflow_app_users%ROWTYPE; v_roles text[]; v_s record; v_task record; v_project record;
BEGIN
  SELECT * INTO v_user FROM public.projectflow_app_users WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501'; END IF;
  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  SELECT s.* INTO v_s FROM projectflow_import."Subtasks" s WHERE s."id"=p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Subtask tidak ditemukan.'; END IF;
  SELECT t.* INTO v_task FROM projectflow_import."Tasks" t WHERE t."id"=v_s."taskId";
  SELECT p.* INTO v_project FROM projectflow_import."Projects" p WHERE p."id"=v_task."projectId";
  IF NOT (('admin'=ANY(v_roles) OR 'project_manager'=ANY(v_roles)) OR ('supervisor'=ANY(v_roles) AND v_project."supervisor"=v_user.username)) OR 'director'=ANY(v_roles) THEN RAISE EXCEPTION 'Anda tidak memiliki izin menghapus Subtask ini.' USING ERRCODE='42501'; END IF;
  IF lower(v_task."status")='done' THEN RAISE EXCEPTION 'Buka kembali Task sebelum menghapus Subtask.'; END IF;
  IF lower(v_task."status")='review' THEN RAISE EXCEPTION 'Selesaikan pemeriksaan progres Task sebelum menghapus Subtask.'; END IF;
  IF EXISTS (SELECT 1 FROM projectflow_import."Subtasks" child WHERE child."taskId"=v_task."id" AND child."parentSubtaskId"=p_id) THEN RAISE EXCEPTION 'Hapus terlebih dahulu Subtask di bawahnya.'; END IF;
  IF to_regclass('projectflow_import."TaskProgressUpdates"') IS NOT NULL AND EXISTS (SELECT 1 FROM projectflow_import."TaskProgressUpdates" u WHERE u."taskId"=v_task."id" AND u."targetType"='subtask' AND u."targetId"=p_id) THEN RAISE EXCEPTION 'Subtask memiliki riwayat progres dan tidak dapat dihapus.'; END IF;
  DELETE FROM projectflow_import."Subtasks" WHERE "id"=p_id;
  PERFORM public.projectflow_recalculate_task_progress(v_task."id");
  RETURN jsonb_build_object('success',true,'message','Subtask berhasil dihapus.');
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_project_member_list(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_recalculate_task_progress(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.projectflow_add_subtask(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_subtask(text,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_delete_subtask(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_create_project(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_project(text,jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_create_task(jsonb) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.projectflow_update_task(text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.projectflow_add_subtask(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_subtask(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_delete_subtask(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_project(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_project(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_create_task(jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.projectflow_update_task(text,jsonb) TO authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
