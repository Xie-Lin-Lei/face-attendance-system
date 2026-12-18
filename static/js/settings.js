(function () {
  'use strict';

  const $ = (id) => document.getElementById(id);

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

  // 初始化工作日勾选
  fetch('/api/settings')
    .then(function (r) { return r.json(); })
    .then(function (data) {
      if (!data.ok) return;
      const wd = String(data.settings.workdays || '').split(',').map(function (x) { return x.trim(); });
      document.querySelectorAll('#workdayGroup input[type=checkbox]').forEach(function (cb) {
        cb.checked = wd.indexOf(cb.value) >= 0;
      });
    })
    .catch(function () { /* ignore */ });

  function collect() {
    const workdays = [];
    document.querySelectorAll('#workdayGroup input[type=checkbox]').forEach(function (cb) {
      if (cb.checked) workdays.push(cb.value);
    });
    const slots = [0, 1, 2].map(function (i) {
      return {
        enabled: $('sSlot' + i + 'Enabled').checked,
        start: $('sSlot' + i + 'Start').value,
        end: $('sSlot' + i + 'End').value
      };
    });
    return {
      company_name: $('sCompany').value.trim() || '人脸考勤系统',
      time_slots: slots,
      workdays: workdays.join(','),
      holidays: $('sHolidays').value,
      similarity_threshold: $('sSim').value,
      det_prob_threshold: $('sDet').value,
      compreface_url: $('sCfUrl').value.trim(),
      api_key: $('sApiKey').value.trim(),
      save_photos: $('sSavePhotos').checked ? '1' : '0'
    };
  }

  $('settingsForm').addEventListener('submit', async function (e) {
    e.preventDefault();
    const payload = collect();
    if (!payload.workdays) { toast('请至少选择一个工作日', 'fail'); return; }
    const enabledSlots = payload.time_slots.filter(function (s) { return s.enabled; });
    if (!enabledSlots.length) { toast('请至少启用一个时间段', 'fail'); return; }
    for (let i = 0; i < payload.time_slots.length; i++) {
      const s = payload.time_slots[i];
      if (s.enabled && (!s.start || !s.end)) {
        toast('请填写第 ' + (i + 1) + ' 个时段的开始和结束时间', 'fail');
        return;
      }
    }
    if (!payload.compreface_url || !payload.api_key) { toast('请填写 CompreFace 地址和 API Key', 'fail'); return; }
    const btn = $('btnSave');
    btn.disabled = true;
    try {
      const res = await fetch('/api/settings', {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(payload)
      });
      const data = await res.json();
      if (!data.ok) { toast(data.message || '保存失败', 'fail'); return; }
      toast('设置已保存', 'ok');
      $('saveHint').textContent = '已保存 ' + new Date().toLocaleTimeString();
      // 同步页面标题与导航名称
      if (payload.company_name) {
        document.querySelector('.brand-name').textContent = payload.company_name;
        document.title = document.title.replace(/^.*? - /, payload.company_name + ' - ');
      }
    } catch (err) {
      toast('网络异常，保存失败', 'fail');
    } finally {
      btn.disabled = false;
    }
  });

  $('btnTest').addEventListener('click', async function () {
    const box = $('testResult');
    const btn = $('btnTest');
    btn.disabled = true;
    box.className = 'test-result show';
    box.textContent = '正在测试连接…';
    try {
      // 先保存当前输入的 CompreFace 配置，确保测试的是最新配置
      const payload = collect();
      await fetch('/api/settings', {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          compreface_url: payload.compreface_url,
          api_key: payload.api_key
        })
      });
      const res = await fetch('/api/settings/test');
      const data = await res.json();
      box.className = 'test-result show ' + (data.ok ? 'ok' : 'fail');
      box.textContent = (data.ok ? '✓ ' : '✕ ') + data.message;
      toast(data.message, data.ok ? 'ok' : 'fail');
    } catch (e) {
      box.className = 'test-result show fail';
      box.textContent = '✕ 请求失败，请确认考勤系统服务正在运行';
    } finally {
      btn.disabled = false;
    }
  });
})();
