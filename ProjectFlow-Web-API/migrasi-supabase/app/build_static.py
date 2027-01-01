"""Build the existing ProjectFlow HTML into a separate static app folder.

The Google Apps Script source files are read only; this script does not overwrite them.
"""
from pathlib import Path
import argparse
import json
import re
import shutil

APP_DIR = Path(__file__).resolve().parent
PROJECT_ROOT = APP_DIR.parents[1]
SCRIPT_SOURCE_DIR = PROJECT_ROOT / "apps-script"
DIST_DIR = APP_DIR / "dist"
INCLUDE_TOKEN = "<?!= include_('Modules'); ?>"

def build(output_name: str = "dist") -> Path:
    index_path = SCRIPT_SOURCE_DIR / "Index.html"
    modules_path = SCRIPT_SOURCE_DIR / "Modules.html"
    output_dir = (APP_DIR / output_name).resolve()
    if APP_DIR.resolve() not in output_dir.parents:
        raise RuntimeError("Folder output harus berada di dalam migrasi-supabase/app.")
    index = index_path.read_text(encoding="utf-8")
    modules = modules_path.read_text(encoding="utf-8")

    if index.count(INCLUDE_TOKEN) != 1:
        raise RuntimeError("Include Modules tidak ditemukan tepat satu kali; build dibatalkan.")
    html = index.replace(INCLUDE_TOKEN, modules)
    injection = (
        '<script>window.PROJECTFLOW_STATIC_DEPLOYMENT = true;</script>\n'
        '<script src="./config.js"></script>\n'
        '  <script src="./google-script-bridge.js"></script>\n'
        '  <script>'
    )
    if "  <script>" not in html:
        raise RuntimeError("Titik penyisipan script konfigurasi tidak ditemukan; build dibatalkan.")
    html = html.replace("  <script>", injection, 1)

    # Keep deployment-specific diagnostics useful if an asset is omitted from a
    # Cloudflare static upload. The same source still shows the Apps Script note.
    html = html.replace(
        """    const btn = document.getElementById('loginBtn');
    
    btn.innerHTML = '<span class="spinner-border spinner-border-sm me-2"></span> Loading...';""",
        """    const btn = document.getElementById('loginBtn');

    if (typeof google === 'undefined' || !google.script || !google.script.run) {
      showToast(window.PROJECTFLOW_STATIC_DEPLOYMENT
        ? 'Koneksi Supabase belum termuat. Upload ulang seluruh isi folder cloudflare/site, lalu deploy.'
        : 'Layanan login belum siap. Muat ulang halaman dan coba kembali.', 'error');
      return false;
    }

    btn.innerHTML = '<span class="spinner-border spinner-border-sm me-2"></span> Loading...';""",
        1,
    )
    html = html.replace(
        """    if (typeof google === 'undefined' || !google.script || !google.script.run) {
      if (refreshLabel) refreshLabel.textContent = 'Monitoring perlu dibuka dari Google Apps Script';
      if (projectList) projectList.innerHTML = '<div class="public-empty"><i class="bi bi-wifi-off"></i>Data hanya tersedia saat aplikasi dibuka dari Google Apps Script.</div>';
      return;
    }""",
        """    if (typeof google === 'undefined' || !google.script || !google.script.run) {
      if (window.PROJECTFLOW_STATIC_DEPLOYMENT) {
        if (refreshLabel) refreshLabel.textContent = 'Koneksi Supabase belum termuat';
        if (projectList) projectList.innerHTML = '<div class="public-empty"><i class="bi bi-wifi-off"></i>Berkas koneksi Flare tidak tersedia. Upload ulang seluruh isi folder cloudflare/site, lalu deploy kembali.</div>';
      } else {
        if (refreshLabel) refreshLabel.textContent = 'Monitoring perlu dibuka dari Google Apps Script';
        if (projectList) projectList.innerHTML = '<div class="public-empty"><i class="bi bi-wifi-off"></i>Data hanya tersedia saat aplikasi dibuka dari Google Apps Script.</div>';
      }
      return;
    }""",
        1,
    )

    # Supabase Storage returns signed file URLs for private attachments, while
    # the Apps Script version returned data URLs. Accept either without changing
    # the underlying UI event flow.
    html = html.replace(
        "if (!result || !result.dataUrl) { placeholder.textContent = 'Foto tidak tersedia'; return; }",
        "var evidenceImageUrl = result && (result.dataUrl || result.fileUrl);\n          if (!evidenceImageUrl) { placeholder.textContent = 'Foto tidak tersedia'; return; }",
    )
    html = html.replace(
        "if (!result || !result.dataUrl) { placeholder.textContent = 'Foto tidak tersedia: ' + (placeholder.getAttribute('data-job-order-evidence-name') || 'Bukti'); return; }",
        "var evidenceImageUrl = result && (result.dataUrl || result.fileUrl);\n        if (!evidenceImageUrl) { placeholder.textContent = 'Foto tidak tersedia: ' + (placeholder.getAttribute('data-job-order-evidence-name') || 'Bukti'); return; }",
    )
    html = html.replace("image.src = result.dataUrl;", "image.src = evidenceImageUrl;")
    html = html.replace(
        "if (result && result.dataUrl) {\n          taskWorkReportImageCache_[fileId] = result.dataUrl;\n          delete taskWorkReportImageFailures_[fileId];\n          resolve(result.dataUrl);",
        "var evidenceImageUrl = result && (result.dataUrl || result.fileUrl);\n        if (evidenceImageUrl) {\n          taskWorkReportImageCache_[fileId] = evidenceImageUrl;\n          delete taskWorkReportImageFailures_[fileId];\n          resolve(evidenceImageUrl);",
    )

    if output_dir.exists():
        raise RuntimeError(f"Folder output sudah ada: {output_dir}. Pilih nama output baru agar hasil yang ada tidak tertimpa.")
    output_dir.mkdir(parents=True)
    (output_dir / "index.html").write_text(html, encoding="utf-8")
    shutil.copy2(APP_DIR / "config.js", output_dir / "config.js")
    shutil.copy2(APP_DIR / "google-script-bridge.js", output_dir / "google-script-bridge.js")
    logo_source = (SCRIPT_SOURCE_DIR / "BappLogos.html").read_text(encoding="utf-8")
    logo_match = re.search(r'<script type="application/json">([\s\S]*?)</script>', logo_source)
    if not logo_match:
        raise RuntimeError("Data logo Form Lapangan tidak ditemukan; build dibatalkan.")
    logos = json.loads(logo_match.group(1))
    (output_dir / "field-form-logos.js").write_text(
        "window.projectFlowFieldFormLogos = " + json.dumps(logos, ensure_ascii=False, separators=(",", ":")) + ";\n",
        encoding="utf-8",
    )
    return output_dir

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Build UI ProjectFlow untuk hosting statis.")
    parser.add_argument("--output", default="dist", help="Nama folder output baru di dalam migrasi-supabase/app.")
    arguments = parser.parse_args()
    print(build(arguments.output))
