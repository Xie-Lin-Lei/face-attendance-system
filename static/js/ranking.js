(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  let period = 'month';
  let anchor = '';        // 当前周期内任意一天（YYYY-MM-DD）
  let currentData = null;

  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => (
      { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
    ));
  }

  function pad(n) { return String(n).padStart(2, '0'); }
  function fmtDate(d) { return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()); }
  const TODAY = fmtDate(new Date());
  anchor = TODAY;

  // ---------- 初始化班级下拉 ----------
  async function loadClasses() {
    try {
      const res = await fetch('/api/employees');
      const data = await res.json();
      if (!data.ok) return;
      const classes = new Set();
      data.employees.forEach(function (e) { if (e.class_name) classes.add(e.class_name); });
      const sel = $('classFilter');
      Array.from(classes).sort().forEach(function (c) {
        const opt = document.createElement('option');
        opt.value = c;
        opt.textContent = c;
        sel.appendChild(opt);
      });
    } catch (e) { /* ignore */ }
  }

  function rateClass(rate) {
    if (rate >= 90) return '';
    return rate < 60 ? 'low' : 'mid';
  }

  // ---------- 加载排行 ----------
  async function loadRanking() {
    const params = new URLSearchParams();
    params.set('period', period);
    params.set('date', anchor);
    if ($('classFilter').value) params.set('class_name', $('classFilter').value);
    try {
      const res = await fetch('/api/ranking?' + params.toString());
      const data = await res.json();
      if (!data.ok) return;
      currentData = data;
      renderPeriod(data.period);
      renderPodium(data.items);
      renderTable(data.items, data.total);
      renderSummary(data);
    } catch (e) {
      $('rankBody').innerHTML = '<tr class="empty-row"><td colspan="9">加载失败，请确认考勤服务正在运行</td></tr>';
    }
  }

  function renderPeriod(p) {
    $('periodLabel').innerHTML = esc(p.label) + ' <span class="range">' + esc(p.range_text) + '</span>' +
      (p.is_current ? ' <span class="badge badge-green">本期</span>' : '');
    $('btnPrev').disabled = false;
    $('btnNext').disabled = !p.next_anchor;
    $('btnCurrent').disabled = !!p.is_current;
  }

  function renderSummary(data) {
    const t = data.totals;
    $('rankTitle').textContent = '人员考勤排行 · ' + data.period.label;
    $('rankSummary').textContent = '共 ' + data.total + ' 人 · 整体出勤率 ' + t.attendance_rate + '%（' +
      t.present_days + ' / ' + t.expected_days + ' 人天）';
  }

  function renderPodium(items) {
    const box = $('podium');
    const top = items.slice(0, 3);
    if (!top.length) {
      box.hidden = true;
      box.innerHTML = '';
      return;
    }
    box.hidden = false;
    box.innerHTML = top.map(function (it) {
      const rc = rateClass(it.attendance_rate);
      return '<div class="podium-card p' + it.rank + '">' +
        '<div class="podium-medal">' + it.rank + '</div>' +
        '<div class="podium-name">' + esc(it.name) + '</div>' +
        '<div class="podium-class">' + esc(it.class_name || '未分班') + '</div>' +
        '<div class="podium-rate' + (rc === 'low' ? ' low' : '') + '">' + it.attendance_rate +
        '<span class="unit">%</span></div>' +
        '<div class="podium-sub">实际出勤 ' + it.present_days + ' / ' + it.expected_days + ' 天' +
        (it.late_count > 0 ? ' · 迟到 ' + it.late_count + ' 次' : '') + '</div>' +
        '</div>';
    }).join('');
  }

  function renderTable(items, total) {
    const tbody = $('rankBody');
    if (!items.length) {
      tbody.innerHTML = '<tr class="empty-row"><td colspan="9">该周期内暂无人员数据（请检查班级筛选或先在「人员管理」添加人员）</td></tr>';
      return;
    }
    tbody.innerHTML = items.map(function (it) {
      const rankCls = it.rank <= 3 ? ' r' + it.rank : '';
      const fillCls = rateClass(it.attendance_rate);
      const lateStyle = it.late_count > 0 ? ' style="color:var(--orange);font-weight:600"' : '';
      const earlyStyle = it.early_count > 0 ? ' style="color:var(--orange);font-weight:600"' : '';
      const absentStyle = it.absent_days > 0 ? ' style="color:var(--red);font-weight:600"' : '';
      return '<tr>' +
        '<td><span class="rank-badge' + rankCls + '">' + it.rank + '</span></td>' +
        '<td>' + esc(it.class_name) + '</td>' +
        '<td>' + esc(it.name) + '</td>' +
        '<td class="num">' + it.expected_days + '</td>' +
        '<td class="num">' + it.present_days + '</td>' +
        '<td class="num"><div class="rate-cell"><span>' + it.attendance_rate + '%</span>' +
        '<div class="rate-track"><div class="rate-fill ' + fillCls + '" style="width:' +
        Math.max(0, Math.min(100, it.attendance_rate)) + '%"></div></div></div></td>' +
        '<td class="num"' + lateStyle + '>' + it.late_count + '</td>' +
        '<td class="num"' + earlyStyle + '>' + it.early_count + '</td>' +
        '<td class="num"' + absentStyle + '>' + it.absent_days + '</td>' +
        '</tr>';
    }).join('');
  }

  // ---------- 事件 ----------
  $('periodTabs').addEventListener('click', function (e) {
    const btn = e.target.closest ? e.target.closest('.seg-btn') : null;
    if (!btn) return;
    const p = btn.getAttribute('data-period');
    if (!p || p === period) return;
    period = p;
    document.querySelectorAll('#periodTabs .seg-btn').forEach(function (b) {
      b.classList.toggle('active', b === btn);
    });
    loadRanking();
  });

  $('classFilter').addEventListener('change', loadRanking);

  $('btnPrev').addEventListener('click', function () {
    if (currentData && currentData.period.prev_anchor) {
      anchor = currentData.period.prev_anchor;
      loadRanking();
    }
  });
  $('btnNext').addEventListener('click', function () {
    if (currentData && currentData.period.next_anchor) {
      anchor = currentData.period.next_anchor;
      loadRanking();
    }
  });
  $('btnCurrent').addEventListener('click', function () {
    anchor = TODAY;
    loadRanking();
  });

  loadClasses().then(loadRanking);
})();
