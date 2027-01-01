-- Restrict bulk Material & Tools approval to one request transaction at a time.
-- Requesters and Warehouse must use their own request/stock-processing actions.
CREATE OR REPLACE FUNCTION public.projectflow_bulk_review_material_requests(p_group_ids text[],p_note text DEFAULT '')
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user public.projectflow_app_users%ROWTYPE;
  v_roles text[];
  v_group text;
  v_line record;
  v_result jsonb;
  v_approved integer:=0;
BEGIN
  SELECT * INTO v_user
  FROM public.projectflow_app_users
  WHERE auth_user_id=auth.uid() AND status='active';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sesi tidak valid atau akun tidak aktif.' USING ERRCODE='42501';
  END IF;

  v_roles:=public.projectflow_role_list(v_user.role,v_user.additional_roles);
  IF NOT public.projectflow_user_menu_enabled(v_user.role,v_user.additional_roles,'materials')
     OR NOT (v_roles && ARRAY['coordinator','supervisor'])
     OR 'warehouse'=ANY(v_roles) THEN
    RAISE EXCEPTION 'Role atau menu Anda tidak dapat menyetujui massal permintaan Material & Tools.' USING ERRCODE='42501';
  END IF;
  IF length(coalesce(p_note,''))>2000 THEN
    RAISE EXCEPTION 'Catatan persetujuan maksimal 2.000 karakter.';
  END IF;
  IF coalesce(cardinality(p_group_ids),0)<>1 THEN
    RAISE EXCEPTION 'Persetujuan massal hanya dapat dijalankan untuk satu transaksi dalam satu waktu.';
  END IF;

  v_group:=nullif(trim(p_group_ids[1]),'');
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Pilih satu transaksi untuk persetujuan massal.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
  ) THEN
    RAISE EXCEPTION 'Transaksi Material & Tools tidak ditemukan.';
  END IF;

  FOR v_line IN
    SELECT m."id"
    FROM projectflow_import."Materials" m
    WHERE coalesce(nullif(m."requestGroupId",''),m."id")=v_group
      AND lower(trim(coalesce(m."requestedBy",''))) NOT IN (
        lower(trim(coalesce(v_user.legacy_user_id,''))),
        lower(trim(coalesce(v_user.username,'')))
      )
      AND (
        (m."status"='coordinator-review' AND 'coordinator'=ANY(v_roles))
        OR (m."status"='supervisor-review' AND 'supervisor'=ANY(v_roles))
      )
      AND NOT (
        m."status"='supervisor-review'
        AND lower(trim(coalesce(m."coordinatorApprovedBy",''))) IN (
          lower(trim(coalesce(v_user.legacy_user_id,''))),
          lower(trim(coalesce(v_user.username,'')))
        )
      )
      AND public.projectflow_material_request_visible(v_user,m)
    ORDER BY m."createdAt",m."id"
    FOR UPDATE
  LOOP
    v_result:=public.projectflow_material_action(
      'reviewMaterialRequest',
      jsonb_build_array(v_line."id",'approved',coalesce(p_note,''))
    );
    v_approved:=v_approved+1;
  END LOOP;

  IF v_approved=0 THEN
    RAISE EXCEPTION 'Tidak ada item dalam transaksi ini yang sedang menunggu persetujuan role Anda.';
  END IF;
  RETURN jsonb_build_object(
    'success',true,
    'approvedCount',v_approved,
    'message',v_approved::text||' item Material & Tools berhasil disetujui.'
  );
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_bulk_review_material_requests(text[],text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.projectflow_bulk_review_material_requests(text[],text) TO authenticated;
NOTIFY pgrst,'reload schema';
