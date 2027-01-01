let publicMonitorData_ = null;
let publicSelectedProjectIndex_ = 0;
let publicManualPauseUntil_ = 0;

  function togglePublicFullscreen_() {
    if (document.fullscreenElement) document.exitFullscreen();
    else if (document.documentElement.requestFullscreen) document.documentElement.requestFullscreen();
  }
  function setPublicTheme_(theme, persist) {
    var monitor = document.getElementById('publicMonitor');
    var selectedTheme = theme === 'light' ? 'light' : 'dark';
    var nextLabel = selectedTheme === 'dark' ? 'Terang' : 'Gelap';
    var nextTitle = selectedTheme === 'dark' ? 'Ganti ke mode terang' : 'Ganti ke mode gelap';
    document.documentElement.setAttribute('data-app-theme', selectedTheme);
    if (monitor) monitor.setAttribute('data-theme', selectedTheme);
    var icon = document.getElementById('publicThemeIcon');
    var label = document.getElementById('publicThemeLabel');
    var button = document.getElementById('publicThemeToggle');
    if (icon) icon.className = selectedTheme === 'dark' ? 'bi bi-sun' : 'bi bi-moon-stars';
    if (label) label.textContent = nextLabel;
    if (button) {
      button.title = nextTitle;
      button.setAttribute('aria-label', nextTitle);
      button.setAttribute('aria-pressed', selectedTheme === 'light' ? 'true' : 'false');
    }
    if (persist) {
      try { localStorage.setItem('projectFlowMonitorTheme', selectedTheme); } catch (e) {}
    }
  }
  function togglePublicTheme_() {
    var monitor = document.getElementById('publicMonitor');
    var currentTheme = document.documentElement.getAttribute('data-app-theme') || (monitor && monitor.getAttribute('data-theme')) || 'dark';
    setPublicTheme_(currentTheme === 'dark' ? 'light' : 'dark', true);
  }

  function publicDateValue_(value) {
    if (!value) return null;
    var text = String(value).trim();
    var date = /^\d{4}-\d{2}-\d{2}$/.test(text) ? new Date(text + 'T00:00:00') : new Date(text);
    return isNaN(date.getTime()) ? null : date;
  }

  function publicDateLabel_(value) {
    if (/^\d{4}-\d{2}-\d{2}/.test(String(value || ''))) return formatDate(String(value).slice(0, 10));
    var date = publicDateValue_(value);
    return date ? formatDate(date) : '—';
  }

  function publicJobOrderTimeText_(value, fallback) {
    if (value === undefined || value === null || value === '') return fallback || '';
    var text = String(value).trim();
    var simpleTime = text.match(/^([01]\d|2[0-3]):([0-5]\d)$/);
    if (simpleTime) return simpleTime[1] + ':' + simpleTime[2];
    var dateTime = text.match(/T([01]\d|2[0-3]):([0-5]\d)(?::[0-5]\d(?:\.\d+)?)?/);
    if (dateTime) return dateTime[1] + ':' + dateTime[2];
    if (/^1899-12-(?:30|31)(?:$|\s)/.test(text)) return fallback || '—';
    return text || fallback || '';
  }

  function publicJakartaClockParts_() {
    var parts = new Intl.DateTimeFormat('en-GB', {
      timeZone:'Asia/Jakarta', year:'numeric', month:'2-digit', day:'2-digit',
      hour:'2-digit', minute:'2-digit', second:'2-digit', hourCycle:'h23'
    }).formatToParts(new Date());
    var values = {};
    parts.forEach(function(part) { if (part.type !== 'literal') values[part.type] = part.value; });
    return values;
  }

  function publicJobOrderMinutesUntilTarget_(finishDate, targetTime, nowParts) {
    var date = String(finishDate || '').match(/^(\d{4})-(\d{2})-(\d{2})$/);
    var time = publicJobOrderTimeText_(targetTime, '').match(/^([01]\d|2[0-3]):([0-5]\d)$/);
    if (!date || !time) return null;
    var now = nowParts || publicJakartaClockParts_();
    var deadlineMs = Date.UTC(Number(date[1]), Number(date[2]) - 1, Number(date[3]), Number(time[1]), Number(time[2]));
    var nowMs = Date.UTC(Number(now.year), Number(now.month) - 1, Number(now.day), Number(now.hour), Number(now.minute), Number(now.second));
    return (deadlineMs - nowMs) / 60000;
  }

  function publicJobOrderPriorityRank_(priority) {
    var ranks = { high:0, medium:1, low:2 };
    var rank = ranks[String(priority || 'medium').toLowerCase()];
    return rank === undefined ? 1 : rank;
  }

  function publicJobOrderDeadlineKey_(item) {
    var date = String(item && (item.finishDate || item.scheduledDate) || '').slice(0, 10);
    var time = publicJobOrderTimeText_(item && item.targetTime, '');
    if (!/^\d{4}-\d{2}-\d{2}$/.test(date)) date = '9999-12-31';
    if (!/^([01]\d|2[0-3]):([0-5]\d)$/.test(time)) time = '99:99';
    return date + 'T' + time;
  }

  function publicCompareJobOrders_(first, second) {
    return publicJobOrderPriorityRank_(first && first.priority) - publicJobOrderPriorityRank_(second && second.priority) ||
      publicJobOrderDeadlineKey_(first).localeCompare(publicJobOrderDeadlineKey_(second)) ||
      String(first && first.jobOrderNo || '').localeCompare(String(second && second.jobOrderNo || ''), 'id');
  }

  function updatePublicJobOrderAlarms_() {
    var monitor = document.getElementById('publicMonitor');
    if (document.hidden || !monitor || monitor.offsetParent === null) return;
    var host = document.getElementById('publicJobOrderList');
    if (!host) return;
    var now = publicJakartaClockParts_();
    host.querySelectorAll('.public-job-order-item').forEach(function(card) {
      var complete = card.getAttribute('data-job-order-complete') === 'true';
      var remaining = publicJobOrderMinutesUntilTarget_(card.getAttribute('data-job-order-finish-date'), card.getAttribute('data-job-order-target-time'), now);
      var alarm = !complete && remaining !== null && remaining <= 5;
      card.classList.toggle('job-order-alarm', alarm);
      var badge = card.querySelector('.job-order-status-badge');
      if (!badge) return;
      badge.classList.remove('safe', 'soon', 'late', 'blocked');
      if (alarm) {
        badge.classList.add('late');
        badge.innerHTML = '<i class="bi bi-alarm-fill"></i>' + (remaining <= 0 ? 'Lewat target' : 'Target ≤ 5 menit');
      } else {
        badge.classList.add(badge.getAttribute('data-normal-tone') || 'safe');
        badge.textContent = badge.getAttribute('data-normal-label') || '';
      }
    });
  }

  function publicSafeColor_(value) {
    var fallback = getComputedStyle(document.documentElement).getPropertyValue('--primary').trim() || '#0891b2';
    return /^#[0-9a-f]{6}$/i.test(String(value || '')) ? value : fallback;
  }

  function publicIsDone_(item) {
    return item && (item.status === 'done' || item.status === 'technical-complete' || item.status === 'closed');
  }

  function publicHealth_(item, endField) {
    var status = String(item && item.status || '').toLowerCase();
    if (status === 'blocked') return { tone: 'blocked', label: 'Terhambat', color: '#fb7185', icon: 'exclamation-octagon' };
    if (publicIsDone_(item)) return { tone: 'done', label: 'Selesai', color: '#94a3b8', icon: 'check-circle' };
    var due = publicDateValue_(item && item[endField || 'dueDate']);
    if (!due) return { tone: 'unscheduled', label: 'Jadwal belum diisi', color: '#94a3b8', icon: 'calendar-x' };
    var today = new Date(); today.setHours(0, 0, 0, 0);
    var dueDay = Date.UTC(due.getFullYear(), due.getMonth(), due.getDate());
    var todayDay = Date.UTC(today.getFullYear(), today.getMonth(), today.getDate());
    var days = Math.round((dueDay - todayDay) / 86400000);
    if (days < 0) return { tone: 'late', label: 'Terlambat', color: '#fb7185', icon: 'clock-history' };
    if (days <= 7) return { tone: 'soon', label: days === 0 ? 'Jatuh tempo hari ini' : '≤ ' + days + ' hari', color: '#fbbf24', icon: 'clock' };
    return { tone: 'safe', label: 'Aman', color: '#34d399', icon: 'shield-check' };
  }

  function publicAllItems_(projects) {
    var tasks = [], subtasks = [];
    (projects || []).forEach(function(project) {
      (project.tasks || []).forEach(function(task) {
        tasks.push(task);
        (task.subtasks || []).forEach(function(subtask) { subtasks.push(subtask); });
      });
    });
    return { tasks: tasks, subtasks: subtasks };
  }

  function publicWorkloadGroups_(projects) {
    var groupsByName = Object.create(null);
    (projects || []).forEach(function(project) {
      (project.tasks || []).forEach(function(task) {
        if (publicIsDone_(task)) return;
        var participants = Object.create(null);
        participants[String(task.assignee || '').trim() || 'Belum ditentukan'] = true;
        (task.subtasks || []).forEach(function(subtask) {
          var subtaskAssignee = String(subtask.assignee || '').trim();
          if (subtaskAssignee && !publicIsDone_(subtask)) participants[subtaskAssignee] = true;
        });
        Object.keys(participants).forEach(function(assignee) {
          var key = assignee.toLowerCase();
          if (!groupsByName[key]) groupsByName[key] = { name: assignee, tasks: 0, items: [] };
          var group = groupsByName[key];
          group.tasks++;
          group.items.push({
            title: task.title || 'Task',
            projectName: project.name || 'Project',
            projectColor: project.color || '#4361ee',
            dueDate: task.dueDate || '',
            status: task.status || 'todo',
            progress: Math.max(0, Math.min(100, Number(task.progress || 0)))
          });
        });
      });
    });
    return Object.keys(groupsByName).map(function(key) { return groupsByName[key]; }).sort(function(first, second) {
      if (first.name === 'Belum ditentukan' && second.name !== 'Belum ditentukan') return 1;
      if (second.name === 'Belum ditentukan' && first.name !== 'Belum ditentukan') return -1;
      if (first.items.length !== second.items.length) return second.items.length - first.items.length;
      return first.name.localeCompare(second.name, 'id');
    }).map(function(group) {
      group.items.sort(function(first, second) {
        var healthOrder = { late: 0, blocked: 0, soon: 1, safe: 2, unscheduled: 3, done: 4 };
        var firstHealth = healthOrder[publicHealth_(first, 'dueDate').tone];
        var secondHealth = healthOrder[publicHealth_(second, 'dueDate').tone];
        if (firstHealth !== secondHealth) return firstHealth - secondHealth;
        return String(first.dueDate || '9999-12-31').localeCompare(String(second.dueDate || '9999-12-31'));
      });
      return group;
    });
  }

  function renderPublicWorkload_(projects) {
    var host = document.getElementById('publicWorkloadList');
    var countLabel = document.getElementById('publicWorkloadCountLabel');
    if (!host) return;
    var groups = publicWorkloadGroups_(projects);
    var totalItems = groups.reduce(function(total, group) { return total + group.items.length; }, 0);
    if (countLabel) countLabel.textContent = groups.length + ' PIC · ' + totalItems + ' penugasan task utama aktif';
    if (!groups.length) {
      host.innerHTML = '<div class="public-empty"><i class="bi bi-people"></i>Belum ada task utama aktif yang dapat ditampilkan.</div>';
      return;
    }
    host.innerHTML = groups.map(function(group) {
      var initials = group.name === 'Belum ditentukan' ? '?' : getInitials(group.name);
      var workloadItems = group.items.map(function(item) {
        var health = publicHealth_(item, 'dueDate');
        var color = publicSafeColor_(item.projectColor);
        var progress = Math.max(0, Math.min(100, Number(item.progress || 0)));
        return '<article class="public-workload-item">' +
          '<div class="public-workload-item-top"><span class="public-work-kind">Task utama terkait</span><span class="public-health ' + health.tone + '"><i class="bi bi-' + health.icon + '"></i>' + escapeHtml(health.label) + '</span></div>' +
          '<div class="public-workload-title">' + escapeHtml(item.title) + '</div>' +
          '<div class="public-workload-item-meta"><span class="public-workload-project" title="' + escapeHtml(item.projectName) + '"><i class="bi bi-folder2-open" style="color:' + color + '"></i> ' + escapeHtml(item.projectName) + '</span><span class="public-workload-due">Target ' + publicDateLabel_(item.dueDate) + '</span></div>' +
          '<div class="public-workload-progress-row"><span>' + escapeHtml(formatStatus(item.status)) + '</span><div class="public-progress-track"><div class="public-progress-fill" style="width:' + progress + '%;background:' + health.color + '"></div></div><strong>' + Math.round(progress) + '%</strong></div>' +
        '</article>';
      }).join('');
      return '<article class="public-workload-card"><header class="public-workload-card-header"><span class="public-workload-avatar">' + escapeHtml(initials) + '</span><div class="public-workload-person"><h3>' + escapeHtml(group.name) + '</h3><small>' + group.tasks + ' task utama terkait</small></div><span class="public-health unscheduled">' + group.items.length + ' task</span></header><div class="public-workload-items">' + workloadItems + '</div></article>';
    }).join('');
  }

  function renderPublicJobOrders_() {
    var host = document.getElementById('publicJobOrderList');
    var countLabel = document.getElementById('publicJobOrderCountLabel');
    if (!host) return;
    var data = publicMonitorData_ || {};
    var records = Array.isArray(data.jobOrdersToday) ? data.jobOrdersToday : [];
    var nowMinutes = String(data.monitorTime || '').split(':').reduce(function(total, part, index) {
      return total + (Number(part || 0) * (index === 0 ? 60 : 1));
    }, 0);
    var groups = Object.create(null);
    records.forEach(function(item) {
      var name = String(item.assignee || 'Belum ditentukan');
      if (!groups[name]) groups[name] = { name:name, items:[] };
      groups[name].items.push(item);
    });
    var list = Object.keys(groups).map(function(key) { return groups[key]; });
    list.forEach(function(group) { group.items.sort(publicCompareJobOrders_); });
    list.sort(function(first, second) {
      return publicCompareJobOrders_(first.items[0], second.items[0]) || first.name.localeCompare(second.name, 'id');
    });
    var count = records.length;
    if (countLabel) countLabel.textContent = count + ' Job Order dipantau · ' + list.length + ' PIC · per ' + (data.monitorDate ? publicDateLabel_(data.monitorDate) : 'hari ini');
    if (!count) {
      host.innerHTML = '<div class="public-empty"><i class="bi bi-calendar2-check"></i>Belum ada Job Order yang masuk jadwal atau masih berjalan.</div>';
      return;
    }
    var statusLabels = { assigned:'Terjadwal', 'in-progress':'Berjalan', 'awaiting-job-approval':'Menunggu persetujuan', revision:'Perlu revisi', done:'Disetujui' };
    host.innerHTML = list.map(function(group) {
      var jobs = group.items.sort(publicCompareJobOrders_).map(function(item) {
        var progress = Math.max(0, Math.min(100, Number(item.progress || 0)));
        var target = publicJobOrderTimeText_(item.targetTime, '');
        var targetParts = target.split(':');
        var targetMinutes = targetParts.length === 2 ? Number(targetParts[0]) * 60 + Number(targetParts[1]) : null;
        var finishDate = String(item.finishDate || item.scheduledDate || '');
        var monitorDate = String(data.monitorDate || '');
        var isComplete = item.status === 'done' || (progress >= 100 && item.status !== 'revision');
        var remainingMinutes = publicJobOrderMinutesUntilTarget_(finishDate, target, publicJakartaClockParts_());
        var isAlarm = !isComplete && remainingMinutes !== null && remainingMinutes <= 5;
        var tone = 'safe';
        var label = statusLabels[item.status] || 'Terjadwal';
        if (item.status === 'done') tone = 'safe';
        else if (isComplete) tone = 'soon';
        else if (isAlarm) { tone = 'late'; label = remainingMinutes <= 0 ? 'Lewat target' : 'Target ≤ 5 menit'; }
        else if (item.status === 'revision') { tone = 'blocked'; label = 'Perlu revisi'; }
        else if (item.status === 'awaiting-job-approval') { tone = 'soon'; label = 'Menunggu persetujuan'; }
        else if (finishDate && monitorDate && finishDate < monitorDate) { tone = 'late'; label = 'Lewat target'; }
        else if (finishDate === monitorDate && targetMinutes !== null && targetMinutes < nowMinutes) { tone = 'late'; label = 'Lewat target'; }
        else if (finishDate === monitorDate && targetMinutes !== null && targetMinutes - nowMinutes <= 120) { tone = 'soon'; label = 'Target ≤ 2 jam'; }
        var color = tone === 'late' || tone === 'blocked' ? '#fb7185' : tone === 'soon' ? '#fbbf24' : '#34d399';
        var priorityLabels = { low:'Rendah', medium:'Normal', high:'Tinggi' };
        var priorityTone = item.priority === 'high' ? 'late' : item.priority === 'low' ? 'safe' : 'soon';
        var startTime = publicJobOrderTimeText_(item.startTime, 'fleksibel');
        var targetTime = publicJobOrderTimeText_(item.targetTime, 'jam belum ditentukan');
        var issued = item.issuedDate ? publicDateLabel_(item.issuedDate) + (item.issuedTime ? ' ' + item.issuedTime : '') : '—';
        return '<article class="public-workload-item public-job-order-item' + (item.status === 'done' ? ' job-order-complete' : '') + (isAlarm ? ' job-order-alarm' : '') + '" data-job-order-finish-date="' + escapeHtml(finishDate) + '" data-job-order-target-time="' + escapeHtml(target) + '" data-job-order-complete="' + (isComplete ? 'true' : 'false') + '"><div class="public-workload-item-top"><span class="public-work-kind">' + escapeHtml(item.jobOrderNo || 'Job Order') + '</span><span class="public-health ' + tone + ' job-order-status-badge" data-normal-tone="' + tone + '" data-normal-label="' + escapeHtml(label) + '">' + (isAlarm ? '<i class="bi bi-alarm-fill"></i>' : '') + escapeHtml(label) + '</span></div>' +
          '<div class="public-workload-title">' + escapeHtml(item.title || 'Job Order') + '</div>' +
          '<div class="public-workload-item-meta"><span class="public-workload-project"><i class="bi bi-person-badge"></i> Pemberi: ' + escapeHtml(item.issuedBy || '—') + '</span><span><i class="bi bi-calendar-plus"></i> Diberikan ' + escapeHtml(issued) + '</span></div>' +
          '<div class="public-workload-item-meta"><span><i class="bi bi-calendar-event"></i> Mulai ' + escapeHtml(publicDateLabel_(item.scheduledDate)) + ' · ' + escapeHtml(startTime) + '</span><span class="public-workload-due"><i class="bi bi-calendar-check"></i> Selesai ' + escapeHtml(publicDateLabel_(finishDate)) + ' · ' + escapeHtml(targetTime) + '</span></div>' +
          '<div class="public-workload-item-top mt-2"><span class="small text-muted">Prioritas</span><span class="public-health ' + priorityTone + '">' + escapeHtml(priorityLabels[item.priority] || 'Normal') + '</span></div>' +
          '<div class="public-workload-progress-row"><span>' + escapeHtml(statusLabels[item.status] || formatStatus(item.status || 'assigned')) + '</span><div class="public-progress-track"><div class="public-progress-fill" style="width:' + progress + '%;background:' + color + '"></div></div><strong>' + Math.round(progress) + '%</strong></div>' +
          '<div class="small text-muted mt-1">Persetujuan hasil: ' + escapeHtml(item.approver || '—') + '</div></article>';
      }).join('');
      var initials = group.name === 'Belum ditentukan' ? '?' : getInitials(group.name);
      return '<article class="public-workload-card"><header class="public-workload-card-header"><span class="public-workload-avatar">' + escapeHtml(initials) + '</span><div class="public-workload-person"><h3>' + escapeHtml(group.name) + '</h3><small>' + group.items.length + ' Job Order dipantau</small></div><span class="public-health unscheduled">' + group.items.length + ' item</span></header><div class="public-workload-items">' + jobs + '</div></article>';
    }).join('');
    updatePublicJobOrderAlarms_();
  }

  function renderPublicMonitor_() {
    var projects = publicMonitorData_ && Array.isArray(publicMonitorData_.projects) ? publicMonitorData_.projects : [];
    var list = document.getElementById('publicProjectList');
    var items = publicAllItems_(projects);
    var lateCount = items.tasks.concat(items.subtasks).filter(function(item) {
      return publicHealth_(item, 'dueDate').tone === 'late';
    }).length;
    document.getElementById('publicKpiProjects').textContent = projects.length;
    document.getElementById('publicKpiTasks').textContent = items.tasks.filter(function(item) { return !publicIsDone_(item); }).length;
    document.getElementById('publicKpiSubtasks').textContent = items.subtasks.length;
    document.getElementById('publicKpiLate').textContent = lateCount;
    document.getElementById('publicProjectCountLabel').textContent = projects.length + ' proyek aktif';
    renderPublicWorkload_(projects);
    renderPublicJobOrders_();
    if (!projects.length) {
      list.innerHTML = '<div class="public-empty"><i class="bi bi-folder2-open"></i>Tidak ada proyek yang sedang berjalan.</div>';
      document.getElementById('publicProjectFocus').innerHTML = '<div class="public-empty"><i class="bi bi-check2-circle"></i>Semua proyek sudah selesai atau belum dimulai.</div>';
      return;
    }
    publicSelectedProjectIndex_ = Math.max(0, Math.min(publicSelectedProjectIndex_, projects.length - 1));
    list.innerHTML = projects.map(function(project, index) {
      var health = publicHealth_(project, 'endDate');
      var color = publicSafeColor_(project.color);
      var taskCount = (project.tasks || []).length;
      return '<button type="button" class="public-project-card ' + (index === publicSelectedProjectIndex_ ? 'selected' : '') + '" style="--project-color:' + color + '" onclick="selectPublicProject_(' + index + ')">' +
        '<div class="public-project-name">' + escapeHtml(project.name) + '</div>' +
        '<div class="public-project-meta"><span>' + escapeHtml(formatStatus(project.status)) + ' · ' + taskCount + ' task</span><span class="public-health ' + health.tone + '"><i class="bi bi-' + health.icon + '"></i>' + escapeHtml(health.label) + '</span></div>' +
        '<div class="public-progress-track"><div class="public-progress-fill" style="width:' + Math.max(0, Math.min(100, Number(project.progress || 0))) + '%"></div></div>' +
        '<div class="public-project-meta"><span>' + escapeHtml(project.manager || 'PIC proyek belum ditentukan') + '</span><span>' + publicDateLabel_(project.endDate) + '</span></div>' +
        '</button>';
    }).join('');
    renderPublicProjectFocus_(projects[publicSelectedProjectIndex_]);
  }

  function selectPublicProject_(index) {
    var projects = publicMonitorData_ && publicMonitorData_.projects || [];
    if (!projects.length) return;
    publicSelectedProjectIndex_ = Math.max(0, Math.min(Number(index) || 0, projects.length - 1));
    publicManualPauseUntil_ = Date.now() + 45000;
    renderPublicMonitor_();
  }

  function renderPublicProjectFocus_(project) {
    var host = document.getElementById('publicProjectFocus');
    if (!project || !host) return;
    var health = publicHealth_(project, 'endDate');
    var progress = Math.max(0, Math.min(100, Number(project.progress || 0)));
    var allDates = [project.startDate, project.endDate];
    (project.tasks || []).forEach(function(task) {
      allDates.push(task.startDate, task.dueDate);
      (task.subtasks || []).forEach(function(subtask) { allDates.push(subtask.startDate, subtask.dueDate); });
    });
    var dateValues = allDates.map(publicDateValue_).filter(Boolean).map(function(date) { return Date.UTC(date.getFullYear(), date.getMonth(), date.getDate()); });
    var rangeStart = dateValues.length ? Math.min.apply(null, dateValues) : null;
    var rangeEnd = dateValues.length ? Math.max.apply(null, dateValues) : null;
    if (rangeStart !== null && rangeStart === rangeEnd) rangeEnd += 86400000;
    function gantt(item) {
      var start = publicDateValue_(item.startDate), end = publicDateValue_(item.dueDate);
      if (!start && !end) return '';
      start = start || end; end = end || start;
      if (!start || !end || rangeStart === null || rangeEnd === null) return '';
      var startOrdinal = Date.UTC(start.getFullYear(), start.getMonth(), start.getDate());
      var endOrdinal = Date.UTC(end.getFullYear(), end.getMonth(), end.getDate());
      var total = Math.max(86400000, rangeEnd - rangeStart + 86400000);
      var left = Math.max(0, Math.min(100, ((startOrdinal - rangeStart) / total) * 100));
      var width = Math.max(1, Math.min(100 - left, ((endOrdinal - startOrdinal + 86400000) / total) * 100));
      var itemHealth = publicHealth_(item, 'dueDate');
      return '<div class="public-gantt-track"><div class="public-gantt-bar" style="left:' + left + '%;width:' + width + '%;background:' + itemHealth.color + '"></div></div>';
    }
    function row(item, kind, depth) {
      var itemHealth = publicHealth_(item, 'dueDate');
      var itemProgress = Math.max(0, Math.min(100, Number(item.progress || 0)));
      var icon = kind === 'task' ? 'list-task' : 'diagram-3';
      return '<tr class="kind-' + kind + '"><td><div class="public-item-name" style="padding-left:' + Math.min(depth * 20, 100) + 'px"><i class="bi bi-' + icon + '"></i><span>' + escapeHtml(item.title || 'Task') + '</span></div>' + (kind === 'subtask' ? '<small style="display:block;padding-left:' + (Math.min(depth * 20, 100) + 26) + 'px;color:var(--gray);font-size:.66rem">Bobot relatif: ' + workflowUiSubtaskWeight_(item) + '</small>' : '') + '</td>' +
        '<td class="public-assignee">' + escapeHtml(item.assignee || 'Belum ditentukan') + '</td>' +
        '<td class="public-date-cell">' + publicDateLabel_(item.startDate) + ' → ' + publicDateLabel_(item.dueDate) + gantt(item) + '</td>' +
        '<td><span class="public-health ' + itemHealth.tone + '"><i class="bi bi-' + itemHealth.icon + '"></i>' + escapeHtml(itemHealth.label) + '</span><div class="public-status mt-1">' + escapeHtml(formatStatus(item.status)) + '</div></td>' +
        '<td><strong>' + Math.round(itemProgress) + '%</strong><div class="public-progress-track"><div class="public-progress-fill" style="width:' + itemProgress + '%;background:' + itemHealth.color + '"></div></div></td></tr>';
    }
    var rows = (project.tasks || []).map(function(task) {
      var html = row(task, 'task', 0);
      var childrenByParent = Object.create(null);
      (task.subtasks || []).forEach(function(subtask) {
        var parentId = subtask.parentSubtaskId || '';
        if (!childrenByParent[parentId]) childrenByParent[parentId] = [];
        childrenByParent[parentId].push(subtask);
      });
      var visited = Object.create(null);
      function branch(subtask, depth) {
        if (!subtask || visited[subtask.id]) return '';
        visited[subtask.id] = true;
        return row(subtask, 'subtask', depth) + (childrenByParent[subtask.id] || []).map(function(child) { return branch(child, depth + 1); }).join('');
      }
      var roots = childrenByParent[''] || [];
      roots.forEach(function(subtask) { html += branch(subtask, 1); });
      (task.subtasks || []).forEach(function(subtask) { if (!visited[subtask.id]) html += branch(subtask, 1); });
      return html;
    }).join('');
    var table = rows
      ? '<div class="public-table-scroll"><table class="public-timeline-table"><thead><tr><th>Task / Subtask</th><th>PIC</th><th>Jadwal · ' + publicDateLabel_(project.startDate) + ' – ' + publicDateLabel_(project.endDate) + '</th><th>Kondisi / Status</th><th>Progres</th></tr></thead><tbody>' + rows + '</tbody></table></div>'
      : '<div class="public-empty"><i class="bi bi-list-task"></i>Belum ada task yang dapat ditampilkan.</div>';
    host.innerHTML = '<div class="public-focus-header"><div class="public-focus-title-row"><h2 class="public-focus-title">' + escapeHtml(project.name) + '</h2><span class="public-health ' + health.tone + '"><i class="bi bi-' + health.icon + '"></i>' + escapeHtml(health.label) + '</span></div>' +
      '<div class="public-project-meta-grid"><span>Manager proyek: <strong>' + escapeHtml(project.manager || '—') + '</strong></span><span>Supervisor: <strong>' + escapeHtml(project.supervisor || '—') + '</strong></span><span>Periode: <strong>' + publicDateLabel_(project.startDate) + ' – ' + publicDateLabel_(project.endDate) + '</strong></span></div>' +
      '<div class="public-focus-progress"><div class="public-progress-track"><div class="public-progress-fill" style="width:' + progress + '%;background:' + health.color + '"></div></div><span class="public-focus-progress-value">' + Math.round(progress) + '%</span></div></div>' + table;
  }

  function initializePublicMonitor_(forceRefresh) {
    var savedTheme = 'dark';
    try { savedTheme = localStorage.getItem('projectFlowMonitorTheme') || 'dark'; } catch (e) {}
    setPublicTheme_(savedTheme, false);
    var clock = document.getElementById('publicClock');
    function updateClock() {
      var monitor = document.getElementById('publicMonitor');
      if (document.hidden || !monitor || monitor.offsetParent === null) return;
      if (clock) clock.textContent = new Date().toLocaleTimeString('id-ID', { timeZone:'Asia/Jakarta', hour: '2-digit', minute: '2-digit', second: '2-digit' });
    }
    updateClock();
    if (!window.atapPublicClockTimer) window.atapPublicClockTimer = window.setInterval(updateClock, 1000);
    if (!window.atapPublicJobOrderAlarmTimer) window.atapPublicJobOrderAlarmTimer = window.setInterval(updatePublicJobOrderAlarms_, 5000);
    // Refresh data monitor tidak perlu berjalan saat halaman berada di tab tersembunyi.
    if (!window.atapPublicRefreshTimer) window.atapPublicRefreshTimer = window.setInterval(function() {
      var monitor = document.getElementById('publicMonitor');
      if (!document.hidden && monitor && monitor.offsetParent !== null) loadPublicMonitorData_();
    }, 60000);
    if (!window.atapPublicScrollTimer) window.atapPublicScrollTimer = window.setInterval(function() {
      var monitor = document.getElementById('publicMonitor');
      var rotate = document.getElementById('publicAutoRotate');
      var scroller = document.querySelector('#publicProjectFocus .public-table-scroll');
      if (document.hidden || !monitor || monitor.offsetParent === null || !rotate || !rotate.checked || Date.now() < publicManualPauseUntil_ || !scroller || scroller.scrollHeight <= scroller.clientHeight + 10) return;
      var next = scroller.scrollTop + Math.max(240, Math.round(scroller.clientHeight * .7));
      scroller.scrollTop = next + scroller.clientHeight >= scroller.scrollHeight ? 0 : next;
    }, 6000);
    if (!window.atapPublicRotationTimer) window.atapPublicRotationTimer = window.setInterval(function() {
      var rotate = document.getElementById('publicAutoRotate');
      var monitor = document.getElementById('publicMonitor');
      var projects = publicMonitorData_ && publicMonitorData_.projects || [];
      if (document.hidden || !monitor || monitor.offsetParent === null || !rotate || !rotate.checked || projects.length < 2 || Date.now() < publicManualPauseUntil_) return;
      publicSelectedProjectIndex_ = (publicSelectedProjectIndex_ + 1) % projects.length;
      renderPublicMonitor_();
    }, 20000);
    loadPublicMonitorData_(forceRefresh === true);
  }
  
  function getInitials(name) {
    if (!name) return '?';
    return name.split(' ').map(n => n.charAt(0)).join('').substring(0, 2).toUpperCase();
  }
  function formatDate(dateStr) {
    if (!dateStr) return '-';
    const date = new Date(dateStr);
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'Mei', 'Jun', 'Jul', 'Ags', 'Sep', 'Okt', 'Nov', 'Des'];
    return date.getDate() + ' ' + months[date.getMonth()] + ' ' + date.getFullYear();
  }
  function formatStatus(status) {
    const map = {
      'proposed': 'Usulan',
      'pending-approval': 'Status Lama · Tanpa Approval',
      'ready': 'Siap Dieksekusi',
      'planning': 'Planning',
      'in-progress': 'In Progress',
      'blocked': 'Terhambat',
      'technical-complete': 'Selesai Teknis',
      'closed': 'Ditutup Administratif',
      'archived': 'Diarsipkan',
      'on-hold': 'On Hold',
      'completed': 'Completed',
      'todo': 'To Do',
      'review': 'Review',
      'done': 'Done'
    };
    return map[status] || status;
  }
  function escapeHtml(str) {
    if (str === null || str === undefined) return '';
    return String(str).replace(/[&<>"']/g, function(m) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[m];
    });
  }
  function workflowUiSubtaskWeight_(item) {
    var value = Number(item && item.weight);
    return Number.isInteger(value) && value >= 1 && value <= 100 ? value : 1;
  }
