"use strict";

const monitorConfig = window.projectFlowConfig || {};
const monitorStatus = document.getElementById('publicLastRefresh');
let sedangMemuat = false;

function tampilkanPesanMonitor(pesan) {
  monitorStatus.textContent = pesan;
  if (publicMonitorData_) return;
  for (const id of ['publicProjectList', 'publicProjectFocus', 'publicWorkloadList', 'publicJobOrderList']) {
    const panel = document.getElementById(id);
    const notice = document.createElement('div');
    notice.className = 'public-empty';
    notice.textContent = pesan;
    panel.replaceChildren(notice);
  }
  for (const id of ['publicProjectCountLabel','publicWorkloadCountLabel','publicJobOrderCountLabel']) {
    document.getElementById(id).textContent = 'Data belum dimuat';
  }
}

async function loadPublicMonitorData_() {
  if (sedangMemuat || document.hidden) return;
  const origin = String(monitorConfig.projectUrl || '').trim().replace(/\/$/, '');
  const key = String(monitorConfig.publishableKey || '').trim();
  if (!/^https:\/\/[a-z0-9-]+\.supabase\.co$/.test(origin) || !/^sb_publishable_[A-Za-z0-9_-]+$/.test(key)) {
    tampilkanPesanMonitor('Isi Project URL dan Publishable key di config.js untuk membuka monitor.');
    return;
  }

  sedangMemuat = true;
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 15000);
  try {
    const response = await fetch(origin + '/rest/v1/rpc/projectflow_monitor', {
      method: 'POST',
      headers: { apikey: key, 'Content-Type': 'application/json', Accept: 'application/json' },
      body: '{}', signal: controller.signal, credentials: 'omit', cache: 'no-store'
    });
    if (!response.ok) {
      if (response.status === 404) throw new Error('Fungsi monitor belum tersedia. Periksa 02_monitor.sql dan Data API di Supabase.');
      if (response.status === 401 || response.status === 403) throw new Error('Akses monitor ditolak. Periksa Publishable key dan izin fungsi monitor.');
      throw new Error('Supabase mengembalikan HTTP ' + response.status + '.');
    }
    const data = await response.json();
    if (!data || !Array.isArray(data.projects) || !Array.isArray(data.jobOrdersToday)) {
      throw new Error('Format data monitor tidak sesuai.');
    }
    const selected = publicMonitorData_?.projects[publicSelectedProjectIndex_]?.id;
    publicMonitorData_ = data;
    publicSelectedProjectIndex_ = Math.max(0, data.projects.findIndex(project => project.id === selected));
    renderPublicMonitor_();
    const time = new Date().toLocaleTimeString('id-ID', {timeZone: 'Asia/Jakarta', hour: '2-digit', minute: '2-digit'});
    monitorStatus.textContent = 'Salinan impor · dibaca ' + time + ' WIB';
  } catch (error) {
    const message = error.name === 'AbortError' ? 'Server belum merespons.' :
      error instanceof TypeError ? 'Koneksi ke Supabase gagal.' : error.message;
    tampilkanPesanMonitor(message + (publicMonitorData_ ? ' Menampilkan hasil terakhir.' : ' Tekan Perbarui untuk mencoba lagi.'));
  } finally {
    clearTimeout(timer);
    sedangMemuat = false;
  }
}

if (/^https:\/\/script\.google\.com\/macros\/s\/[A-Za-z0-9_-]+\/exec$/.test(monitorConfig.aplikasiUrl || '')) {
  const link = document.getElementById('monitorLogin');
  link.href = monitorConfig.aplikasiUrl;
  link.hidden = false;
}
document.addEventListener('visibilitychange', () => {
  if (!document.hidden) loadPublicMonitorData_();
});
initializePublicMonitor_();
