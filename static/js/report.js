(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  let currentData = null;
  let activeTab = 'detail';

  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => (
      { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
    ));
  }

  function badgeHtml(status, text) {
    let cls = 'badge-gray';
    if (status === 'normal') cls = 'badge-green';
    else if (status === 'late' || status === 'early' || status === 'late+early') cls = 'badge-orange';
    else if (status === 'absent') cls = 'badge-red';
    else if (String(status).indexOf('pending') === 0) cls = 'badge-blue';
    return '<span class="badge ' + cls + '">' + esc(text) + '</span>';
  }

  function pad(n) { return String(n).padStart(2, '0'); }
  function fmtDate(d) { return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()); }

  // 初始化默认日期：本月 1 日 ~ 今天
  const today = new Date();
  $('dateFrom').value = fmtDate(new Date(today.getFullYear(), today.getMonth(), 1));
  $('dateTo').value = fmtDate(today);

  // ---------- 下拉选项 ----------
  async function loadEmployees() {
    try {
      const res = await fetch('/api/employees');
      const data = await res.json();
      if (!data.ok) return;
      const classes = new Set();
      const empSel = $('empFilter');
      data.employees.forEach(function (e) {
        if (e.class_name) classes.add(e.class_name);
        const opt = document.createElement('option');
        opt.value = e.subject;
        opt.textContent = e.name + (e.class_name ? '（' + e.class_name + '）' : '');
        empSel.appendChild(opt);
      });
      const classSel = $('classFilter');
      Array.from(classes).sort().forEach(function (c) {
        const opt = document.createElement('option');
        opt.value = c;
        opt.textContent = c;
        classSel.appendChild(opt);
      });
    } catch (e) { /* ignore */ }
  }

  function buildQuery(extra) {
    const params = new URLSearchParams();
    params.set('date_from', $('dateFrom').value);
    params.set('date_to', $('dateTo').value);
    if ($('classFilter').value) params.set('class_name', $('classFilter').value);
    if ($('empFilter').value) params.set('subject', $('empFilter').value);
    if (extra) Object.keys(extra).forEach(function (k) { params.set(k, extra[k]); });
    return params.toString();
  }

  // ---------- 加载报表 ----------
  async function loadReport() {
    const q = buildQuery();
    try {
      const res = await fetch('/api/report?' + q);
      const data = await res.json();
      if (!data.ok) return;
      currentData = data;
      renderStats(data.totals);
      renderDetail(data.detail);
      renderSummary(data.summary);
    } catch (e) {
      $('detailBody').innerHTML = '<tr class="empty-row"><td colspan="6">加载失败，请确认考勤服务正在运行</td></tr>';
    }
  }

  function renderStats(t) {
    $('sumExpected').textContent = t.expected_days;
    $('sumPresent').textContent = t.present_days;
    $('sumRate').textContent = t.attendance_rate;
    $('sumLate').textContent = t.late_count;
    $('sumEarly').textContent = t.early_count;
    $('sumAbsent').textContent = t.absent_days;
  }

  function renderDetail(detail) {
    const tbody = $('detailBody');
    if (!detail.length) {
      tbody.innerHTML = '<tr class="empty-row"><td colspan="6">该条件下暂无考勤数据（请检查日期范围或是否已录入人员）</td></tr>';
      return;
    }
    tbody.innerHTML = detail.map(function (r) {
      const nameTxt = esc(r.name) + (r.deleted ? ' <span class="muted small">(已删除)</span>' : '');
      return '<tr>' +
        '<td>' + esc(r.class_name) + '</td>' +
        '<td>' + nameTxt + '</td>' +
        '<td>' + (r.check_in ? esc(r.check_in) : '<span class="muted">--</span>') + '</td>' +
        '<td>' + (r.check_out ? esc(r.check_out) : '<span class="muted">--</span>') + '</td>' +
        '<td>' + badgeHtml(r.status, r.status_text) + (r.slot_label ? ' <span class="muted small">' + esc(r.slot_label) + '</span>' : '') + '</td>' +
        '<td class="num">' + (r.similarity != null ? Number(r.similarity).toFixed(2) : '<span class="muted">--</span>') + '</td>' +
        '</tr>';
    }).join('');
  }

  function renderSummary(summary) {
    const tbody = $('summaryBody');
    if (!summary.length) {
      tbody.innerHTML = '<tr class="empty-row"><td colspan="10">该条件下暂无人员数据</td></tr>';
      return;
    }
    tbody.innerHTML = summary.map(function (s) {
      const nameTxt = esc(s.name) + (s.deleted ? ' <span class="muted small">(已删除)</span>' : '');
      const lateCls = s.late_count > 0 ? ' style="color:var(--orange);font-weight:600"' : '';
      const earlyCls = s.early_count > 0 ? ' style="color:var(--orange);font-weight:600"' : '';
      const absentCls = s.absent_days > 0 ? ' style="color:var(--red);font-weight:600"' : '';
      const rateCls = s.attendance_rate >= 90 ? ' style="color:var(--green);font-weight:600"' : (s.attendance_rate < 60 ? ' style="color:var(--red);font-weight:600"' : '');
      return '<tr>' +
        '<td>' + esc(s.class_name) + '</td>' +
        '<td>' + nameTxt + '</td>' +
        '<td class="num">' + s.expected_days + '</td>' +
        '<td class="num">' + s.present_days + '</td>' +
        '<td class="num"' + rateCls + '>' + s.attendance_rate + '%</td>' +
        '<td class="num"' + lateCls + '>' + s.late_count + '</td>' +
        '<td class="num"' + earlyCls + '>' + s.early_count + '</td>' +
        '<td class="num">' + s.missing_out_count + '</td>' +
        '<td class="num"' + absentCls + '>' + s.absent_days + '</td>' +
        '<td>' + (s.avg_check_in ? esc(s.avg_check_in) : '<span class="muted">--</span>') + '</td>' +
        '</tr>';
    }).join('');
  }

  // ---------- Tab 切换 ----------
  function setTab(tab) {
    activeTab = tab;
    $('tabDetail').classList.toggle('active', tab === 'detail');
    $('tabSummary').classList.toggle('active', tab === 'summary');
    $('detailWrap').hidden = tab !== 'detail';
    $('summaryWrap').hidden = tab !== 'summary';
    $('tableTitle').textContent = tab === 'detail' ? '每日考勤明细' : '人员考勤汇总';
  }
  $('tabDetail').addEventListener('click', function () { setTab('detail'); });
  $('tabSummary').addEventListener('click', function () { setTab('summary'); });

  // ---------- 事件：筛选条件变化时自动刷新 ----------
  $('dateFrom').addEventListener('change', loadReport);
  $('dateTo').addEventListener('change', loadReport);
  $('classFilter').addEventListener('change', loadReport);
  $('empFilter').addEventListener('change', loadReport);
  $('btnExportDetail').addEventListener('click', function () {
    window.location.href = '/api/report/export?' + buildQuery({ type: 'detail' });
  });
  $('btnExportSummary').addEventListener('click', function () {
    window.location.href = '/api/report/export?' + buildQuery({ type: 'summary' });
  });

  loadEmployees().then(loadReport);
})();
