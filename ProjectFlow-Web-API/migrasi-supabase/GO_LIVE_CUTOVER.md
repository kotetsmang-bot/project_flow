# Cutover ProjectFlow ke Supabase + Cloudflare

Status cutover: SQL bundle 13–18 dilaporkan berhasil dijalankan; kedua Edge Functions sudah ter-deploy dan terlihat di dashboard Supabase; Site URL serta Redirect URL Auth sudah diarahkan ke alamat Worker Cloudflare; frontend sudah di-deploy ke Worker Cloudflare; pemilik proyek mengonfirmasi seluruh user sudah bisa login. Akun `dedikotets` memiliki role `admin`, dengan `project_manager` sebagai role tambahan.

## Urutan setelah pemulihan SQL berhasil

1. SQL bundle awal sempat berhenti pada API laporan mingguan. Pemilik proyek melaporkan `backend_release_continue_13_to_18.sql` berhasil dijalankan, sehingga jangan jalankan ulang bundle awal atau snapshot impor.
2. Deployment kedua fungsi selesai pada 29 Nov 2026. Perintah yang berhasil dijalankan dari PowerShell (memakai cache npm lokal):

   ```powershell
   npx --yes supabase@latest login
   npx --yes supabase@latest functions deploy username-auth --remote=rbdqwkokjryjkkdnzodi --yes
   npx --yes supabase@latest functions deploy projectflow-api --remote=rbdqwkokjryjkkdnzodi --yes
   ```

   Login CLI berhasil; kedua fungsi menampilkan status deployed di dashboard. Docker tidak berjalan di komputer ini, tetapi tidak menghalangi deployment fungsi.
3. Supabase Auth **Site URL** dan **Redirect URLs** sudah diarahkan ke `https://dkotets.kotetsmang.workers.dev`.
4. Frontend sudah diunggah ke Worker `dkotets` dari folder `migrasi-supabase/app/candidate-incomplete-20261129-6` (`config.js`, `field-form-logos.js`, `google-script-bridge.js`, dan `index.html`). Dashboard Cloudflare menunjukkan deployment versi `8ddd28fa` berstatus **Ready**. Halaman live dengan cache-buster memuat data proyek, task, subtask, dan job order dari backend; tombol **Masuk** membuka form username/password. Jika browser masih menampilkan halaman lama, muat ulang atau buka URL dengan query cache-buster baru.
5. Data email dari Apps Script lain belum tentu valid, jadi undangan massal **jangan dijalankan**. Undangan aktivasi dikirim manual hanya untuk `dedikotets`. User lain diprovisikan dari User Management dengan password baru; pemilik proyek mengonfirmasi seluruh user sudah bisa login. Role `dedikotets` adalah `admin` dengan `project_manager` sebagai role tambahan. Email palsu yang tersisa tidak dapat menerima reset-password atau notifikasi Auth; perbarui ke alamat asli saat tersedia. Kata sandi Apps Script lama tidak ikut berpindah ke Supabase Auth.

Jangan menutup atau menonaktifkan Apps Script sampai alur kerja penting sudah dipastikan berjalan di versi baru. Pemilik proyek mengonfirmasi semua user bisa login; akun yang diprovisikan dari User Management memakai password baru, sedangkan username lama dipertahankan. Saat login berhasil, Edge Function menautkan `auth_user_id` ke profil aplikasi. Email yang masih palsu perlu diperbarui untuk mengaktifkan reset-password/notifikasi berbasis email. Bila ada error SQL, berhenti pada error pertama dan catat nama file/barisnya sebelum mengulang.

## Pemulihan untuk error laporan mingguan pada baris 2645

Kesalahan `unterminated quoted identifier` di `projectflow_get_weekly_report_data` sudah diperbaiki pada `13_weekly_reports_api.sql`. Jika bundle pertama berhenti dengan error tersebut, jalankan hanya `backend_release_continue_13_to_18.sql`. Setiap sumber SQL memiliki transaksi sendiri; bagian 03, 02, dan 04–12 sudah selesai sebelum error, sedangkan transaksi 13 dibatalkan saat gagal. Jangan jalankan ulang file impor snapshot.

## Batas validasi paket ini

Audit lokal memetakan 63/63 pemanggilan UI ke rute bridge/API dan 6/6 pemeriksaan sumber tambahan untuk auth admin, key runtime, backup, dan DOCX lulus. Bridge JavaScript dan skrip Python lulus pemeriksaan sintaks; struktur transaksi SQL dan delimiter kutip diperiksa. Pemilik proyek melaporkan bundle pemulihan SQL 13–18 berhasil dijalankan. Kedua Edge Functions sudah terlihat deployed di dashboard; frontend versi `8ddd28fa` berstatus Ready; halaman live menampilkan data backend dan form login. Pemilik proyek mengonfirmasi semua user sudah bisa login. Akun `dedikotets` ber-role `admin` dengan `project_manager` sebagai role tambahan. Email yang palsu tetap perlu diperbarui untuk reset password dan notifikasi email.
