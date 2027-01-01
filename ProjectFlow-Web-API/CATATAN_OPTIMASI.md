# Catatan Optimasi Pemuatan ProjectFlow

## Ringkasan

Optimasi dikerjakan pada salinan project hasil ekstrak di folder kerja ini. File ZIP sumber dan folder checkpoint tidak diubah. Perubahan menyentuh `Code.gs`, `Workflow.gs`, dan `Index.html`; tidak ada perubahan pada file lain selain catatan ini.

## 1. Temuan inspeksi sebelum perubahan

Urutan temuan menurut dampak yang diperkirakan:

1. **Panggilan Subtask satu per Task (N+1).** Timeline proyek/portofolio menjalankan `getSubtasksForSession` untuk setiap task (awal di `Index.html:5080`). Daftar task pada detail proyek juga melakukan satu panggilan untuk setiap task (awal di `Index.html:5484`). Keduanya membatasi enam request sekaligus, tetapi jumlah total request tetap bertambah seiring jumlah task.
2. **Pembacaan sheet berulang dalam satu request.** `sheetToObjects_` selalu menjalankan `getDataRange().getValues()`. Beberapa helper baca dapat meminta sheet yang sama berulang kali, misalnya `workflowFindById_`, pemeriksaan hak task, dan pembacaan notifikasi progres. Bootstrap sendiri sudah satu panggilan `getWorkflowData(..., {bootstrap:true})`, tetapi helper di server belum berbagi hasil baca.
3. **Polling tidak memperhatikan tab tersembunyi.** Notifikasi memakai `setInterval` 60 detik (awal `Index.html:3969`) dan data monitor publik 60 detik (awal `Index.html:9178`). Keduanya masih dapat meminta data saat tab browser tidak terlihat. Timer jam monitor 1 detik dan timer gulir/rotasi adalah timer tampilan yang terpisah.
4. **Chart.js menahan parsing awal HTML.** Script CDN Chart.js di awal `<head>` (awal `Index.html:26`) belum memakai `defer`. Pemakaiannya hanya terjadi ketika fungsi grafik/dashboard dijalankan; tidak ada pembuatan Chart pada level atas script. Karena itu pemuatan Chart.js aman ditunda sampai dokumen selesai diparse.

### Peta pemanggilan `google.script.run` sebelum perubahan

Nomor baris mengacu ke `Index.html` sebelum optimasi. Baris menunjukkan lokasi awal pemanggilan atau pembuatan runner; nama di kanan adalah endpoint server. `handleLogin`/`loadTask` dan fungsi browser lain tetap sama.

| Baris awal | Endpoint server |
|---:|---|
| 3635 | `login` |
| 3689 | `resetPassword` |
| 3708 | `logoutWorkflowSession` |
| 3947 | `getWorkflowData` |
| 4116 | `getNotificationsForSession` |
| 4506 | `updateProject` |
| 4705 | `updateProjectSecure` |
| 4728 | `createProjectRequest` |
| 5080 | `getSubtasksForSession` — per task pada timeline |
| 5106 | `getProjectTimelineProgressDatesForSession` |
| 5281 | `getProjectTimelineDocxBase64ForSession` |
| 5484 | `getSubtasksForSession` — per task pada detail proyek |
| 5519 | `deleteProject` |
| 5704 | `updateTask` atau `createTask` melalui `runner` |
| 5736 | `deleteTask` |
| 5857 | `getSubtasksForSession` |
| 5868 | `getCommentsForSession` |
| 5935 | `getSubtasksForSession` |
| 6085 | `getTaskProgressWorkflowForSession` |
| 6160 | `getTaskProgressEvidenceImageForSession` |
| 6285 | `reviewTaskProgressUpdate` |
| 6350 | `submitTaskProgressUpdate` |
| 6589 | `getSubtasksForSession` |
| 6631 | `updateSubtask` |
| 6749 | `addSubtask` |
| 6779 | `getSubtasksForSession` |
| 6847 | `deleteSubtask` |
| 6876 | `addComment` |
| 7207 | `updateTask` |
| 7541 | `getBackupDataForSession` |
| 7680 | `getWeeklyReportModuleDataForSession` |
| 7782 | `saveWeeklyReportForSession` |
| 8021 | `getWeeklyReportDocxBase64ForSession` |
| 8059 | `getTaskWorkReportModuleDataForSession` |
| 8198 | `saveTaskWorkReportForSession` |
| 8421 | `updateUser` |
| 8445 | `createUser` |
| 8499 | `deleteUser` |
| 8521 | `getCurrentUserForSession` |
| 8583 | `updateProfile` |
| 8670 | `updateProfile` |
| 8710 | `updateProfile` |
| 9042 | `getPublicMonitoringData` |

### Audit endpoint baca-saja

Graf pemanggil enam endpoint yang dimemo-kan (`getWorkflowData`, `getNotificationsForSession`, `getSubtasksForSession`, `getProjectTimelineProgressDatesForSession`, `getWeeklyReportModuleDataForSession`, `getPublicMonitoringData`) ditelusuri melalui helper akses proyek/task, `workflowReadSheet_`, `getProjectsData_`, `getTasksData_`, `getUsersData_`, `getSubtasks_`, aktivitas, notifikasi, laporan mingguan, dan snapshot progres. Jalur normalnya hanya membaca sheet dan menghitung respons. Tidak ditemukan jalur normal ke `setValue`, `setValues`, `appendRow`, `deleteRow`, `insertSheet`, email, atau pembuatan file.

`getWorkflowActor_` tetap memperbarui masa berlaku token pada `CacheService`, sesuai perilaku sesi yang sudah ada. Cache monitor publik juga menulis ke `CacheService` dengan sengaja. Fallback `getSheet_` ke `setupDatabase_` bisa menyiapkan/migrasikan sheet jika sheet belum ada; jalur fallback ini memang dikecualikan oleh instruksi dan tidak terjadi pada skema yang sudah siap.

## 2. Perubahan

- **`Code.gs`**: menambahkan `atapSheetValues_` dan `atapMemoClear_`; `sheetToObjects_` memakai memo data mentah per nama sheet; `setupDatabase_` membersihkan memo sebelum setup.
- **`Workflow.gs`**: menambahkan memo request dengan pembersihan `finally`, memo aktor per token, wrapper baca untuk enam endpoint di atas, dan `getSubtasksForTasksSession`. Batch memvalidasi array, membuang ID kosong/duplikat, menolak lebih dari 60 ID unik, memeriksa sesi sebelum memproses task, memakai kembali endpoint/aturan izin Subtask lama, memanfaatkan memo request yang sama, dan menangkap error per task. Monitor publik memakai cache 45 detik, potongan 20.000 karakter, satu metadata jumlah bagian/checksum, batas 20 bagian, `putAll`, dan fallback baca sheet untuk cache hilang/rusak/error.
- **`Index.html`**: menambah `preconnect` CDN/font dan `defer` pada Chart.js; menambahkan `atapFetchSubtasksBatch_` dengan kelompok maksimal 40 serta maksimal dua request bersamaan; mengganti dua loop N+1 pada timeline dan detail proyek; menghentikan polling notifikasi/monitor ketika tab tersembunyi; memuat notifikasi sekali saat kembali dari tab tersembunyi lebih dari 60 detik.
- Tidak ada perubahan pada tampilan, struktur sheet, `doGet`, fungsi bisnis, alur submit, atau aturan akses yang ada.

## 3. Validasi dan pengukuran

Sintaks `Code.gs`, `Workflow.gs`, dan semua blok `<script>` di `Index.html` lolos pemeriksaan Node.js. Simulasi Node memakai mock `SpreadsheetApp`, `CacheService`, `PropertiesService`, dan `LockService`; data uji terdiri dari 8 akun dengan peran berbeda (termasuk Warehouse), 4 proyek, 60 task, dan 120 subtask bertingkat.

Perbandingan JSON lama dan baru lulus **593 pemeriksaan** untuk bootstrap, full load, beberapa modul, notifikasi, laporan mingguan, tanggal timeline, hasil Subtask satu per satu dibanding batch, monitor publik, serta kasus sesi/akses ditolak. Helper browser lolos simulasi kelompok `40/40/5`, maksimal dua request aktif, dan kegagalan parsial satu task. Kasus cache 2 bagian, bagian hilang, isi rusak, ukuran lebih dari 20 bagian, memo yang harus bersih setelah error, serta data terbaru pada request berikutnya juga lolos.

| Skenario simulasi | Pembacaan `getDataRange().getValues()` lama | Baru | RPC lama | Baru |
|---|---:|---:|---:|---:|
| Timeline portofolio, 60 task | 859 | 13 | 61 | 3 |
| Detail proyek, 15 task | 180 | 4 | 15 | 1 |
| Bootstrap login | 4 | 4 | 1 | 1 |
| Monitor publik, 10 penonton | 40 | 4 | 10 | 10 |

Angka ini berasal dari simulasi dengan data sintetis dan mock API, bukan pengukuran waktu atau pemanggilan Spreadsheet Google Apps Script asli. Bootstrap tidak membaik pada hitungan `getDataRange` karena jalur uji tersebut sebelumnya memang membaca tiap sheet utama satu kali. Monitor publik masih menerima 10 request browser pada tabel ini, tetapi 9 request setelah pengisian cache dilayani dari cache server dan tidak membaca sheet. Penghematan waktu nyata bergantung pada ukuran sheet, beban Apps Script, dan jaringan; tidak ada klaim jumlah detik.

## 4. Sengaja tidak dikerjakan

- Tidak mengubah endpoint lain yang hanya dipanggil satu kali untuk aksi/preview tertentu; ruang lingkup batching adalah dua loop N+1 yang ditemukan.
- Tidak mengubah pemuatan sheet selektif dengan `getRange()` yang bukan pembacaan melalui `sheetToObjects_`; fungsi itu memiliki kebutuhan baris/kolom tertentu. Karena itu jumlah `getDataRange()` bukan total seluruh operasi Spreadsheet service.
- Tidak mengubah struktur data, izin, fungsi publik selain menambah endpoint batch, tampilan, integrasi, atau `doGet`.
- Tidak mengubah polling jam/animasi gulir/rotasi karena bukan polling server yang diminta.
- Tidak deploy ke Google Apps Script dan tidak mengukur durasi pada server Apps Script asli.

## 5. Langkah penerapan dan uji manual

1. **Buat backup.** Duplikasikan project Apps Script atau simpan salinan isi `Code.gs`, `Workflow.gs`, dan `Index.html` versi aktif. Jangan mengedit file ZIP sumber.
2. **Salin tiga file hasil revisi** ke file yang namanya sama pada project Apps Script. `CATATAN_OPTIMASI.md` hanya catatan lokal dan tidak perlu ditempel sebagai file script.
3. Di Apps Script buka **Deploy → Manage deployments**; pilih deployment web app, tekan ikon edit, pilih **New version**, lalu **Deploy**. Buka kembali URL web app yang sama.
4. Uji tiga hal berikut:
   - Login dengan role berbeda; buka timeline portofolio dan detail proyek dengan banyak task, lalu pastikan urutan task/subtask, progres, dan aturan visibilitas task untuk manager tetap sama.
   - Buka monitor publik dari beberapa tab/perangkat. Pastikan data tampil; refresh berikutnya tetap berfungsi dan tab tersembunyi tidak memicu polling monitor.
   - Saat sudah login, biarkan tab tersembunyi lebih dari 60 detik lalu kembali. Pastikan notifikasi dimuat sekali; cek juga akun yang tidak berhak melihat task agar akses ditolak seperti sebelumnya.
## 6. Tune-up lanjutan — preview dan pemisahan sumber (1 Desember 2026)

- Preview laporan pekerjaan, riwayat progres Task, Job Order, dan BAPP kini meminta foto dalam kelompok maksimal dua foto per RPC Apps Script. Ini menekan jumlah perjalanan browser-server saat satu preview memiliki beberapa foto, sambil membatasi ukuran respons base64.
- Lampiran PDF/Office pada preview laporan pekerjaan memakai `loading="lazy"`, jadi berkas yang masih jauh di bawah tidak langsung diminta saat modal dibuka. Saat dokumen dibuka untuk cetak, iframe lampiran tetap dimuat seperti sebelumnya.
- CSS dark mode diperjelas untuk riwayat laporan mingguan, preview laporan pekerjaan, form BAPP/SIK, area tabel, label, metadata, dan teks bantuan. Preview form tetap menyerupai kertas putih dengan teks gelap agar siap dibaca dan dicetak; preview dokumen dalam modal tetap memiliki kontras di tema gelap.
- Warna judul pada hasil cetak laporan pekerjaan memakai warna tinta yang tetap terbaca; aksen template tetap dipakai untuk garis dan penanda dekoratif.
- Sumber disusun terpisah: `apps-script/` untuk project Apps Script, `apps-script/drive-bridge/` untuk project bridge terpisah, dan `cloudflare/site/` untuk aset frontend Cloudflare. `README_DEPLOYMENT_SOURCES.md` menjadi peta sumber. Salinan Cloudflare tidak diubah oleh tune-up Apps Script.
- Validasi Node.js ulang: file `.gs` dan seluruh blok JavaScript inline pada HTML lolos pemeriksaan sintaks. Tidak ada pengukuran durasi langsung ke server Apps Script dan belum dilakukan deploy.
