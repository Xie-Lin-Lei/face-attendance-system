(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const video = $('video');
  const canvas = $('canvas');
  const camLoading = $('camLoading');
  const camStatus = $('camStatus');
  const scanBar = $('scanBar');
  const scanHint = $('scanHint');
  const resultCard = $('resultCard');
  const resultPlaceholder = $('resultPlaceholder');
  const resultContent = $('resultContent');

  const WEEKDAYS = ['星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六'];
  const SCAN_INTERVAL = 1500;      // 自动识别间隔（毫秒）
  const RESULT_HOLD_MS = 12000;    // 识别结果停留时长，之后自动回到待机继续识别
  const SLOW_INTERVAL = 5000;      // 非打卡时段等情况下的降频间隔（毫秒）

  let cameraReady = false;
  let scanning = false;
  let resultVisible = false;
  let resultTimer = null;
  let scanTimer = null;
  let lastDone = {};               // 同一人“今日已完成”提示的节流记录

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

  // ---------- 自动识别状态条 ----------
  // kind: '' 识别中 / 'warn' 提示 / 'ok' 已打卡 / 'paused' 结果展示中
  function setScanState(text, kind) {
    if (scanHint.textContent !== text) scanHint.textContent = text;
    scanBar.className = 'auto-scan-bar' + (kind ? ' ' + kind : '');
  }

  function scheduleScan(delay) {
    clearTimeout(scanTimer);
    scanTimer = setTimeout(autoScan, delay);
  }

  // ---------- 摄像头 ----------
  async function startCamera() {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      camLoading.textContent = '当前浏览器不支持摄像头访问，请更换浏览器后重试';
      camStatus.textContent = '摄像头不可用';
      camStatus.className = 'pill pill-warn';
      setScanState('摄像头不可用，无法自动识别', 'warn');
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
      setScanState('自动识别中，请正对摄像头…', '');
      scheduleScan(300);
    } catch (err) {
      const reason = (err && err.name === 'NotAllowedError') ? '未授权摄像头权限' : '未检测到摄像头或被占用';
      camLoading.textContent = '无法访问摄像头（' + reason + '），请检查摄像头后刷新页面重试';
      camStatus.textContent = '摄像头不可用';
      camStatus.className = 'pill pill-warn';
      setScanState('摄像头不可用，无法自动识别', 'warn');
    }
  }
  startCamera();

  // ---------- 结果展示 ----------
  function resetResult() {
    clearTimeout(resultTimer);
    resultTimer = null;
    resultVisible = false;
    resultCard.className = 'card result-card';
    resultContent.hidden = true;
    resultContent.innerHTML = '';
    resultPlaceholder.hidden = false;
    if (cameraReady) {
      setScanState('自动识别中，请正对摄像头…', '');
      scheduleScan(300);
    }
  }

  function todaySummaryText(data) {
    const inTxt = data.check_in ? data.check_in.slice(0, 5) : '--';
    const outTxt = data.check_out ? data.check_out.slice(0, 5) : '--';
    return '今日签到 ' + inTxt + ' · 签退 ' + outTxt;
  }

  function renderResult(data) {
    clearTimeout(resultTimer);
    resultVisible = true;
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
      resultVisible = false;
      resultPlaceholder.hidden = false;
      resultContent.hidden = true;
      resultContent.innerHTML = '';
      return;
    }

    setScanState('识别完成，稍后自动继续下一位…', 'paused');
    // 结果自动收起，回到待机时钟并恢复自动识别（12 秒）
    resultTimer = setTimeout(resetResult, RESULT_HOLD_MS);
  }

  resultContent.addEventListener('click', function (e) {
    if (e.target && e.target.id === 'btnReset') resetResult();
  });

  // ---------- 自动抓帧 + 提交识别 ----------
  function captureBlob() {
    return new Promise(function (resolve) {
      if (!cameraReady || !video.videoWidth || !video.videoHeight) { resolve(null); return; }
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
      canvas.toBlob(function (blob) { resolve(blob || null); }, 'image/jpeg', 0.9);
    });
  }

  // 处理一次识别响应，返回下一次扫描的延迟（毫秒）
  function handleScanData(data) {
    if (data.ok) {
      renderResult(data);
      beep(true);
      refreshToday();
      return SCAN_INTERVAL;
    }
    switch (data.code) {
      case 'done': {
        const key = (data.name || '') + '|' + (data.class_name || '');
        const now = Date.now();
        if (!lastDone[key] || now - lastDone[key] > 60000) {
          lastDone[key] = now;
          renderResult(data);
          beep(false);
          refreshToday();
        } else {
          setScanState((data.name || '该人员') + ' 今日已完成签到签退', 'ok');
        }
        return SCAN_INTERVAL;
      }
      case 'duplicate':
        setScanState((data.name || '该人员') + ' 已打卡，无需重复', 'ok');
        return 2500;
      case 'no_face':
        setScanState('等待识别（请正对摄像头）', '');
        return SCAN_INTERVAL;
      case 'multi_face':
        setScanState('画面中有多张人脸，请一人一人签到', 'warn');
        return 2200;
      case 'no_match':
        setScanState('未匹配到已登记人员，请先在「人员管理」录入人脸', 'warn');
        return 2200;
      case 'low_similarity':
        setScanState('识别相似度不足，请靠近摄像头或调整光线', 'warn');
        return 2200;
      case 'unknown':
        setScanState('识别到未登记人员，请先在「人员管理」录入', 'warn');
        return 2200;
      case 'out_of_window':
      case 'missing_window':
        setScanState(data.message || '当前不在打卡时段内', 'warn');
        return SLOW_INTERVAL;
      case 'no_slots':
        setScanState(data.message || '尚未配置考勤时间段，请到「系统设置」中设置', 'warn');
        return 8000;
      case 'service_down':
      case 'cf_error':
        setScanState(data.message || '无法连接人脸识别服务，请确认 CompreFace 已启动', 'warn');
        return 3000;
      default:
        setScanState(data.message || '识别失败，正在重试…', 'warn');
        return 2000;
    }
  }

  async function autoScan() {
    if (!cameraReady || resultVisible || document.hidden || scanning) {
      if (cameraReady && !resultVisible && !document.hidden) scheduleScan(600);
      return;
    }
    if (!video.videoWidth || !video.videoHeight) {
      scheduleScan(600);
      return;
    }
    scanning = true;
    let delay = SCAN_INTERVAL;
    try {
      const blob = await captureBlob();
      if (!blob) {
        scanning = false;
        scheduleScan(600);
        return;
      }
      const fd = new FormData();
      fd.append('file', blob, 'auto_' + Date.now() + '.jpg');
      fd.append('source', 'camera');
      const res = await fetch('/api/checkin', { method: 'POST', body: fd });
      const data = await res.json();
      setScanState('自动识别中，请正对摄像头…', '');
      delay = handleScanData(data);
    } catch (err) {
      setScanState('连接考勤服务失败，正在重试…', 'warn');
      delay = 3000;
    } finally {
      scanning = false;
      if (!resultVisible && cameraReady && !document.hidden) scheduleScan(delay);
    }
  }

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
    if (!document.hidden) {
      refreshToday();
      if (cameraReady && !resultVisible) scheduleScan(300);
    }
  });
})();
