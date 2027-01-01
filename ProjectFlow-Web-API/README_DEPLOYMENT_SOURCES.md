# Project Flow — Sumber Deployment Aktif

Lokasi resmi sejak penggabungan folder: **`D:\Aplikasi ATAP\Project Flow\`**

## Komponen Aktif

1. **Web Live, Monitor TV & Asset Worker (Cloudflare Workers)**
   - Folder: `cloudflare/` (halaman utama di `cloudflare/site/index.html`, logo `cloudflare/site/projectflow-logo.png`, dan file unduhan APK di `cloudflare/site/downloads/`).
   - URL Live: `https://projectflow.aptek.workers.dev/`
   - Akun Cloudflare: `kotetsmang@gmail.com`

2. **Database & Edge Functions (Supabase)**
   - Folder: `migrasi-supabase/` (berisi file migrasi SQL berurutan `01` s.d. `26+` dan Edge Functions `supabase/functions/username-auth` serta `supabase/functions/projectflow-api`).
   - Supabase Project Ref: `rbdqwkokjryjkkdnzodi`
   - Secrets (dikelola hanya di Supabase Dashboard/CLI, bukan di file kode): `FCM_SERVICE_ACCOUNT_B64`, `GOOGLE_DRIVE_CLIENT_ID`, `GOOGLE_DRIVE_CLIENT_SECRET`, `GOOGLE_DRIVE_REFRESH_TOKEN`.

3. **Aplikasi Android (Capacitor + FCM Native)**
   - Folder saudara: `../ProjectFlow-Android/`
   - Package: `id.co.atap.projectflow.live`
   - Firebase FCM Project: `project-flow-97587`
   - APK terbaru: `../ProjectFlow-Android/ProjectFlow-v1.0.2.apk` (live di `https://projectflow.aptek.workers.dev/downloads/ProjectFlow-v1.0.2.apk`).

4. **Dokumentasi & SOP Visual**
   - Sumber HTML SOP 7 halaman: `docs/`
   - PDF final siap distribusi: `../SOP-Alur-Proses-Bisnis-ProjectFlow-ATAP.pdf`

## Catatan Arsip Lama
Kode Google Apps Script lama dan eksperimen terdahulu sudah diarsipkan di luar folder aktif, tepatnya di `D:\Manajemen Proyek\_ARSIP_LAMA\`.
