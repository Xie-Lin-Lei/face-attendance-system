# -*- coding: utf-8 -*-
"""构建 Windows 桌面版 exe：人脸考勤系统

调用构建虚拟环境里的 PyInstaller，以 onefile、无控制台、带图标方式构建，
中间文件与 spec 放到 build/pyi，不污染源码目录。

用法（推荐通过 build-exe.bat 或 venv python 运行）：
    .venv\\Scripts\\python.exe build_exe.py [--clean]

可用环境变量覆盖：
    KAOQIN_BUILD_VENV   构建用 venv 目录（默认 项目目录\\.venv）
    KAOQIN_BUILD_DIR    构建中间目录（默认 项目目录\\build\\pyi）
"""
import os
import subprocess
import sys
import time

PROJECT_DIR = os.path.dirname(os.path.abspath(__file__))
APP_NAME = '人脸考勤系统'
VENV_DIR = os.environ.get('KAOQIN_BUILD_VENV') or os.path.join(PROJECT_DIR, '.venv')
BUILD_ROOT = os.environ.get('KAOQIN_BUILD_DIR') or os.path.join(PROJECT_DIR, 'build', 'pyi')
DIST_DIR = os.path.join(PROJECT_DIR, 'dist')
WORKPATH = os.path.join(BUILD_ROOT, 'build')
SPECPATH = BUILD_ROOT
LOG_PATH = os.path.join(BUILD_ROOT, 'build.log')
ICON_PATH = os.path.join(PROJECT_DIR, 'assets', 'app.ico')
ENTRY = os.path.join(PROJECT_DIR, 'desktop.py')

# probe 验证：PyInstaller 的 hook-webview / hook-clr / hook-clr_loader 已自动收集大部分内容，
# 这里再显式声明运行时用到的关键模块作为保险（pythonnet/clr_loader/webview 后端）。
HIDDEN_IMPORTS = [
    'webview.platforms.edgechromium',
    'webview.platforms.winforms',
    'webview.platforms.win32',
    'pythonnet',
    'clr_loader',
]


def check_deps():
    """预检构建环境是否已安装运行时依赖（flask/requests/pywebview/pythonnet）与 PyInstaller"""
    venv_py = os.path.join(VENV_DIR, 'Scripts', 'python.exe')
    check_py = venv_py if os.path.isfile(venv_py) else sys.executable
    code = ('import flask, requests, webview, webview.platforms.edgechromium, '
            'pythonnet, clr_loader, PyInstaller; print("deps ok")')
    try:
        r = subprocess.run([check_py, '-c', code], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60)
    except Exception as e:
        print('[build] ERROR: failed to run dependency check:', e)
        return False
    out = (r.stdout or b'').decode('utf-8', errors='replace').strip()
    if r.returncode != 0:
        print('[build] ERROR: build venv is missing runtime/build dependencies:')
        print(out)
        print('[build] Fix with:')
        print('        "%s" -m pip install -r "%s"' % (check_py, os.path.join(PROJECT_DIR, 'requirements-desktop.txt')))
        return False
    print('[build] dep check:', out)
    return True


def ensure_icon():
    if os.path.isfile(ICON_PATH):
        return True
    make_icon = os.path.join(PROJECT_DIR, 'assets', 'make_icon.py')
    print('[build] icon missing, generating:', ICON_PATH)
    r = subprocess.run([sys.executable, make_icon])
    return r.returncode == 0 and os.path.isfile(ICON_PATH)


def main():
    t0 = time.time()
    os.makedirs(BUILD_ROOT, exist_ok=True)
    os.makedirs(WORKPATH, exist_ok=True)

    pyinstaller = os.path.join(VENV_DIR, 'Scripts', 'pyinstaller.exe')
    if not os.path.isfile(pyinstaller):
        # 回退：使用当前 Python 环境 / PATH 中的 pyinstaller
        import shutil
        found = shutil.which('pyinstaller')
        pyinstaller = found or ''
    if not pyinstaller or not os.path.isfile(pyinstaller):
        print('[build] ERROR: pyinstaller not found in venv or PATH:', VENV_DIR)
        print('[build] Install dependencies first: pip install -r requirements-desktop.txt')
        return 1
    for need in (ENTRY, os.path.join(PROJECT_DIR, 'app.py'),
                 os.path.join(PROJECT_DIR, 'templates'), os.path.join(PROJECT_DIR, 'static')):
        if not os.path.exists(need):
            print('[build] ERROR: required path missing:', need)
            return 1
    if not check_deps():
        return 1
    if not ensure_icon():
        print('[build] ERROR: failed to generate icon:', ICON_PATH)
        return 1

    cmd = [
        pyinstaller,
        '--noconfirm',
        '--clean',
        '--onefile',
        '--noconsole',
        '--name', APP_NAME,
        '--icon', ICON_PATH,
        '--add-data', os.path.join(PROJECT_DIR, 'templates') + os.pathsep + 'templates',
        '--add-data', os.path.join(PROJECT_DIR, 'static') + os.pathsep + 'static',
    ]
    for mod in HIDDEN_IMPORTS:
        cmd += ['--hidden-import', mod]
    cmd += [
        '--distpath', DIST_DIR,
        '--workpath', WORKPATH,
        '--specpath', SPECPATH,
        ENTRY,
    ]

    env = dict(os.environ)
    env['PYTHONIOENCODING'] = 'utf-8'
    env['PYTHONUTF8'] = '1'

    print('[build] project :', PROJECT_DIR)
    print('[build] venv    :', VENV_DIR)
    print('[build] build   :', BUILD_ROOT)
    print('[build] dist    :', DIST_DIR)
    print('[build] log     :', LOG_PATH)
    try:
        sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    except Exception:
        pass

    with open(LOG_PATH, 'w', encoding='utf-8') as logf:
        logf.write('[build] cmd: %s\n' % ' '.join('"%s"' % c if ' ' in c else c for c in cmd))
        logf.flush()
        proc = subprocess.Popen(cmd, cwd=PROJECT_DIR, env=env,
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT)
        for raw in proc.stdout:
            line = raw.decode('utf-8', errors='replace').rstrip('\r\n')
            logf.write(line + '\n')
            print(line)
            logf.flush()
        rc = proc.wait()
        logf.write('[build] pyinstaller exit code: %s\n' % rc)

    exe_path = os.path.join(DIST_DIR, APP_NAME + '.exe')
    elapsed = time.time() - t0
    print('[build] exit code: %s, elapsed: %.1fs' % (rc, elapsed))
    if rc != 0 or not os.path.isfile(exe_path):
        print('[build] FAILED: exe not produced:', exe_path)
        return 1
    size = os.path.getsize(exe_path)
    print('[build] EXE=%s' % exe_path)
    print('[build] SIZE=%d bytes (%.2f MB)' % (size, size / 1024.0 / 1024.0))
    print('[build] SPEC=%s' % os.path.join(SPECPATH, APP_NAME + '.spec'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
