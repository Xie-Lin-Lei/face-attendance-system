(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);
  let employees = [];
  let editingId = null;
  let faceEmpId = null;
  let pendingFiles = [];

  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, (c) => (
      { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]
    ));
  }

  function toast(msg, type) {
    const wrap = $('toastWrap');
    const div = document.createElement('div');
    div.className = 'toast ' + (type || '');
    div.textContent = msg;
    wrap.appendChild(div);
    setTimeout(function () {
      div.style.transition = 'opacity .3s';
      div.style.opacity = '0';
      setTimeout(function () { div.remove(); }, 320);
    }, 3200);
  }

  // ---------- 列表 ----------
  async function loadEmployees() {
    try {
      const res = await fetch('/api/employees');
      const data = await res.json();
      if (!data.ok) return;
      employees = data.employees;
      renderTable();
    } catch (e) {
      $('empBody').innerHTML = '<tr class="empty-row"><td colspan="5">加载失败，请确认考勤服务正在运行</td></tr>';
    }
  }

  function renderTable() {
    const kw = ($('searchInput').value || '').trim().toLowerCase();
    const list = employees.filter(function (e) {
      if (!kw) return true;
      return (e.class_name + ' ' + e.name).toLowerCase().indexOf(kw) >= 0;
    });
    $('empCount').textContent = '共 ' + employees.length + ' 人' + (kw ? '，筛选出 ' + list.length + ' 人' : '');
    const tbody = $('empBody');
    if (!list.length) {
      tbody.innerHTML = '<tr class="empty-row"><td colspan="5">' +
        (employees.length ? '没有匹配的人员' : '还没有人员，点击右上角「新增人员」开始') + '</td></tr>';
      return;
    }
    tbody.innerHTML = list.map(function (e) {
      const active = e.active ? '<span class="status-dot on"></span>在职' : '<span class="status-dot off"></span>停用';
      return '<tr>' +
        '<td>' + esc(e.class_name || '-') + '</td>' +
        '<td><strong>' + esc(e.name) + '</strong></td>' +
        '<td><span class="face-count">' + (e.face_count > 0
          ? '<span class="badge badge-green">' + e.face_count + ' 张</span>'
          : '<span class="badge badge-orange">未录入</span>') + '</span></td>' +
        '<td>' + active + '</td>' +
        '<td><div class="actions-cell">' +
          '<button class="btn btn-ghost btn-sm" data-act="faces" data-id="' + e.id + '">人脸</button>' +
          '<button class="btn btn-ghost btn-sm" data-act="edit" data-id="' + e.id + '">编辑</button>' +
          '<button class="btn btn-danger btn-sm" data-act="delete" data-id="' + e.id + '">删除</button>' +
        '</div></td>' +
        '</tr>';
    }).join('');
  }

  $('searchInput').addEventListener('input', renderTable);

  // ---------- 弹窗通用 ----------
  function openModal(id) { $(id).hidden = false; }
  function closeModal(id) {
    $(id).hidden = true;
    if (id === 'faceModal') stopFaceCamera();
  }
  document.querySelectorAll('[data-close]').forEach(function (btn) {
    btn.addEventListener('click', function () { closeModal(btn.getAttribute('data-close')); });
  });
  document.querySelectorAll('.modal-mask').forEach(function (mask) {
    mask.addEventListener('click', function (e) {
      if (e.target === mask) mask.hidden = true;
    });
  });

  // ---------- 新增 / 编辑人员 ----------
  function openEmpModal(emp) {
    editingId = emp ? emp.id : null;
    $('empModalTitle').textContent = emp ? '编辑人员' : '新增人员';
    $('fClass').value = emp ? emp.class_name : '';
    $('fName').value = emp ? emp.name : '';
    $('fActive').checked = emp ? !!emp.active : true;
    $('activeField').hidden = !emp;
    openModal('empModal');
    setTimeout(function () { $('fClass').focus(); }, 50);
  }

  $('btnAdd').addEventListener('click', function () { openEmpModal(null); });

  $('btnSaveEmp').addEventListener('click', async function () {
    const payload = {
      class_name: $('fClass').value.trim(),
      name: $('fName').value.trim()
    };
    if (editingId) payload.active = $('fActive').checked ? 1 : 0;
    if (!payload.class_name) { toast('请填写班级', 'fail'); return; }
    if (!payload.name) { toast('请填写姓名', 'fail'); return; }

    const url = editingId ? '/api/employees/' + editingId : '/api/employees';
    const method = editingId ? 'PUT' : 'POST';
    try {
      const res = await fetch(url, {
        method: method,
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload)
      });
      const data = await res.json();
      if (!data.ok) { toast(data.message || '保存失败', 'fail'); return; }
      closeModal('empModal');
      toast(data.message || '保存成功', 'ok');
      loadEmployees();
    } catch (e) {
      toast('网络异常，保存失败', 'fail');
    }
  });

  // ---------- 列表操作 ----------
  $('empBody').addEventListener('click', async function (e) {
    const btn = e.target.closest('button[data-act]');
    if (!btn) return;
    const id = Number(btn.getAttribute('data-id'));
    const emp = employees.find(function (x) { return x.id === id; });
    if (!emp) return;
    const act = btn.getAttribute('data-act');

    if (act === 'edit') {
      openEmpModal(emp);
    } else if (act === 'delete') {
      if (!confirm('确定删除「' + emp.name + '（' + emp.class_name + '）」吗？\n其人脸数据会从 CompreFace 中移除，历史考勤记录会保留。')) return;
      try {
        const res = await fetch('/api/employees/' + id, { method: 'DELETE' });
        const data = await res.json();
        toast(data.message || (data.ok ? '已删除' : '删除失败'), data.ok ? 'ok' : 'fail');
        loadEmployees();
      } catch (err) { toast('网络异常，删除失败', 'fail'); }
    } else if (act === 'faces') {
      openFaceModal(emp);
    }
  });

  // ---------- 人脸管理 ----------
  function openFaceModal(emp) {
    faceEmpId = emp.id;
    pendingFiles = [];
    stopFaceCamera();
    $('faceModalTitle').textContent = '人脸管理 · ' + emp.name + '（' + emp.class_name + '）';
    renderPending();
    $('faceFiles').value = '';
    openModal('faceModal');
    loadFaces(emp.id);
    openFaceCamera();
  }

  async function loadFaces(empId) {
    const grid = $('faceGrid');
    grid.innerHTML = '<div class="muted small">加载中…</div>';
    try {
      const res = await fetch('/api/employees/' + empId + '/faces');
      const data = await res.json();
      if (!data.ok) { grid.innerHTML = '<div class="muted small">加载失败</div>'; return; }
      $('faceCountLabel').textContent = '（' + data.faces.length + ' 张）';
      if (!data.faces.length) {
        grid.innerHTML = '<div class="muted small" style="grid-column:1/-1">还没有录入人脸照片，请在下方上传</div>';
        return;
      }
      grid.innerHTML = data.faces.map(function (f) {
        const img = f.image_id
          ? '<img src="/api/face-image/' + encodeURIComponent(f.image_id) + '" alt="face" loading="lazy">'
          : '<div style="display:flex;align-items:center;justify-content:center;height:100%;color:var(--muted);font-size:12px">无预览</div>';
        return '<div class="face-item">' + img +
          '<button class="del" title="删除这张照片" data-face-id="' + f.id + '">&times;</button></div>';
      }).join('');
    } catch (e) {
      grid.innerHTML = '<div class="muted small">加载失败</div>';
    }
  }

  $('faceGrid').addEventListener('click', async function (e) {
    const btn = e.target.closest('button[data-face-id]');
    if (!btn || !faceEmpId) return;
    if (!confirm('确定删除这张人脸照片吗？删除后该照片不再参与识别。')) return;
    const faceId = btn.getAttribute('data-face-id');
    try {
      const res = await fetch('/api/employees/' + faceEmpId + '/faces/' + faceId, { method: 'DELETE' });
      const data = await res.json();
      toast(data.message || (data.ok ? '已删除' : '删除失败'), data.ok ? 'ok' : 'fail');
      loadFaces(faceEmpId);
      loadEmployees();
    } catch (err) { toast('网络异常，删除失败', 'fail'); }
  });

  // 选择文件 / 拖拽
  const zone = $('uploadZone');
  const fileInput = $('faceFiles');
  zone.addEventListener('click', function () { fileInput.click(); });
  zone.addEventListener('dragover', function (e) { e.preventDefault(); zone.classList.add('drag'); });
  zone.addEventListener('dragleave', function () { zone.classList.remove('drag'); });
  zone.addEventListener('drop', function (e) {
    e.preventDefault();
    zone.classList.remove('drag');
    const files = Array.from(e.dataTransfer.files || []).filter(function (f) { return f.type.indexOf('image/') === 0; });
    if (!files.length) { toast('请选择图片文件', 'fail'); return; }
    pendingFiles = pendingFiles.concat(files);
    renderPending();
  });
  fileInput.addEventListener('change', function () {
    const files = Array.from(fileInput.files || []);
    fileInput.value = '';
    if (!files.length) return;
    pendingFiles = pendingFiles.concat(files);
    renderPending();
  });

  // 待上传预览（缩略图 + 删除）
  let pendingUrls = [];
  function renderPending() {
    pendingUrls.forEach(function (u) { URL.revokeObjectURL(u); });
    pendingUrls = [];
    const list = $('previewList');
    list.innerHTML = pendingFiles.map(function (f, i) {
      const url = URL.createObjectURL(f);
      pendingUrls.push(url);
      return '<div class="preview-thumb">' +
        '<img src="' + url + '" alt="">' +
        '<button type="button" class="rm" title="移除" data-pending-idx="' + i + '">&times;</button>' +
        '<span title="' + esc(f.name) + '">' + esc(f.name) + '</span>' +
        '</div>';
    }).join('');
    $('btnUploadFaces').disabled = pendingFiles.length === 0;
  }

  $('previewList').addEventListener('click', function (e) {
    const btn = e.target.closest('button[data-pending-idx]');
    if (!btn) return;
    const idx = Number(btn.getAttribute('data-pending-idx'));
    pendingFiles.splice(idx, 1);
    renderPending();
  });

  // ---------- 拍照上传（摄像头） ----------
  const faceVideo = $('faceVideo');
  const faceCanvas = $('faceCanvas');
  const faceCamLoading = $('faceCamLoading');
  let faceStream = null;

  async function openFaceCamera() {
    if (faceStream) return;
    $('cameraPanel').hidden = false;
    faceCamLoading.classList.remove('hidden');
    faceCamLoading.textContent = '正在启动摄像头…';
    $('btnTakePhoto').disabled = true;
    $('btnOpenCamera').disabled = true;
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
      faceCamLoading.textContent = '当前浏览器不支持摄像头访问，请使用上方区域选择本地照片';
      $('btnOpenCamera').disabled = false;
      return;
    }
    try {
      faceStream = await navigator.mediaDevices.getUserMedia({
        video: { width: { ideal: 1280 }, height: { ideal: 960 }, facingMode: 'user' },
        audio: false
      });
      faceVideo.srcObject = faceStream;
      try { await faceVideo.play(); } catch (e) { /* ignore */ }
      faceCamLoading.classList.add('hidden');
      $('btnTakePhoto').disabled = false;
    } catch (err) {
      const reason = (err && err.name === 'NotAllowedError') ? '未授权摄像头权限' : '未检测到摄像头或被占用';
      faceCamLoading.textContent = '无法访问摄像头（' + reason + '），可使用上方区域选择本地照片';
      $('btnOpenCamera').disabled = false;
    }
  }

  function stopFaceCamera() {
    if (faceStream) {
      faceStream.getTracks().forEach(function (t) { t.stop(); });
      faceStream = null;
    }
    faceVideo.srcObject = null;
    $('cameraPanel').hidden = true;
    $('btnTakePhoto').disabled = true;
    $('btnOpenCamera').disabled = false;
  }

  function takeFacePhoto() {
    if (!faceStream || !faceVideo.videoWidth) return;
    const vw = faceVideo.videoWidth;
    const vh = faceVideo.videoHeight;
    // 居中裁剪为 4:3 再缩放到 640x480
    let sw = vw, sh = vh, sx = 0, sy = 0;
    if (vw / vh > 4 / 3) { sw = vh * 4 / 3; sx = (vw - sw) / 2; }
    else { sh = vw * 3 / 4; sy = (vh - sh) / 2; }
    faceCanvas.width = 640;
    faceCanvas.height = 480;
    faceCanvas.getContext('2d').drawImage(faceVideo, sx, sy, sw, sh, 0, 0, 640, 480);
    faceCanvas.toBlob(function (blob) {
      if (!blob) return;
      const file = new File([blob], 'camera_' + Date.now() + '.jpg', { type: 'image/jpeg' });
      pendingFiles.push(file);
      renderPending();
      stopFaceCamera();
      toast('已拍摄照片，点击「上传并录入人脸」完成录入', 'ok');
    }, 'image/jpeg', 0.9);
  }

  $('btnOpenCamera').addEventListener('click', openFaceCamera);
  $('btnCloseCamera').addEventListener('click', stopFaceCamera);
  $('btnTakePhoto').addEventListener('click', takeFacePhoto);

  $('btnUploadFaces').addEventListener('click', async function () {
    if (!faceEmpId || !pendingFiles.length) return;
    const btn = $('btnUploadFaces');
    btn.disabled = true;
    btn.textContent = '正在上传并识别…';
    const fd = new FormData();
    pendingFiles.forEach(function (f) { fd.append('files', f, f.name); });
    try {
      const res = await fetch('/api/employees/' + faceEmpId + '/faces', { method: 'POST', body: fd });
      const data = await res.json();
      toast(data.message || (data.ok ? '录入成功' : '录入失败'), data.ok ? 'ok' : 'fail');
      if (data.errors && data.errors.length) {
        data.errors.forEach(function (err) { toast(err, 'fail'); });
      }
      pendingFiles = [];
      renderPending();
      loadFaces(faceEmpId);
      loadEmployees();
    } catch (e) {
      toast('网络异常，上传失败', 'fail');
    } finally {
      btn.textContent = '上传并录入人脸';
      btn.disabled = pendingFiles.length === 0;
    }
  });

  loadEmployees();
})();
