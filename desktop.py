# -*- coding: utf-8 -*-
"""人脸考勤系统 - Windows 桌面启动器

源码运行：
    python desktop.py [--port 5050] [--browser] [--no-window] [--no-compreface] [--data-dir DIR]

打包为 exe 后双击即可运行（无控制台窗口），参数相同。

功能：
  1. 端口与单实例：先探测 http://127.0.0.1:<端口>/checkin
     - 若已有本考勤系统在运行：直接打开窗口指向它，不重复起服务；
     - 若端口被其他程序占用：自动尝试 5050-5060 中的下一个空闲端口。
  2. 数据目录与 app.py 规则一致：KAOQIN_DATA_DIR → 冻结时 exe 同目录/data 或 exe 上级目录/data
     → 否则 exe 同目录/data；开发模式为源码目录/data。日志写 <data>/launcher.log。
  3. CompreFace 自动拉起（默认开启，--no-compreface 跳过）：
     检查 settings.compreface_url 是否可访问，不可访问时定位 compose 目录
     （KAOQIN_COMPREFACE_DIR → exe 上级目录的 CompreFace/compreface → C:\\kaoqin\\compreface），
     必要时启动 Docker Desktop，再执行 docker compose up -d，最多轮询等待 120 秒。
     等待期间窗口显示内嵌启动页，就绪后自动跳转到考勤页；失败时给出中文提示，可继续进入系统。
  4. 原生窗口：pywebview(WebView2) 创建，标题「人脸考勤系统」，约 1280x860，
     最小 1024x700，可缩放；创建窗口前设置 WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS 加入
     --use-fake-ui-for-media-stream（已验证可免弹窗自动授权摄像头）。
     pywebview 启动失败时自动回退到 Edge --app 独立窗口（--browser 可强制使用该方式）。
  5. 窗口关闭即退出进程、服务随之停止；致命错误弹中文 MessageBox 并写日志。
"""
import argparse
import ctypes
import json
import logging
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import traceback
import webbrowser

import requests

APP_TITLE = '人脸考勤系统'
DEFAULT_PORT = 5050
PORT_SCAN_START = 5050
PORT_SCAN_END = 5060
SPLASH_PATH = '/__desktop/splash'
STATUS_PATH = '/__desktop/status'
COMPREFACE_WAIT_SECONDS = 120
DOCKER_ENGINE_WAIT_SECONDS = 90
DOCKER_DESKTOP_PATHS = [
    r'C:\Program Files\Docker\Docker\Docker Desktop.exe',
]
DOCKER_BIN_PATHS = [
    r'C:\Program Files\Docker\Docker\resources\bin\docker.exe',
    r'C:\ProgramData\DockerDesktop\version-bin\docker.exe',
]
EDGE_PATHS = [
    r'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    r'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
]

log = logging.getLogger('launcher')

# CompreFace 启动状态（供启动页 /__desktop/status 轮询）
CF_LOCK = threading.Lock()
CF_STATE = {'state': 'idle', 'message': '正在检查人脸识别服务…'}


class LauncherError(Exception):
    """需要提示给用户的致命错误"""


# ---------------------------------------------------------------------------
# 基础工具：冻结判断、路径、日志
# ---------------------------------------------------------------------------
def is_frozen():
    return bool(getattr(sys, 'frozen', False))


def app_base_dir():
    """启动器所在目录：冻结时为 exe 所在目录，开发模式为 desktop.py 所在目录"""
    if is_frozen():
        return os.path.dirname(os.path.abspath(sys.executable))
    return os.path.dirname(os.path.abspath(__file__))


def resolve_data_dir(explicit=None):
    """与 app.py 的 _resolve_data_dir 保持完全一致的规则"""
    if explicit:
        return os.path.abspath(explicit)
    env_dir = (os.environ.get('KAOQIN_DATA_DIR') or '').strip()
    if env_dir:
        return os.path.abspath(env_dir)
    if is_frozen():
        exe_dir = os.path.dirname(os.path.abspath(sys.executable))
        same_dir = os.path.join(exe_dir, 'data')
        if os.path.isdir(same_dir):
            return same_dir
        parent_dir = os.path.join(os.path.dirname(exe_dir), 'data')
        if os.path.isdir(parent_dir):
            return parent_dir
        return same_dir
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data')


def ensure_std_streams():
    """PyInstaller 无控制台模式下 sys.stdout/stderr 为 None，替换为 devnull 防止第三方库 print 崩溃"""
    if sys.stdout is None:
        sys.stdout = open(os.devnull, 'w', encoding='utf-8')
    if sys.stderr is None:
        sys.stderr = open(os.devnull, 'w', encoding='utf-8')


def setup_logging(log_path):
    try:
        os.makedirs(os.path.dirname(log_path), exist_ok=True)
        # 超过 2MB 时在启动时轮转一次，避免日志无限增长
        if os.path.isfile(log_path) and os.path.getsize(log_path) > 2 * 1024 * 1024:
            old = log_path + '.1'
            try:
                if os.path.isfile(old):
                    os.remove(old)
                os.replace(log_path, old)
            except OSError:
                pass
        handler = logging.FileHandler(log_path, encoding='utf-8')
    except OSError:
        handler = logging.StreamHandler()
    handler.setFormatter(logging.Formatter('%(asctime)s %(levelname)s [%(name)s] %(message)s'))
    root = logging.getLogger()
    root.setLevel(logging.INFO)
    for h in list(root.handlers):
        root.removeHandler(h)
    root.addHandler(handler)
    for name in ('werkzeug', 'pywebview', 'launcher'):
        lg = logging.getLogger(name)
        lg.setLevel(logging.INFO)
        lg.propagate = True


def show_message_box(text, caption=APP_TITLE):
    try:
        ctypes.windll.user32.MessageBoxW(0, text, caption, 0x10)  # MB_ICONERROR | MB_OK
    except Exception:
        log.exception('MESSAGEBOX_FAILED')


def short_traceback(text=None):
    text = text if text is not None else traceback.format_exc()
    lines = [ln for ln in text.strip().splitlines() if ln.strip()]
    return '\n'.join(lines[-6:])


# ---------------------------------------------------------------------------
# 端口探测 / 单实例
# ---------------------------------------------------------------------------
def http_get(url, timeout=1.5, headers=None):
    try:
        return requests.get(url, timeout=timeout, headers=headers or {})
    except requests.RequestException:
        return None


def is_kaoqin_instance(port):
    """探测指定端口是否已有本考勤系统在运行（/checkin 返回 200 且含本系统页面特征）"""
    r = http_get('http://127.0.0.1:%d/checkin' % port, timeout=1.2)
    if r is None or r.status_code != 200:
        return False
    text = r.text or ''
    return ('checkin.js' in text) and ('/static/' in text)


def is_port_free(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        s.bind(('127.0.0.1', port))
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def choose_port(preferred):
    """返回 (port, mode)。mode: 'existing' 已有本系统实例 / 'free' 可新起服务；无可用端口返回 (None, None)

    规则：
      1. 先探测 http://127.0.0.1:<preferred>/checkin：已有本系统在运行 → 直接附着；
      2. 否则若 preferred 空闲 → 使用 preferred；被其他程序占用 → 自动尝试下一个端口
         （在 5050-5060 范围内从 preferred 向后顺延，到 5060 后回绕到 5050）；
      3. 全部被占用时，若范围内有本系统实例则附着，否则启动失败。
    """
    if is_kaoqin_instance(preferred):
        return preferred, 'existing'
    if PORT_SCAN_START <= preferred <= PORT_SCAN_END:
        scan = list(range(preferred + 1, PORT_SCAN_END + 1)) + list(range(PORT_SCAN_START, preferred))
    else:
        scan = list(range(PORT_SCAN_START, PORT_SCAN_END + 1))
    for p in [preferred] + scan:
        if is_port_free(p):
            return p, 'free'
    for p in scan + [preferred]:
        if is_kaoqin_instance(p):
            return p, 'existing'
    return None, None


# ---------------------------------------------------------------------------
# CompreFace 自动拉起
# ---------------------------------------------------------------------------
def set_cf_state(state, message):
    with CF_LOCK:
        CF_STATE['state'] = state
        CF_STATE['message'] = message
    log.info('COMPREFACE_STATE state=%s message=%s', state, message)


def cf_probe(cf_url, api_key, timeout=3.0):
    """探测 CompreFace 是否可访问。返回 (reachable, status_code)。

    reachable=True 表示服务已可访问（200 正常；401/403 为 API Key 问题，服务本身是通的）。
    """
    url = (cf_url or 'http://127.0.0.1:8000').rstrip('/') + '/api/v1/recognition/subjects/'
    try:
        r = requests.get(url, headers={'x-api-key': api_key or ''}, timeout=timeout)
    except requests.RequestException:
        return False, None
    if r.status_code == 200:
        return True, 200
    if r.status_code in (401, 403):
        return True, r.status_code
    return False, r.status_code


def find_docker():
    w = shutil.which('docker')
    if w and os.path.isfile(w):
        return w
    for p in DOCKER_BIN_PATHS:
        if os.path.isfile(p):
            return p
    return None


def find_compose_dir():
    """定位 CompreFace 的 docker compose 目录：
    KAOQIN_COMPREFACE_DIR → exe 上级目录的 CompreFace/compreface（含 dist 布局的两级上级）
    → exe/源码同目录的 CompreFace/compreface → C:\\kaoqin\\compreface
    """
    base = app_base_dir()
    parent = os.path.dirname(base)
    grandparent = os.path.dirname(parent)
    candidates = []
    env = (os.environ.get('KAOQIN_COMPREFACE_DIR') or '').strip()
    if env:
        candidates.append(env)
    candidates += [
        os.path.join(parent, 'CompreFace'),
        os.path.join(parent, 'compreface'),
        os.path.join(grandparent, 'CompreFace'),
        os.path.join(grandparent, 'compreface'),
        os.path.join(base, 'CompreFace'),
        os.path.join(base, 'compreface'),
        r'C:\kaoqin\compreface',
        r'C:\kaoqin\CompreFace',
    ]
    seen = set()
    for d in candidates:
        d = os.path.abspath(d)
        key = os.path.normcase(d)
        if key in seen:
            continue
        seen.add(key)
        if not os.path.isdir(d):
            continue
        for fname in ('docker-compose.yml', 'docker-compose.yaml', 'compose.yml', 'compose.yaml'):
            if os.path.isfile(os.path.join(d, fname)):
                return d
    return None


def run_hidden(cmd, cwd=None, timeout=30):
    """隐藏控制台窗口执行命令，返回 (returncode, 合并输出)。超时返回 -2，找不到命令返回 -1。"""
    flags = 0
    if os.name == 'nt':
        flags = getattr(subprocess, 'CREATE_NO_WINDOW', 0x08000000)
    try:
        p = subprocess.run(cmd, cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=timeout, creationflags=flags)
        out = (p.stdout or b'').decode('utf-8', errors='replace')
        return p.returncode, out
    except FileNotFoundError:
        return -1, 'command not found: %s' % cmd[0]
    except OSError as e:
        return -1, 'failed to run %s: %s' % (cmd[0], e)
    except subprocess.TimeoutExpired as e:
        raw = e.stdout or b''
        out = raw.decode('utf-8', errors='replace') if isinstance(raw, bytes) else str(raw)
        return -2, out + '\n(timeout after %ss)' % timeout


def launch_docker_desktop():
    """尝试启动 Docker Desktop，返回启动的路径或 None"""
    for p in DOCKER_DESKTOP_PATHS:
        if not os.path.isfile(p):
            continue
        try:
            flags = 0
            if os.name == 'nt':
                flags = getattr(subprocess, 'DETACHED_PROCESS', 0x00000008) | \
                        getattr(subprocess, 'CREATE_NEW_PROCESS_GROUP', 0x00000200)
            subprocess.Popen([p], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL, close_fds=True, creationflags=flags)
            return p
        except OSError:
            log.exception('DOCKER_DESKTOP_LAUNCH_FAILED path=%s', p)
    return None


def bootstrap_compreface(cf_url, api_key):
    """后台线程：确保 Docker 引擎与 CompreFace 容器运行，并轮询等待 CompreFace 可访问（最多 120 秒）"""
    try:
        set_cf_state('starting', '正在检查 Docker 服务…')
        docker = find_docker()
        if not docker:
            set_cf_state('failed', '未找到 Docker（docker.exe）。请确认已安装 Docker Desktop，或手动启动 CompreFace 后在系统设置中重试。')
            return
        log.info('DOCKER_BIN path=%s', docker)

        rc, out = run_hidden([docker, 'info'], timeout=15)
        log.info('DOCKER_INFO rc=%s output=%s', rc, out.strip().replace('\n', ' | ')[:800])
        if rc != 0:
            set_cf_state('starting', 'Docker 引擎未运行，正在尝试启动 Docker Desktop…')
            desktop_exe = launch_docker_desktop()
            if not desktop_exe:
                set_cf_state('failed', 'Docker 引擎未运行，且未找到 Docker Desktop。请先手动启动 Docker Desktop 后在系统设置中重试。')
                return
            log.info('DOCKER_DESKTOP_LAUNCHED path=%s', desktop_exe)
            engine_ready = False
            engine_deadline = time.time() + DOCKER_ENGINE_WAIT_SECONDS
            while time.time() < engine_deadline:
                time.sleep(3)
                rc, out = run_hidden([docker, 'info'], timeout=10)
                if rc == 0:
                    engine_ready = True
                    break
            log.info('DOCKER_ENGINE_READY=%s', engine_ready)
            if not engine_ready:
                set_cf_state('failed', '等待 Docker Desktop 就绪超时（%d 秒）。请确认 Docker Desktop 已启动并处于运行状态后在系统设置中重试。' % DOCKER_ENGINE_WAIT_SECONDS)
                return

        compose_dir = find_compose_dir()
        if not compose_dir:
            set_cf_state('failed', '未找到 CompreFace 的 docker-compose 目录。请设置环境变量 KAOQIN_COMPREFACE_DIR 后在系统设置中重试。')
            return
        log.info('COMPOSE_DIR=%s', compose_dir)
        set_cf_state('starting', '正在启动人脸识别服务（docker compose up -d）…')
        rc, out = run_hidden([docker, 'compose', 'up', '-d'], cwd=compose_dir, timeout=180)
        log.info('DOCKER_COMPOSE_UP rc=%s output=%s', rc, out.strip().replace('\n', ' | ')[:2000])
        if rc != 0:
            # 不直接判失败：容器可能已在运行/正在启动，继续轮询 CompreFace
            log.warning('docker compose up -d 返回非零（%s），继续等待 CompreFace…', rc)

        set_cf_state('starting', '正在等待人脸识别服务就绪（最多约 2 分钟）…')
        wait_deadline = time.time() + COMPREFACE_WAIT_SECONDS
        while time.time() < wait_deadline:
            reachable, code = cf_probe(cf_url, api_key, timeout=3.0)
            if reachable:
                if code in (401, 403):
                    set_cf_state('ready', 'CompreFace 已可访问，但 API Key 校验失败（HTTP %s），请在系统设置中检查 API Key。' % code)
                else:
                    set_cf_state('ready', '人脸识别服务已就绪。')
                return
            time.sleep(3)
        set_cf_state('failed', '等待人脸识别服务超时（%d 秒）。请稍后在「系统设置 → 测试 CompreFace 连接」中重试，或直接进入系统。' % COMPREFACE_WAIT_SECONDS)
    except Exception:
        log.exception('COMPREFACE_BOOTSTRAP_ERROR')
        set_cf_state('failed', '启动人脸识别服务时发生异常，详情见 launcher.log。请在系统设置中重试。')


# ---------------------------------------------------------------------------
# 启动页 + 状态接口（注册到 Flask app 上）
# ---------------------------------------------------------------------------
SPLASH_HTML = r"""<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>人脸考勤系统</title>
<style>
  html, body { height: 100%; margin: 0; }
  body { font-family: "Microsoft YaHei UI", "Microsoft YaHei", "PingFang SC", "Segoe UI", sans-serif;
         background: linear-gradient(160deg, #eef4ff 0%, #f7f9fc 55%, #eaf1ff 100%);
         color: #16233a; display: flex; align-items: center; justify-content: center; }
  .card { width: min(680px, 88vw); background: #fff; border-radius: 20px;
          box-shadow: 0 18px 50px rgba(31, 78, 140, .14); padding: 44px 48px 38px; text-align: center; }
  .logo { width: 78px; height: 78px; border-radius: 20px;
          background: linear-gradient(160deg, #4f8df9, #1e4fd8); margin: 0 auto 18px;
          display: flex; align-items: center; justify-content: center;
          box-shadow: 0 8px 20px rgba(37, 99, 235, .35); }
  .logo svg { width: 46px; height: 46px; }
  h1 { font-size: 24px; margin: 0 0 8px; letter-spacing: .5px; }
  .sub { font-size: 14px; color: #6b7a90; margin-bottom: 26px; }
  .spinner { width: 46px; height: 46px; border-radius: 50%; border: 4px solid #dbe6f7;
             border-top-color: #2563eb; margin: 0 auto 20px; animation: spin 1s linear infinite; }
  @keyframes spin { to { transform: rotate(360deg); } }
  #msg { font-size: 16px; line-height: 1.6; min-height: 26px; color: #253a5c; }
  .hint { margin-top: 14px; font-size: 13px; color: #8a98ac; line-height: 1.7; }
  .box { display: none; margin-top: 22px; padding: 16px 18px; border-radius: 12px;
         background: #fff7ed; border: 1px solid #fed7aa; color: #9a3412;
         font-size: 14px; line-height: 1.7; text-align: left; }
  .actions { display: none; margin-top: 22px; gap: 12px; justify-content: center; }
  .btn { border: none; border-radius: 10px; padding: 11px 26px; font-size: 15px; cursor: pointer;
         text-decoration: none; display: inline-block; font-family: inherit; }
  .btn-primary { background: #2563eb; color: #fff; }
  .btn-primary:hover { background: #1d4ed8; }
  .btn-plain { background: #eef2f8; color: #334a6b; }
  .btn-plain:hover { background: #e2e9f4; }
  .done .spinner { display: none; }
</style>
</head>
<body>
<div class="card" id="card">
  <div class="logo">
    <svg viewBox="0 0 24 24" fill="none" stroke="#fff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
      <circle cx="12" cy="12" r="9"></circle>
      <circle cx="9" cy="10" r="1.2" fill="#fff" stroke="none"></circle>
      <circle cx="15" cy="10" r="1.2" fill="#fff" stroke="none"></circle>
      <path d="M8.5 15c1 1.2 2.2 1.8 3.5 1.8s2.5-.6 3.5-1.8"></path>
    </svg>
  </div>
  <h1>人脸考勤系统</h1>
  <div class="sub">正在准备桌面端运行环境</div>
  <div class="spinner" id="spinner"></div>
  <div id="msg">正在启动人脸识别服务，请稍候…</div>
  <div class="hint" id="hint">首次启动或电脑重启后，人脸识别服务（CompreFace）可能需要 30 秒～2 分钟完成加载。</div>
  <div class="box" id="failbox"></div>
  <div class="actions" id="actions">
    <a class="btn btn-primary" href="/checkin">继续进入考勤系统</a>
    <a class="btn btn-plain" href="/settings">打开系统设置</a>
  </div>
</div>
<script>
(function () {
  var STATUS_URL = '__STATUS_PATH__';
  var msg = document.getElementById('msg');
  var hint = document.getElementById('hint');
  var failbox = document.getElementById('failbox');
  var actions = document.getElementById('actions');
  var card = document.getElementById('card');
  function tick() {
    fetch(STATUS_URL + '?t=' + Date.now(), { cache: 'no-store' })
      .then(function (r) { return r.json(); })
      .then(function (d) {
        if (d.message) { msg.textContent = d.message; }
        if (d.state === 'ready' || d.state === 'skipped') {
          card.classList.add('done');
          msg.textContent = '服务已就绪，正在进入考勤系统…';
          setTimeout(function () { window.location.replace('/checkin'); }, 350);
          return;
        }
        if (d.state === 'failed') {
          card.classList.add('done');
          failbox.style.display = 'block';
          failbox.textContent = '人脸识别服务未能自动启动：' + (d.message || '未知原因');
          actions.style.display = 'flex';
          hint.textContent = '可先进入考勤系统查看其他功能；需要人脸签到或录入人脸时，请启动人脸识别服务后在「系统设置 → 测试 CompreFace 连接」中重试。';
          return;
        }
        setTimeout(tick, 1000);
      })
      .catch(function () { setTimeout(tick, 1500); });
  }
  setTimeout(tick, 300);
})();
</script>
</body>
</html>
"""


def register_desktop_routes(flask_app):
    from flask import Response, jsonify

    def desktop_status():
        with CF_LOCK:
            payload = dict(CF_STATE)
        body = dict(payload)
        body['ok'] = payload.get('state') in ('ready', 'skipped', 'failed')
        return jsonify(body)

    def desktop_splash():
        return Response(SPLASH_HTML.replace('__STATUS_PATH__', STATUS_PATH),
                        mimetype='text/html; charset=utf-8')

    flask_app.add_url_rule(STATUS_PATH, endpoint='__desktop_status', view_func=desktop_status, methods=['GET'])
    flask_app.add_url_rule(SPLASH_PATH, endpoint='__desktop_splash', view_func=desktop_splash, methods=['GET'])


# ---------------------------------------------------------------------------
# 本地服务
# ---------------------------------------------------------------------------
def wait_http_ready(port, timeout=15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        r = http_get('http://127.0.0.1:%d/checkin' % port, timeout=1.0)
        if r is not None and r.status_code == 200:
            return True
        time.sleep(0.15)
    return False


def start_http_server(flask_app, preferred_port):
    """用 werkzeug make_server 在线程中启动本地服务；端口绑定失败时顺序尝试 5050-5060"""
    from werkzeug.serving import make_server
    tried = set()
    candidates = [preferred_port] + [p for p in range(PORT_SCAN_START, PORT_SCAN_END + 1) if p != preferred_port]
    for p in candidates:
        if p in tried:
            continue
        tried.add(p)
        if not is_port_free(p):
            log.info('PORT_SKIP port=%s reason=not_free', p)
            continue
        try:
            server = make_server('127.0.0.1', p, flask_app, threaded=True)
        except (OSError, SystemExit) as e:
            log.info('PORT_SKIP port=%s reason=bind_failed error=%s', p, e)
            continue
        t = threading.Thread(target=server.serve_forever, name='flask-server', daemon=True)
        t.start()
        return server, p
    return None, None


def get_compreface_config(webapp):
    """从 settings 表读取 compreface_url / api_key（通过应用自己的 get_settings）"""
    url = 'http://127.0.0.1:8000'
    key = ''
    try:
        with webapp.app.app_context():
            s = webapp.get_settings()
        url = (s.get('compreface_url') or url).strip()
        key = (s.get('api_key') or '').strip()
    except Exception:
        log.exception('READ_CF_CONFIG_FAILED')
    return url, key


# ---------------------------------------------------------------------------
# 窗口：pywebview 原生窗口 / Edge --app 回退 / 默认浏览器
# ---------------------------------------------------------------------------
def keep_alive():
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        log.info('KEYBOARD_INTERRUPT')


def run_pywebview(url, args):
    """用 pywebview(WebView2) 创建原生窗口并阻塞直到窗口关闭；失败抛出异常供上层回退"""
    flag = '--use-fake-ui-for-media-stream'
    cur = (os.environ.get('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS') or '').strip()
    if flag not in cur:
        os.environ['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'] = (cur + ' ' + flag).strip()
    log.info('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS=%s', os.environ.get('WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'))

    import webview

    try:
        # 允许 CSV 报表下载（pywebview 默认会取消下载，改为弹出保存对话框）
        webview.settings['ALLOW_DOWNLOADS'] = True
    except Exception:
        log.exception('WEBVIEW_SETTINGS_DOWNLOADS_FAILED')

    window = webview.create_window(
        APP_TITLE,
        url,
        width=1280,
        height=860,
        min_size=(1024, 700),
        resizable=True,
    )
    log.info('WEBVIEW_WINDOW_CREATED title=%s url=%s', APP_TITLE, url)

    def on_shown():
        log.info('WEBVIEW_SHOWN')

    def on_loaded():
        log.info('WEBVIEW_LOADED')

    def on_closed():
        log.info('WEBVIEW_CLOSED')

    window.events.shown += on_shown
    window.events.loaded += on_loaded
    window.events.closed += on_closed

    if args.auto_close and args.auto_close > 0:
        def _auto_close():
            log.info('AUTO_CLOSE_TRIGGERED after %.1fs', args.auto_close)
            try:
                window.destroy()
            except Exception:
                log.exception('AUTO_CLOSE_ERROR')
        timer = threading.Timer(args.auto_close, _auto_close)
        timer.daemon = True
        timer.start()

    webview.start(gui='edgechromium', debug=False)
    log.info('WEBVIEW_START_RETURNED')


def find_edge():
    for p in EDGE_PATHS:
        if os.path.isfile(p):
            return p
    return shutil.which('msedge') or shutil.which('msedge.exe')


def run_browser_ui(url, data_dir):
    """Edge --app 独立窗口；没有 Edge 时回退默认浏览器"""
    edge = find_edge()
    if edge:
        profile = os.path.join(data_dir, 'edge-profile')
        try:
            os.makedirs(profile, exist_ok=True)
        except OSError:
            log.exception('EDGE_PROFILE_MKDIR_FAILED')
        edge_args = [
            edge,
            '--app=' + url,
            '--window-size=1280,860',
            '--user-data-dir=' + profile,
            '--no-first-run',
            '--no-default-browser-check',
            '--disable-sync',
        ]
        log.info('EDGE_LAUNCH path=%s args=%s', edge, edge_args)
        try:
            proc = subprocess.Popen(edge_args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL)
        except OSError:
            log.exception('EDGE_LAUNCH_FAILED path=%s', edge)
        else:
            log.info('EDGE_STARTED pid=%s url=%s', proc.pid, url)
            rc = proc.wait()
            log.info('EDGE_EXITED pid=%s rc=%s', proc.pid, rc)
            return 0
    log.info('BROWSER_FALLBACK url=%s', url)
    try:
        webbrowser.open(url)
    except Exception:
        log.exception('WEBBROWSER_OPEN_FAILED')
    log.warning('USE_DEFAULT_BROWSER：无法感知浏览器关闭，服务将保持运行直到本进程被结束。')
    keep_alive()
    return 0


def run_ui(url, args, data_dir):
    if args.browser:
        log.info('UI_MODE=browser(强制) url=%s', url)
        run_browser_ui(url, data_dir)
        return
    try:
        log.info('UI_MODE=pywebview url=%s', url)
        run_pywebview(url, args)
        log.info('UI_MODE=pywebview Closed')
        return
    except Exception:
        log.exception('PYWEBVIEW_FAILED_FALLBACK_TO_EDGE')
    log.info('UI_MODE=edge/browser 回退 url=%s', url)
    run_browser_ui(url, data_dir)


# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
def parse_args(argv=None):
    parser = argparse.ArgumentParser(prog='desktop', description=APP_TITLE + ' 桌面启动器')
    parser.add_argument('--port', type=int, default=None,
                        help='考勤服务端口（默认 5050，或环境变量 KAOQIN_PORT）')
    parser.add_argument('--browser', action='store_true',
                        help='不使用内嵌窗口，强制用 Edge --app 独立窗口（找不到 Edge 时用默认浏览器）打开')
    parser.add_argument('--no-window', action='store_true',
                        help='只启动本地服务，不打开窗口（调试用）')
    parser.add_argument('--no-compreface', action='store_true',
                        help='不检查、不尝试自动拉起 CompreFace 人脸识别服务')
    parser.add_argument('--data-dir', default=None,
                        help='覆盖数据目录（默认遵循 KAOQIN_DATA_DIR / exe 同级 data 规则）')
    parser.add_argument('--auto-close', type=float, default=0.0, help=argparse.SUPPRESS)
    return parser.parse_args(argv)


def resolve_preferred_port(args):
    raw = args.port
    if raw is None:
        raw = os.environ.get('KAOQIN_PORT') or DEFAULT_PORT
    try:
        port = int(raw)
    except (TypeError, ValueError):
        raise LauncherError('端口参数无效：%r' % (raw,))
    if not (1 <= port <= 65535):
        raise LauncherError('端口参数超出范围（1-65535）：%s' % port)
    return port


def run_inner(args, data_dir):
    preferred_port = resolve_preferred_port(args)
    log.info('PORT preferred=%s (KAOQIN_PORT=%s)', preferred_port, os.environ.get('KAOQIN_PORT'))
    t0 = time.time()

    port, mode = choose_port(preferred_port)
    if port is None:
        raise LauncherError('端口 %d-%d 均被占用，无法启动考勤服务。\n请关闭占用端口的程序后重试。'
                            % (PORT_SCAN_START, PORT_SCAN_END))
    log.info('PORT_DECISION preferred=%s chosen=%s mode=%s elapsed=%.2fs',
             preferred_port, port, mode, time.time() - t0)

    if mode == 'existing':
        url = 'http://127.0.0.1:%d/checkin' % port
        log.info('EXISTING_INSTANCE port=%s url=%s（已有考勤系统在运行，不重复启动服务）', port, url)
        if args.no_window:
            log.info('NO_WINDOW 且已有实例运行，直接退出')
            return 0
        run_ui(url, args, data_dir)
        log.info('LAUNCHER EXIT (attached to existing instance)')
        return 0

    # 导入 app：导入时即创建/迁移数据库（数据目录已在环境变量中确定）
    try:
        import app as webapp
    except Exception:
        log.exception('IMPORT_APP_FAILED')
        raise LauncherError('加载考勤系统失败，详情见日志：\n%s' % os.path.join(data_dir, 'launcher.log'))
    log.info('APP_IMPORTED resource_dir=%s data_dir=%s db_path=%s template_folder=%s static_folder=%s',
             getattr(webapp, 'RESOURCE_DIR', '?'), webapp.DATA_DIR, webapp.DB_PATH,
             webapp.app.template_folder, webapp.app.static_folder)

    register_desktop_routes(webapp.app)

    try:
        server, port = start_http_server(webapp.app, port)
    except Exception:
        log.exception('START_SERVER_FAILED')
        server, port = None, None
    if server is None:
        raise LauncherError('启动本地考勤服务失败（端口 %d 附近均不可用），详情见日志：\n%s'
                            % (preferred_port, os.path.join(data_dir, 'launcher.log')))
    log.info('SERVER_STARTED port=%s url=http://127.0.0.1:%d/', port, port)

    try:
        if not wait_http_ready(port, timeout=15.0):
            log.warning('SERVER_READY_TIMEOUT port=%s', port)
        log.info('SERVER_READY port=%s elapsed=%.2fs', port, time.time() - t0)

        # CompreFace 检查 / 自动拉起
        cf_url, api_key = get_compreface_config(webapp)
        log.info('COMPREFACE_CONFIG url=%s api_key_len=%s', cf_url, len(api_key))
        target_path = '/checkin'
        if args.no_compreface:
            set_cf_state('skipped', '已按 --no-compreface 跳过人脸识别服务检查。')
        else:
            reachable, code = cf_probe(cf_url, api_key, timeout=2.0)
            log.info('COMPREFACE_INITIAL_PROBE url=%s reachable=%s http=%s', cf_url, reachable, code)
            if reachable:
                if code in (401, 403):
                    set_cf_state('ready', 'CompreFace 已可访问，但 API Key 校验失败（HTTP %s），请在系统设置中检查 API Key。' % code)
                else:
                    set_cf_state('ready', '人脸识别服务已就绪。')
            else:
                set_cf_state('starting', '正在启动人脸识别服务，请稍候…')
                target_path = SPLASH_PATH
                th = threading.Thread(target=bootstrap_compreface, args=(cf_url, api_key),
                                      name='compreface-bootstrap', daemon=True)
                th.start()

        if args.no_window:
            log.info('NO_WINDOW 模式：仅运行服务 http://127.0.0.1:%d/checkin（Ctrl+C 或结束进程退出）', port)
            keep_alive()
            return 0

        window_url = 'http://127.0.0.1:%d%s' % (port, target_path)
        run_ui(window_url, args, data_dir)
        return 0
    finally:
        try:
            server.shutdown()
            server.server_close()
            log.info('SERVER_STOPPED port=%s', port)
        except Exception:
            log.exception('SERVER_STOP_ERROR')
        log.info('=' * 28 + ' LAUNCHER EXIT ' + '=' * 28)


def run(argv=None):
    ensure_std_streams()
    args = parse_args(argv)
    data_dir = resolve_data_dir(args.data_dir)
    os.makedirs(data_dir, exist_ok=True)
    # 在 import app 之前把最终数据目录写入环境变量，保证 app.py 使用同一目录（导入即 init_db）
    os.environ['KAOQIN_DATA_DIR'] = data_dir
    setup_logging(os.path.join(data_dir, 'launcher.log'))

    log.info('=' * 28 + ' LAUNCHER START ' + '=' * 28)
    log.info('ARGS argv=%s port=%s browser=%s no_window=%s no_compreface=%s auto_close=%s',
             sys.argv, args.port, args.browser, args.no_window, args.no_compreface, args.auto_close)
    log.info('ENV frozen=%s meipass=%s executable=%s cwd=%s data_dir=%s',
             is_frozen(), getattr(sys, '_MEIPASS', None), sys.executable, os.getcwd(), data_dir)
    try:
        run_inner(args, data_dir)
        return 0
    except SystemExit:
        raise
    except LauncherError as e:
        log.error('FATAL_LAUNCHER_ERROR %s', str(e).replace('\n', ' | '))
        if not args.no_window:
            show_message_box(str(e))
        return 1
    except Exception:
        log.exception('FATAL_UNHANDLED')
        if not args.no_window:
            show_message_box('程序运行出现未处理的错误：\n' + short_traceback())
        return 1


if __name__ == '__main__':
    sys.exit(run())
