(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const video = $('video');
  const canvas = $('canvas');
  const camLoading = $('camLoading');
  const camStatus = $('camStatus');
  const btnCapture = $('btnCapture');
  const resultCard = $('resultCard');
  const resultPlaceholder = $('resultPlaceholder');
  const resultContent = $('resultContent');

  const WEEKDAYS = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
  let cameraReady = false;
  let busy = false;
  let resetTimer = null;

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

  // ---------- 时钟 ----------
  function pad(n) { return String(n).padStart(2, '0'); }
  function tick() {
    const d = new Date();
    $('clock').textContent = pad(d.getHours()) + ':' + pad(d.getMinutes()) + ':' + pad(d.getSeconds());
    $('clockDate').textContent = d.getFullYear() + '年' + (d.getMonth() + 1) + '月' + d.getDate() + '日 ' + WEEKDAYS[d.getDay()];
  }
  setInterval(tick, 1000);
  tick();

  // ---------- 提示音 ----------
  let audioCtx = null;
  function beep(ok) {
    try {
      audioCtx = audioCtx || new (window.AudioContext || window.webkitAudioContext)();
      const now = audioCtx.currentTime;
      const tones = ok
        ? [[880, 0, 0.12], [1175, 0.14, 0.16]]
        : [[300, 0, 0.18], [220, 0.2, 0.24]];
      tones.forEach(function (t) {
        const osc = audioCtx.createOscillator();
        const gain = audioCtx.createGain();
        osc.type = 'sine';
        osc.frequency.value = t[0];
        gain.gain.setValueAtTime(0.0001, now + t[1]);
        gain.gain.exponentialRampToValueAtTime(0.16, now + t[1] + 0.02);
        gain.gain.exponentialRampToValueAtTime(0.0001, now + t[1] + t[2]);
        osc.connect(gain);
        gain.connect(audioCtx.destination);
        osc.start(now + t[1]);
        osc.stop(now + t[1] + t[2] + 0.02);
      });
    } catch (e) { /* 忽略音频错误 */ }
  }

  // ---------- 摄像头 ----------
  async function startCamera() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      camLoading.textContent = '当前浏览器不支持摄像头访问，请更换浏览器后重试';
      camStatus.textContent = '摄像头不可用';
      camStatus.className = 'pill pill-warn';
      return;
    }
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        video: { width: { ideal: 1280 }, height: { ideal: 960 }, facingMode: 'user' },
        audio: false
      });
      video.srcObject = stream;
      try { await video.play(); } catch (e) { /* ignore */ }
      cameraReady = true;
      camLoading.classList.add('hidden');
      camStatus.textContent = '摄像头已就绪';
      camStatus.className = 'pill pill-ok';
      btnCapture.disabled = false;
    } catch (err) {
      const reason = (err && err.name === 'NotAllowedError') ? '未授权摄像头权限' : '未检测到摄像头或被占用';
      camLoading.textContent = '无法访问摄像头（' + reason + '），请检查摄像头后刷新页面重试';
      camStatus.textContent = '摄像头不可用';
      camStatus.className = 'pill pill-warn';
      btnCapture.disabled = true;
    }
  }
  startCamera();

  // ---------- 结果展示 ----------
  function showLoading() {
    clearTimeout(resetTimer);
    resultCard.className = 'card result-card';
    resultPlaceholder.hidden = true;
    resultContent.hidden = false;
    resultContent.innerHTML = '<div class="result-loading"><div class="spinner"></div>正在识别，请稍候…</div>';
  }

  function resetResult() {
    clearTimeout(resetTimer);
    resultCard.className = 'card result-card';
    resultContent.hidden = true;
    resultContent.innerHTML = '';
    resultPlaceholder.hidden = false;
  }

  function todaySummaryText(data) {
    const inTxt = data.check_in ? data.check_in.slice(0, 5) : '--';
    const outTxt = data.check_out ? data.check_out.slice(0, 5) : '--';
    return '今日签到 ' + inTxt + ' · 签退 ' + outTxt;
  }

  function renderResult(data) {
    clearTimeout(resetTimer);
    resultPlaceholder.hidden = true;
    resultContent.hidden = false;

    if (data.ok) {
      const isNormal = data.status === 'normal';
      resultCard.className = 'card result-card ' + (isNormal ? 'ok' : 'warn');
      const badgeText = data.action_text + '成功' + (isNormal ? '' : ' · ' + data.status_text);
      let html = '';
      html += '<div class="result-badge ' + (isNormal ? 'ok' : 'warn') + '">✓ ' + esc(badgeText) + '</div>';
      html += '<div class="result-name">' + esc(data.name) + '</div>';
      html += '<div class="result-meta">' + esc(data.class_name || '') + '</div>';
      html += '<div class="result-time">' + esc(data.check_time) + '</div>';
      html += '<div class="result-tags">' +
              (data.slot_label ? '<span class="badge badge-blue">' + esc(data.slot_label) + '</span>' : '') +
              badgeHtml(data.status, data.status_text) +
              '<span class="badge badge-gray">相似度 ' + Number(data.similarity || 0).toFixed(2) + '</span></div>';
      html += '<div class="result-msg">' + esc(data.message) + '</div>';
      html += '<div class="result-foot"><span>' + esc(todaySummaryText(data)) + '</span>' +
              '<button class="btn btn-ghost btn-sm" id="btnReset">继续下一位</button></div>';
      resultContent.innerHTML = html;
    } else if (data.code === 'done') {
      resultCard.className = 'card result-card warn';
      let html = '';
      html += '<div class="result-badge warn">今日已完成</div>';
      if (data.name) {
        html += '<div class="result-name">' + esc(data.name) + '</div>';
        html += '<div class="result-meta">' + esc(data.class_name || '') + '</div>';
      }
      html += '<div class="result-msg">' + esc(data.message) + '</div>';
      html += '<div class="result-foot">' + (data.name ? '<span>' + esc(todaySummaryText(data)) + '</span>' : '') +
              '<button class="btn btn-ghost btn-sm" id="btnReset">继续下一位</button></div>';
      resultContent.innerHTML = html;
    } else {
      resultCard.className = 'card result-card fail';
      let html = '';
      html += '<div class="result-badge fail">✕ 识别失败</div>';
      html += '<div class="result-msg" style="font-size:15px;margin:10px 0 12px">' + esc(data.message || '识别失败，请重试') + '</div>';
      html += '<div class="result-foot">' +
              (data.similarity != null ? '<span>相似度 ' + Number(data.similarity).toFixed(2) + '</span>' : '') +
              '<button class="btn btn-ghost btn-sm" id="btnReset">重新签到</button></div>';
      resultContent.innerHTML = html;
    }

    // 自动收起结果，回到待机时钟（12 秒）
    resetTimer = setTimeout(resetResult, 12000);
  }

  resultContent.addEventListener('click', function (e) {
    if (e.target && e.target.id === 'btnReset') resetResult();
  });

  // ---------- 提交识别 ----------
  async function sendCheckin(blob, filename, source) {
    if (busy) return;
    busy = true;
    btnCapture.disabled = true;
    showLoading();
    const fd = new FormData();
    fd.append('file', blob, filename || 'capture.jpg');
    fd.append('source', source || 'camera');
    try {
      const res = await fetch('/api/checkin', { method: 'POST', body: fd });
      const data = await res.json();
      renderResult(data);
      beep(!!data.ok);
    } catch (err) {
      renderResult({ ok: false, message: '网络异常，请确认考勤系统服务正在运行' });
      beep(false);
    } finally {
      busy = false;
      btnCapture.disabled = !cameraReady;
      refreshToday();
    }
  }

  btnCapture.addEventListener('click', function () {
    if (!cameraReady || !video.videoWidth || busy) return;
    const vw = video.videoWidth;
    const vh = video.videoHeight;
    // 居中裁剪为 4:3 再缩放到 640x480
    let sw = vw, sh = vh, sx = 0, sy = 0;
    if (vw / vh > 4 / 3) { sw = vh * 4 / 3; sx = (vw - sw) / 2; }
    else { sh = vw * 3 / 4; sy = (vh - sh) / 2; }
    canvas.width = 640;
    canvas.height = 480;
    const ctx = canvas.getContext('2d');
    ctx.drawImage(video, sx, sy, sw, sh, 0, 0, 640, 480);
    canvas.toBlob(function (blob) {
      if (blob) sendCheckin(blob, 'capture_' + Date.now() + '.jpg', 'camera');
    }, 'image/jpeg', 0.9);
  });

  // ---------- 今日考勤 ----------
  async function refreshToday() {
    try {
      const res = await fetch('/api/today');
      const data = await res.json();
      if (!data.ok) return;
      const s = data.stats;
      $('stTotal').textContent = s.total;
      $('stIn').textContent = s.signed_in;
      $('stOut').textContent = s.signed_out;
      $('stLate').textContent = s.late;
      $('todayDate').textContent = s.date + ' ' + s.weekday + (s.is_workday ? '' : '（非工作日）');
      const tbody = $('todayBody');
      if (!data.items.length) {
        tbody.innerHTML = '<tr class="empty-row"><td colspan="5">尚未录入人员，请先到「人员管理」添加</td></tr>';
        return;
      }
      tbody.innerHTML = data.items.map(function (it) {
        return '<tr>' +
          '<td>' + esc(it.class_name) + '</td>' +
          '<td>' + esc(it.name) + '</td>' +
          '<td>' + (it.check_in ? esc(it.check_in.slice(0, 5)) : '<span class="muted">--</span>') + '</td>' +
          '<td>' + (it.check_out ? esc(it.check_out.slice(0, 5)) : '<span class="muted">--</span>') + '</td>' +
          '<td>' + badgeHtml(it.status, it.status_text) + (it.slot_label ? ' <span class="muted small">' + esc(it.slot_label) + '</span>' : '') + '</td>' +
          '</tr>';
      }).join('');
    } catch (e) { /* 静默失败，稍后自动重试 */ }
  }
  refreshToday();
  setInterval(refreshToday, 20000);
  document.addEventListener('visibilitychange', function () {
    if (!document.hidden) refreshToday();
  });
})();
