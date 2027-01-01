# Sumber Cloudflare ProjectFlow

Istilah proyek: **versi Script** berarti Google Sheets + Apps Script; **versi Flare** berarti Supabase + Cloudflare. `site/` berisi aset statis versi Flare untuk Worker `https://projectflow.aptek.workers.dev/`. Folder ini dibangun dari UI versi Script (`apps-script/Index.html`, `Modules.html`, dan logo form) melalui `migrasi-supabase/app/build_static.py`.

UI Job Order sekarang memiliki diskusi per Job Order, refresh manual di topbar, serta pilihan pembaruan otomatis 1, 3, atau 5 menit saat preview percakapan terbuka. Polling berhenti saat preview ditutup, halaman di latar, atau pengguna sedang mengisi form/input lain.

Untuk perubahan chat ini, lakukan urutan berikut:

1. Jalankan `migrasi-supabase/23_job_order_chat.sql` di Supabase SQL Editor. File migrasi CLI yang sama ada di `migrasi-supabase/supabase/migrations/20261214103250_job_order_chat.sql`.
2. Deploy Edge Function `projectflow-api` dari folder `migrasi-supabase` karena route chat baru ditambahkan.
3. Unggah seluruh isi `site/` sebagai aset Worker agar `index.html` berada di root aset, lalu deploy. Jangan menghapus `config.js`, `google-script-bridge.js`, atau `field-form-logos.js`.

Chat menggunakan tabel privat `projectflow_import."JobOrderMessages"`; akun hanya dapat melihat dan mengirim pesan jika berhak membuka Job Order tersebut. Job Order yang sudah disetujui tetap menampilkan riwayatnya dalam mode baca saja. Perubahan di workspace ini belum dikirim ke Supabase atau Cloudflare live. Jangan salin file Apps Script langsung ke Worker; sumber Edge Function tetap ada di folder migrasi Supabase.
