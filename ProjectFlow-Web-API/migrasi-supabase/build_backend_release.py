"""Combine backend SQL in the required post-import order."""
from pathlib import Path


ROOT = Path(__file__).resolve().parent
SOURCES = [
    "03_auth_profiles.sql",
    "02_monitor.sql",
    "04_core_read_api.sql",
    "05_core_write_api.sql",
    "06_job_order_api.sql",
    "07_task_progress_api.sql",
    "08_notifications_api.sql",
    "09_task_comments_api.sql",
    "10_timeline_progress_dates.sql",
    "11_materials_tracker_api.sql",
    "12_material_actions_api.sql",
    "13_weekly_reports_api.sql",
    "14_task_work_reports_api.sql",
    "15_field_forms_api.sql",
    "16_project_lifecycle_api.sql",
    "17_workflow_admin_actions_api.sql",
    "18_supporting_module_api.sql",
    "19_material_request_edit_delete.sql",
]
OUTPUT = ROOT / "backend_release_after_import.sql"
RESUME_OUTPUT = ROOT / "backend_release_continue_13_to_19.sql"
HEADER = (
    "-- ProjectFlow backend release bundle.\n"
    "-- Run only after the imported projectflow_import snapshot has completed.\n"
    "-- This file does not delete or re-import business data.\n"
)


def build_bundle(output: Path, sources: list[str], header: str) -> Path:
    parts = [header]
    for name in sources:
        source = ROOT / name
        if not source.is_file():
            raise FileNotFoundError(f"Missing backend SQL source: {source}")
        parts.extend((f"\n\n-- ===== BEGIN SOURCE: {name} =====\n",
                      source.read_text(encoding="utf-8"),
                      f"\n-- ===== END SOURCE: {name} =====\n"))
    output.write_text("".join(parts), encoding="utf-8", newline="\n")
    return output


def build() -> tuple[Path, Path]:
    full = build_bundle(OUTPUT, SOURCES, HEADER + "-- Order: auth profiles, monitor, then API 04-19.\n")
    first_resume_source = SOURCES.index("13_weekly_reports_api.sql")
    resume_sources = SOURCES[first_resume_source:]
    resume = build_bundle(
        RESUME_OUTPUT,
        resume_sources,
        HEADER + "-- Recovery bundle after SQL 03, 02, and 04-12 succeeded.\n"
        "-- Run only when the previous bundle stopped inside 13_weekly_reports_api.sql.\n"
        "-- Order: API 13-19.\n",
    )
    return full, resume


if __name__ == "__main__":
    full, resume = build()
    print(f"Created {full} ({full.stat().st_size:,} bytes; {len(SOURCES)} SQL sources).")
    print(f"Created {resume} ({resume.stat().st_size:,} bytes; {len(SOURCES) - SOURCES.index('13_weekly_reports_api.sql')} SQL sources).")
