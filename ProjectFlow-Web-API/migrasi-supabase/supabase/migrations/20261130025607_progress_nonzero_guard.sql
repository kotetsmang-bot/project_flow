-- Prevent an accidental 0% progress update from entering the approval flow.
CREATE OR REPLACE FUNCTION public.projectflow_guard_task_progress_nonzero()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_progress numeric;
BEGIN
  IF TG_TABLE_NAME = 'TaskProgressUpdates' THEN
    BEGIN
      v_progress := coalesce(nullif(trim(NEW."requestedProgress"), '')::numeric, 0);
    EXCEPTION WHEN others THEN
      RAISE EXCEPTION 'Progres harus berupa angka antara 1 sampai 100 persen.';
    END;
    IF v_progress < 1 OR v_progress > 100 THEN
      RAISE EXCEPTION 'Progres harus lebih dari nol persen dan tidak boleh lebih dari 100 persen.';
    END IF;
  ELSIF TG_TABLE_NAME = 'TaskProgressReviews' AND lower(coalesce(NEW."decision", '')) = 'approved' THEN
    SELECT coalesce(nullif(trim(u."requestedProgress"), '')::numeric, 0)
      INTO v_progress
      FROM projectflow_import."TaskProgressUpdates" u
      WHERE u."id" = NEW."updateId";
    IF coalesce(v_progress, 0) < 1 THEN
      RAISE EXCEPTION 'Pengajuan ini mencatat progres nol. Minta PIC merevisi dan mengajukan ulang dengan progres di atas nol persen.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.projectflow_guard_task_progress_nonzero() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS projectflow_task_progress_nonzero_guard ON projectflow_import."TaskProgressUpdates";
CREATE TRIGGER projectflow_task_progress_nonzero_guard
BEFORE INSERT OR UPDATE OF "requestedProgress" ON projectflow_import."TaskProgressUpdates"
FOR EACH ROW EXECUTE FUNCTION public.projectflow_guard_task_progress_nonzero();

DROP TRIGGER IF EXISTS projectflow_task_progress_review_nonzero_guard ON projectflow_import."TaskProgressReviews";
CREATE TRIGGER projectflow_task_progress_review_nonzero_guard
BEFORE INSERT ON projectflow_import."TaskProgressReviews"
FOR EACH ROW EXECUTE FUNCTION public.projectflow_guard_task_progress_nonzero();
