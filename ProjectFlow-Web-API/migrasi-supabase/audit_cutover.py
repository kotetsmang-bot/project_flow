"""Report browser calls that still have no Supabase route.

This is a static completeness check only; it does not connect to Supabase or
prove that SQL/Edge Functions compile or are deployed.
"""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
MIGRATION = Path(__file__).resolve().parent
SERVER_SOURCES = [ROOT / "Code.gs", ROOT / "Workflow.gs", ROOT / "TaskPermissions.gs"]
UI_SOURCES = [ROOT / "Index.html", ROOT / "Modules.html"]
BRIDGE = MIGRATION / "app" / "google-script-bridge.js"
EDGE = MIGRATION / "supabase" / "functions" / "projectflow-api" / "index.ts"
CORE_READ = MIGRATION / "04_core_read_api.sql"
SUPPORT_READ = MIGRATION / "18_supporting_module_api.sql"
AUTH_EDGE = MIGRATION / "supabase" / "functions" / "username-auth" / "index.ts"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""


def unbalanced_identifier_quote_lines(sql: str) -> list[int]:
    """Flag lines with odd double-quote counts outside SQL single-quoted literals."""
    bad = []
    for line_number, line in enumerate(sql.splitlines(), 1):
        quote_count = 0
        in_string = False
        i = 0
        while i < len(line):
            if not in_string and line.startswith("--", i):
                break
            char = line[i]
            if in_string:
                if char == "'":
                    if i + 1 < len(line) and line[i + 1] == "'":
                        i += 2
                        continue
                    in_string = False
            elif char == "'":
                in_string = True
            elif char == '"':
                quote_count += 1
            i += 1
        if quote_count % 2:
            bad.append(line_number)
    return bad


server = "\n".join(read(path) for path in SERVER_SOURCES)
ui = "\n".join(read(path) for path in UI_SOURCES)
bridge = read(BRIDGE)
edge = read(EDGE)
auth_edge = read(AUTH_EDGE)

declared = set(re.findall(r"function\s+([A-Za-z_$][\w$]*)\s*\(", server))
used = sorted(name for name in declared if re.search(r"\." + re.escape(name) + r"\s*\(", ui))
bridge_routes = set(re.findall(r"method\s*===\s*['\"]([A-Za-z_$][\w$]*)['\"]", bridge))
bridge_routes.update(re.findall(r"method\s*===\s*['\"]([A-Za-z_$][\w$]*)['\"]", edge))
bridge_routes.update(re.findall(r"^\s{2}([A-Za-z_$][\w$]*):\s*\((?:args)?\)", edge, re.M))
bridge_routes.update({"login", "getCurrentUserForSession", "updateProfile", "getPublicMonitoringData", "logoutWorkflowSession", "resetPassword"})

missing = [name for name in used if name not in bridge_routes]
print(f"Server functions: {len(declared)}")
print(f"UI calls checked: {len(used)}")
print(f"Calls with bridge/Edge route: {len(used) - len(missing)}")
print(f"Calls without route: {len(missing)}")
for name in missing:
    print(f"  - {name}")

# The legacy UI routes several screens through one generic getWorkflowData call.
# A method name can therefore have a bridge route while its module-specific
# payload is still missing. Compare returned source fields with the base SQL
# response and the module overlays explicitly merged by the Edge Function.
workflow_source = read(ROOT / "Workflow.gs")
workflow_data_match = re.search(r"function getWorkflowDataCore_\([\s\S]*?(?=\nfunction\s+|\Z)", workflow_source)
workflow_data_source = workflow_data_match.group(0) if workflow_data_match else ""
source_result_fields = set(re.findall(r"result\.([A-Za-z_$][\w$]*)\s*=", workflow_data_source))
core_sql = read(CORE_READ)
support_sql = read(SUPPORT_READ)
core_payload_fields = set(re.findall(r"'([A-Za-z_$][\w$]*)'\s*,", core_sql))
support_payload_fields = set(re.findall(r"jsonb_build_object\(\s*'([A-Za-z_$][\w$]*)'", support_sql))
# These two are intentional computed keys rather than the first literal key
# argument to jsonb_build_object.
support_payload_fields.update({"issues", "roleMenuSettings"})
edge_payload_fields = {
    "fieldFormLogos", "fieldFormProjects", "fieldForms", "fieldFormFilter", "fieldFormTotal", "fieldFormTotalPages",
    "jobOrderCounts", "jobOrderFilter", "jobOrderTotal", "jobOrderTotalPages", "jobOrders", "jobOrderEvidence",
    "materialProjectReferences", "materials", "materialTaskOptions", "materialSubtaskOptions",
    "materialJobOrderOptions", "toolTransactions",
}
missing_payloads = sorted(source_result_fields - core_payload_fields - support_payload_fields - edge_payload_fields)
if missing_payloads:
    print(f"\nModule payload fields without a read API: {len(missing_payloads)}")
    for name in missing_payloads:
        print(f"  - {name}")

# The workflow editor dispatches its module name dynamically, so the static
# method scan cannot infer every module from the call expression alone.
dynamic_workflow_modules = {
    "createWorkflowRecord": {"issues", "rnd"},
    "updateWorkflowRecord": {"issues"},
}
missing_dynamic = []
for method, modules in dynamic_workflow_modules.items():
    unsupported = sorted(module for module in modules if not re.search(
        r"moduleName\s*===\s*['\"]" + re.escape(module) + r"['\"]", bridge + "\n" + edge
    ))
    for module in unsupported:
        missing_dynamic.append(f"{method}({module})")
        print(f"Unported dynamic workflow: {method}({module})")

# Dokumen disimpan melalui endpoint khusus karena file-nya harus diunggah ke
# Storage privat sebelum metadata transaksi disimpan.
if "saveWorkflowDocument" in used and not re.search(r"^\s{2}saveWorkflowDocument:\s*\(args\)", edge, re.M):
    missing.append("saveWorkflowDocument (dokumen proyek)")
    print("Unported document upload: saveWorkflowDocument")

required_support_payloads = {
    "activities", "configurableRoles", "monitoringIssues", "monitoringJobOrdersToday",
    "monitoringMaterials", "monitoringSubtasks", "rndIntake", "roleMenuSettings",
    "issues", "documents",
}
missing_support = sorted(name for name in required_support_payloads if name not in support_sql)
if missing_support:
    print(f"Supporting SQL payload fields missing: {len(missing_support)}")
    for name in missing_support:
        print(f"  - {name}")

additional_source_checks = {
    "admin account changes use the authenticated permission RPC":
        'rpc("projectflow_can_manage_user_accounts"' in auth_edge and "projectflow_can_manage_user_accounts(boolean)" in support_sql,
    "username-auth supports the current Supabase publishable/secret key environment":
        'defaultSupabaseKey("SUPABASE_PUBLISHABLE_KEYS")' in auth_edge
        and 'defaultSupabaseKey("SUPABASE_SECRET_KEYS")' in auth_edge,
    "projectflow API supports the current publishable key environment":
        'defaultSupabaseKey("SUPABASE_PUBLISHABLE_KEYS")' in edge,
    "admin backup route is mapped to its admin-only SQL function":
        'getBackupDataForSession: () => ({ name: "projectflow_get_backup_data"' in edge
        and "projectflow_get_backup_data()" in support_sql,
    "weekly report and timeline DOCX exports have Edge handlers":
        'method === "getProjectTimelineDocxBase64ForSession"' in edge
        and 'method === "getWeeklyReportDocxBase64ForSession"' in edge,
    "username-based admin user methods reach the auth Edge Function":
        "method === 'createUser' || method === 'updateUser' || method === 'deleteUser'" in bridge
        and 'action === "admin-user"' in auth_edge,
}
failed_source_checks = [label for label, passed in additional_source_checks.items() if not passed]
print(f"Additional source checks passed: {len(additional_source_checks) - len(failed_source_checks)}/{len(additional_source_checks)}")
for label in failed_source_checks:
    print(f"  - {label}")

sql_quote_issues = []
for path in sorted(MIGRATION.glob("*.sql")):
    if path.name == "backend_release_after_import.sql":
        continue
    for line_number in unbalanced_identifier_quote_lines(read(path)):
        sql_quote_issues.append((path.name, line_number))
print(f"SQL identifier quote lines checked: {len(sql_quote_issues)} anomalies")
for filename, line_number in sql_quote_issues:
    print(f"  - {filename}:{line_number}")

if missing or missing_payloads or missing_dynamic or failed_source_checks or sql_quote_issues:
    print("\nCUTOVER BLOCKED: method routes or module payloads remain unported.")
    raise SystemExit(2)
print("\nStatic call coverage passed. Hosted SQL compilation and deployment are not checked.")
