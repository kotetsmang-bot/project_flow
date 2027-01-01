# Fondasi autentikasi Supabase ProjectFlow

Tahap ini menyiapkan direktori user privat dan fungsi server untuk login dengan username. Username dicocokkan ke email Supabase di Edge Function sehingga email tidak dikembalikan pada pencarian username.

## Status

- `03_auth_profiles.sql` menyalin direktori akun dari `projectflow_import."Users"` ke tabel privat `public.projectflow_app_users`. Jalankan sebelum `02_monitor.sql` karena query monitor memakai direktori profil ini.
- `supabase/functions/username-auth/index.ts` menangani login berbasis username, pemulihan sesi, permintaan reset password lewat username/email dengan pesan generik, pembaruan profil sendiri, dan perubahan password.
- `04_core_read_api.sql` menyiapkan RPC baca untuk data inti user, project, task, dan subtask.
- `05_core_write_api.sql` menyiapkan RPC buat/perbarui project dan task, serta buat/perbarui/hapus subtask; perubahan bobot menghitung ulang progres berbobot.
- `06_job_order_api.sql` menyiapkan daftar, penerbitan, edit, progres, persetujuan Job Order, metadata bukti, dan Storage privat dengan aturan akses per PIC.
- `23_job_order_chat.sql` menyiapkan chat per Job Order dengan tabel privat, izin baca/kirim mengikuti akses Job Order, dan riwayat read-only setelah Job Order disetujui.
- `07_task_progress_api.sql` menyiapkan pengiriman dan persetujuan bertahap progres Task/Subtask, perhitungan progres berbobot, serta metadata dan Storage privat untuk bukti pekerjaan.
- `08_notifications_api.sql` menyiapkan notifikasi deadline, persetujuan progres Task/Subtask, serta Job Order dan badge Job Order.
- `09_task_comments_api.sql` menyiapkan komentar dan payload subtask/komentar untuk kartu Task Detail.
- `10_timeline_progress_dates.sql` menyiapkan tanggal update progres terbaru yang dipakai pada visual timeline.
- `11_materials_tracker_api.sql` menyiapkan baca daftar transaksi material/tools, opsi proyek/task/Job Order, pengajuan multi-item, serta perubahan catatan dan tanggal kebutuhan.
- `12_material_actions_api.sql` menyiapkan transaksi Warehouse, persetujuan Koordinator/Supervisor, PR/PO, penerimaan, serah terima, peminjaman, dan pengembalian tools.
- `13_weekly_reports_api.sql` menyiapkan daftar dan penyimpanan laporan mingguan, termasuk snapshot progres task/subtask mingguan.
- `14_task_work_reports_api.sql` menyiapkan laporan pekerjaan, pilihan task selesai yang sudah disetujui dengan bukti, template dan kop surat, logo kop di Storage privat, serta fallback metadata untuk foto lama yang masih direferensikan dari Drive.
- `15_field_forms_api.sql` menyiapkan daftar BAPP/Surat Izin Kerja, penyimpanan form, unggah identitas dan foto dokumentasi ke Storage privat, serta URL bertanda tangan untuk preview.
- `16_project_lifecycle_api.sql` menyiapkan hapus project/task dengan pemeriksaan riwayat, dan aksi arsip/pemulihan project.
- `17_workflow_admin_actions_api.sql` menyiapkan pengaturan menu role, review ide R&D, dan transisi tahap project dengan pemeriksaan bukti selesai.
- `18_supporting_module_api.sql` menambahkan API baca Activity, Issue, Dokumen, R&D, pengaturan role, panel monitoring, API Issue/R&D, penyimpanan Dokumen ke Storage privat, backup administrator, serta pemeriksaan hak kelola akun.
- `19_material_request_edit_delete.sql` menambahkan edit dan hapus transaksi Material & Tools oleh PIC pengaju atau Admin/Manager sebelum Warehouse mulai memproses.
- 22_material_requests_visible_to_coordinator_plus.sql memberi akses lihat semua pengajuan kepada Koordinator, Supervisor, Project Manager, Direksi, dan Admin sejak dibuat; keputusan Warehouse dan persetujuan tiap tahap tetap memakai pemeriksaan role/status yang sama.
- `backend_release_after_import.sql` menggabungkan profil autentikasi dan SQL 02, 04–19 dalam satu file berurutan. Jalankan hanya setelah snapshot data impor selesai; file ini tidak menghapus atau mengimpor ulang data bisnis.
- `backend_release_continue_13_to_19.sql` mengulang sumber 13–19 setelah kegagalan SQL laporan mingguan; gunakan hanya jika transaksi 03, 02, dan 04–12 sebelumnya sudah berhasil.
- `02_monitor.sql` membaca roster PIC dari profil Supabase aktif sehingga perubahan role dan akun mengikuti data login terbaru.
- `supabase/functions/projectflow-api/index.ts` memvalidasi sesi dan meneruskan endpoint yang sudah dialihkan ke RPC Supabase.
- `cloudflare/site/` berisi build statis terbaru yang menampilkan chat Job Order, tombol refresh manual, dan pilihan refresh otomatis 1/3/5 menit. Migrasi SQL dan Edge Function tetap perlu diterapkan terpisah.
- `provision_supabase_users.py` mengirim undangan set password tanpa mengekspor atau menampilkan password. Service-role key diminta secara tersembunyi saat skrip dijalankan.
- `siapkan_impor.py --replace-snapshot` dapat membuat impor snapshot final yang mengganti data salinan Supabase secara transaksional; perlu ekspor `.xlsx` terbaru dari spreadsheet sumber.
- `app/build_static.py` membangun salinan statis UI lama dan `app/google-script-bridge.js` menyediakan kompatibilitas panggilan ke API Supabase.
- Audit statis lokal tanggal 29 Nov 2026 menemukan dan memperbaiki tanda kurung/kutip yang salah pada `05_core_write_api.sql`, `12_material_actions_api.sql`, dan `13_weekly_reports_api.sql`; indeks pencarian umum ditambahkan pada API inti, job order, progres, komentar, material, dan laporan mingguan.
- `audit_cutover.py` memeriksa pemanggilan fungsi server, field payload modul, dispatch dinamis workflow, autentikasi akun admin, format key runtime Supabase, backup admin, dan ekspor DOCX. Pemeriksaan terakhir menemukan jalur bridge/Edge untuk semua 63 panggilan UI dan seluruh pemeriksaan sumber tambahan lulus.
- Build statis kandidat lokal terbaru ada di `app/candidate-incomplete-20261129-6`; build tersebut jangan dipakai sebagai versi operasional sampai SQL dan Edge Function benar-benar terpasang.
- Pemeriksaan di atas hanya pemeriksaan struktur teks lokal. Sintaks bridge JavaScript dan pembuat build Python sudah diperiksa; Edge Function TypeScript belum dapat dikompilasi karena Deno/TypeScript CLI tidak tersedia. SQL API 18 belum dikompilasi atau dijalankan pada database Supabase, dan belum ada hasil Advisors/permintaan RPC dari proyek aktif. Audit juga memeriksa keseimbangan kutip identifier di tiap baris sumber SQL.
- Username dan role dikembalikan dengan nama field yang mendekati bentuk `currentUser` aplikasi lama.
- Daftar pengguna pada API inti dibaca dari direktori Supabase privat agar perubahan profil terbaru ikut terbaca.
- Password lama memang tidak ada di data impor. Akun Supabase Auth harus disiapkan ulang; profil ditandai `password_reset_required` sampai pengguna menetapkan password baru.
- Bukti Job Order dan progres Task/Subtask baru tersimpan di Supabase Storage privat. Berkas lama yang masih berada di Google Drive belum disalin ke Storage.
- Semua perubahan di atas baru berupa paket migrasi lokal. SQL dan Edge Function belum dijalankan/deploy dari workspace ini, dan Worker Cloudflare belum diarahkan ke build interaktif baru.
- Migrasi `19_material_request_edit_delete.sql` juga masih berupa file lokal dan perlu dijalankan pada Supabase sebelum aksi baru dipakai di Flare.

## Status cutover produksi

Belum aman untuk mengalihkan pengguna operasional ke build ini. Seluruh perubahan masih paket lokal: SQL API 04–18 belum dijalankan atau diperiksa pada proyek Supabase, dan Edge Function belum dikompilasi atau dideploy. Akun Auth perlu diprovisikan dan password awal disetel; setiap akun login memerlukan email aktif. Bukti lama masih berada di Drive dan belum dipindahkan ke Storage; pratinjaunya hanya berfungsi bila file Drive masih dapat diakses. Static audit 63/63 memastikan jalur pemanggilan UI terpetakan, tetapi tidak membuktikan kompilasi SQL/TypeScript, permission runtime, atau operasi nyata.

## Urutan go-live setelah port backend lengkap

1. Jangan hapus atau menonaktifkan deployment Apps Script selama masa transisi.
2. Saat tanggal cutover disepakati, hentikan sementara input di Apps Script, ekspor spreadsheet terbaru ke `.xlsx`, lalu jalankan `python siapkan_impor.py "C:\\lokasi\\ProjectFlow.xlsx" --replace-snapshot`. Ketik `SINKRONKAN` hanya setelah memastikan file ekspor itu snapshot final yang benar. Skrip ini hanya membuat SQL; spreadsheet sumber tetap utuh.
3. Jalankan SQL impor final, lalu `03_auth_profiles.sql`, `02_monitor.sql`, `04_core_read_api.sql`, `05_core_write_api.sql`, `06_job_order_api.sql`, `07_task_progress_api.sql`, `08_notifications_api.sql`, `09_task_comments_api.sql`, `10_timeline_progress_dates.sql`, `11_materials_tracker_api.sql`, `12_material_actions_api.sql`, `13_weekly_reports_api.sql`, `14_task_work_reports_api.sql`, `15_field_forms_api.sql`, `16_project_lifecycle_api.sql`, `17_workflow_admin_actions_api.sql`, `18_supporting_module_api.sql`, dan `19_material_request_edit_delete.sql` di proyek Supabase yang benar. Jalankan `03_auth_profiles.sql` setelah snapshot `Users` final diimpor. Pastikan jumlah data dan akun cocok sebelum melanjutkan.
4. Tambahkan `https://dkotets.kotetsmang.workers.dev/` ke Site URL dan daftar Redirect URLs di Supabase Auth. Pastikan SMTP/email undangan aktif.
5. Kirim undangan password lewat `python provision_supabase_users.py`. Masukkan service-role key hanya pada prompt tersembunyi di terminal lokal. Undangan membawa pengguna ke form password awal; setelah itu mereka masuk memakai username ProjectFlow dan password baru.
6. Deploy Edge Function `username-auth` dan `projectflow-api`, lalu buat build statis terbaru. Lakukan verifikasi login dan hak akses per role sebelum cutover. Jangan menjalankan impor snapshot lagi setelah Supabase mulai menerima transaksi produksi.

Jangan memasukkan `service_role` key ke berkas frontend atau mengirimkannya lewat chat. Edge Function memakai secret server Supabase.
