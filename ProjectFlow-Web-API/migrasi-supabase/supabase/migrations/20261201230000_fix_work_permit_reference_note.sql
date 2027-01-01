-- Keep referenceNo as text when building the Surat Izin Kerja status note.
BEGIN;

DO $fix$
DECLARE
  v_def text;
  v_old text := $old$'Rujukan: '||v_data->>'referenceNo'$old$;
  v_new text := $new$'Rujukan: '||(v_data->>'referenceNo')$new$;
BEGIN
  v_def := pg_get_functiondef('public.projectflow_save_work_permit_form(jsonb,jsonb)'::regprocedure);
  IF position(v_old IN v_def) = 0 THEN
    RAISE EXCEPTION 'Ekspresi catatan rujukan Surat Izin Kerja tidak ditemukan; fungsi tidak diubah.';
  END IF;
  v_def := replace(v_def, v_old, v_new);
  EXECUTE v_def;
END;
$fix$;

NOTIFY pgrst, 'reload schema';
COMMIT;
