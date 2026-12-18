# -*- coding: utf-8 -*-
"""
人脸考勤系统 - Flask 后端（班级制 + 三个时段）
基于 CompreFace 人脸识别服务 + SQLite 本地数据库
运行: python app.py  (默认 http://127.0.0.1:5050)

考勤规则（固定班，最多三个时段）：
  每个时段 [开始 S, 结束 E]：
    正常签到   [open, S+20min]
    迟到签到   (S+20min, S+50min]
    缺卡时段   (S+50min, E-50min)      —— 无法打卡
    早退签退   [E-50min, E-20min)
    正常签退   [E-20min, close]
  首时段 open = S-2h，末时段 close = E+3h，相邻时段以 (前结束+后开始)/2 为中点衔接。
  任意一个时段内完成「签到+签退」即算出勤（当日满足后无需再打卡）。
"""
import os
import sys
import io
import csv
import json
import uuid
import sqlite3
from datetime import datetime, date, timedelta

import requests
from flask import Flask, render_template, request, jsonify, g, Response, redirect, url_for


def _is_frozen():
    """是否处于 PyInstaller 冻结（打包为 exe）模式"""
    return bool(getattr(sys, 'frozen', False))


def _resolve_resource_dir():
    """模板/静态资源所在目录：冻结时为 PyInstaller 解包目录(_MEIPASS)，开发模式为源码目录"""
    if _is_frozen():
        return getattr(sys, '_MEIPASS', os.path.dirname(os.path.abspath(sys.executable)))
    return os.path.dirname(os.path.abspath(__file__))


def _resolve_data_dir():
    """可写数据目录（attendance.db / photos / 日志）

    优先级：
      1. 环境变量 KAOQIN_DATA_DIR
      2. 冻结模式：exe 同目录/data（若已存在）→ exe 上级目录/data（兼容 dist 布局）→ exe 同目录/data（新建）
      3. 开发模式：源码目录/data
    """
    env_dir = (os.environ.get('KAOQIN_DATA_DIR') or '').strip()
    if env_dir:
        return os.path.abspath(env_dir)
    if _is_frozen():
        exe_dir = os.path.dirname(os.path.abspath(sys.executable))
        same_dir = os.path.join(exe_dir, 'data')
        if os.path.isdir(same_dir):
            return same_dir
        parent_dir = os.path.join(os.path.dirname(exe_dir), 'data')
        if os.path.isdir(parent_dir):
            return parent_dir
        return same_dir
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), 'data')


BASE_DIR = os.path.dirname(os.path.abspath(__file__))
RESOURCE_DIR = _resolve_resource_dir()
DATA_DIR = _resolve_data_dir()
PHOTO_DIR = os.path.join(DATA_DIR, 'photos')
DB_PATH = os.path.join(DATA_DIR, 'attendance.db')
os.makedirs(DATA_DIR, exist_ok=True)
os.makedirs(PHOTO_DIR, exist_ok=True)

app = Flask(__name__,
            template_folder=os.path.join(RESOURCE_DIR, 'templates'),
            static_folder=os.path.join(RESOURCE_DIR, 'static'),
            static_url_path='/static')
app.config['MAX_CONTENT_LENGTH'] = 16 * 1024 * 1024  # 16MB
app.config['JSON_AS_ASCII'] = False

DEFAULT_TIME_SLOTS = [
    {'enabled': True, 'start': '09:00', 'end': '11:30'},
    {'enabled': True, 'start': '14:40', 'end': '17:30'},
    {'enabled': True, 'start': '19:30', 'end': '21:30'},
]

DEFAULT_SETTINGS = {
    'company_name': '人脸考勤系统',
    'time_slots': json.dumps(DEFAULT_TIME_SLOTS, ensure_ascii=False),
    'workdays': '1,2,3,4,5',          # ISO: 1=周一 ... 7=周日
    'holidays': '',                    # 逗号分隔的 YYYY-MM-DD
    'similarity_threshold': '0.80',
    'det_prob_threshold': '0.8',
    'compreface_url': 'http://127.0.0.1:8000',
    'api_key': '',                     # 在「系统设置」中填写 CompreFace 识别服务的 API Key
    'save_photos': '1',
}

WEEKDAY_NAMES = ['周一', '周二', '周三', '周四', '周五', '周六', '周日']

# 固定班图例参数（分钟）
SLOT_IN_NORMAL_AFTER = 20      # 开始后 20 分钟内签到为正常
SLOT_IN_LATE_AFTER = 50        # 开始后 20-50 分钟签到为迟到
SLOT_OUT_EARLY_BEFORE = 50     # 结束前 50-20 分钟签退为早退
SLOT_OUT_NORMAL_BEFORE = 20    # 结束前 20 分钟内签退为正常
SLOT_FIRST_OPEN_BEFORE = 120   # 首时段提前 2 小时开放签到
SLOT_LAST_CLOSE_AFTER = 180    # 末时段结束后 3 小时关闭签退


# ---------------------------------------------------------------------------
# 数据库
# ---------------------------------------------------------------------------
SCHEMA = """
CREATE TABLE IF NOT EXISTS employees (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    class_name TEXT NOT NULL DEFAULT '',
    name TEXT NOT NULL,
    subject TEXT NOT NULL UNIQUE,
    active INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS attendance (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    employee_id INTEGER,
    subject TEXT NOT NULL,
    class_name TEXT NOT NULL DEFAULT '',
    name TEXT NOT NULL,
    work_date TEXT NOT NULL,
    slot_index INTEGER NOT NULL DEFAULT 0,
    check_type TEXT NOT NULL CHECK(check_type IN ('in', 'out')),
    check_time TEXT NOT NULL,
    similarity REAL,
    source TEXT NOT NULL DEFAULT 'camera',
    photo TEXT,
    created_at TEXT NOT NULL,
    UNIQUE(subject, work_date, slot_index, check_type)
);
CREATE INDEX IF NOT EXISTS idx_attendance_date ON attendance(work_date);
CREATE INDEX IF NOT EXISTS idx_attendance_subject ON attendance(subject);

CREATE TABLE IF NOT EXISTS face_images (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    employee_id INTEGER NOT NULL,
    image_id TEXT,
    filename TEXT,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_face_emp ON face_images(employee_id);

CREATE TABLE IF NOT EXISTS settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""


def get_db():
    if 'db' not in g:
        g.db = sqlite3.connect(DB_PATH)
        g.db.row_factory = sqlite3.Row
        g.db.execute('PRAGMA foreign_keys = ON')
    return g.db


@app.teardown_appcontext
def close_db(exc):
    db = g.pop('db', None)
    if db is not None:
        db.close()


def migrate_db(con):
    """旧库升级：attendance 增加 slot_index 列并按新时段窗口回填"""
    con.row_factory = sqlite3.Row
    cols = [r[1] for r in con.execute('PRAGMA table_info(attendance)').fetchall()]
    if not cols or 'slot_index' in cols:
        return
    rows = con.execute('SELECT key, value FROM settings').fetchall()
    settings = dict(DEFAULT_SETTINGS)
    settings.update({r['key']: r['value'] for r in rows})
    slots = build_slot_windows(settings)
    old_rows = con.execute('SELECT * FROM attendance ORDER BY id').fetchall()
    con.executescript('''
        ALTER TABLE attendance RENAME TO attendance_old;
        CREATE TABLE attendance (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            employee_id INTEGER,
            subject TEXT NOT NULL,
            class_name TEXT NOT NULL DEFAULT '',
            name TEXT NOT NULL,
            work_date TEXT NOT NULL,
            slot_index INTEGER NOT NULL DEFAULT 0,
            check_type TEXT NOT NULL CHECK(check_type IN ('in', 'out')),
            check_time TEXT NOT NULL,
            similarity REAL,
            source TEXT NOT NULL DEFAULT 'camera',
            photo TEXT,
            created_at TEXT NOT NULL,
            UNIQUE(subject, work_date, slot_index, check_type)
        );
    ''')
    for r in old_rows:
        slot, _kind = classify_punch(time_to_min_f(r['check_time']), slots)
        slot_index = slot['index'] if slot else 0
        con.execute(
            '''INSERT INTO attendance
               (id, employee_id, subject, class_name, name, work_date, slot_index,
                check_type, check_time, similarity, source, photo, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
            (r['id'], r['employee_id'], r['subject'], r['class_name'], r['name'], r['work_date'],
             slot_index, r['check_type'], r['check_time'], r['similarity'], r['source'],
             r['photo'], r['created_at']),
        )
    con.executescript('''
        DROP TABLE attendance_old;
        CREATE INDEX IF NOT EXISTS idx_attendance_date ON attendance(work_date);
        CREATE INDEX IF NOT EXISTS idx_attendance_subject ON attendance(subject);
    ''')
    con.commit()


def init_db():
    con = sqlite3.connect(DB_PATH)
    con.executescript(SCHEMA)
    for k, v in DEFAULT_SETTINGS.items():
        con.execute('INSERT OR IGNORE INTO settings(key, value) VALUES (?, ?)', (k, v))
    con.commit()
    migrate_db(con)
    con.close()


def get_settings():
    db = get_db()
    s = dict(DEFAULT_SETTINGS)
    for row in db.execute('SELECT key, value FROM settings').fetchall():
        s[row['key']] = row['value']
    return s


def generate_subject():
    """生成 CompreFace 内部 subject（不展示给用户）"""
    return 's_' + uuid.uuid4().hex[:16]


# ---------------------------------------------------------------------------
# 时间与时段工具
# ---------------------------------------------------------------------------
def parse_hhmm(value):
    """'HH:MM' -> 分钟整数；非法返回 None"""
    try:
        parts = str(value).strip().split(':')
        if len(parts) < 2:
            return None
        h, m = int(parts[0]), int(parts[1])
        if not (0 <= h <= 23 and 0 <= m <= 59):
            return None
        return h * 60 + m
    except (ValueError, TypeError):
        return None


def time_to_min_f(value):
    """'HH:MM' 或 'HH:MM:SS' -> 浮点分钟（非法返回 -1）"""
    try:
        parts = str(value).strip().split(':')
        h = int(parts[0])
        m = int(parts[1])
        s = float(parts[2]) if len(parts) > 2 else 0.0
        return h * 60 + m + s / 60.0
    except (ValueError, TypeError, IndexError):
        return -1.0


def min_to_hhmm(minutes):
    minutes = int(round(minutes))
    return '%02d:%02d' % (minutes // 60 % 24, minutes % 60)


def get_slots(settings):
    """读取启用的时段（保留原始序号 index，按开始时间排序）"""
    try:
        raw = json.loads(settings.get('time_slots') or '[]')
    except ValueError:
        raw = []
    if not isinstance(raw, list):
        raw = []
    slots = []
    for pos, item in enumerate(raw[:3]):
        if not isinstance(item, dict) or not item.get('enabled', True):
            continue
        start = parse_hhmm(item.get('start'))
        end = parse_hhmm(item.get('end'))
        if start is None or end is None or end <= start:
            continue
        slots.append({'index': pos, 'start': start, 'end': end})
    slots.sort(key=lambda x: x['start'])
    return slots


def build_slot_windows(settings):
    """计算每个时段的窗口边界（分钟）"""
    slots = get_slots(settings)
    n = len(slots)
    for i, s in enumerate(slots):
        S, E = s['start'], s['end']
        if i == 0:
            open_m = S - SLOT_FIRST_OPEN_BEFORE
        else:
            open_m = (slots[i - 1]['end'] + S) // 2 + 1
        if i == n - 1:
            close_m = E + SLOT_LAST_CLOSE_AFTER
        else:
            close_m = (E + slots[i + 1]['start']) // 2
        s.update({
            'label': '第%d时段' % (s['index'] + 1),
            'start_str': min_to_hhmm(S),
            'end_str': min_to_hhmm(E),
            'open': open_m,
            'close': close_m,
            'in_normal_end': S + SLOT_IN_NORMAL_AFTER,
            'in_late_end': S + SLOT_IN_LATE_AFTER,
            'out_early_start': E - SLOT_OUT_EARLY_BEFORE,
            'out_normal_start': E - SLOT_OUT_NORMAL_BEFORE,
        })
    return slots


def classify_punch(minutes, slots):
    """按时间判断打卡落在哪个时段/窗口。返回 (slot, kind) 或 (None, None)
    kind: in_normal / in_late / missing / out_early / out_normal"""
    for s in slots:
        if s['open'] <= minutes <= s['in_normal_end']:
            return s, 'in_normal'
        if s['in_normal_end'] < minutes <= s['in_late_end']:
            return s, 'in_late'
        if s['in_late_end'] < minutes < s['out_early_start']:
            return s, 'missing'
        if s['out_early_start'] <= minutes < s['out_normal_start']:
            return s, 'out_early'
        if s['out_normal_start'] <= minutes <= s['close']:
            return s, 'out_normal'
    return None, None


def slots_summary(slots):
    if not slots:
        return '未配置时间段'
    return '、'.join('%s %s-%s' % (s['label'], s['start_str'], s['end_str']) for s in slots)


def evaluate_day(records_by_slot, slots, work_date_str, today_str, is_workday):
    """根据当日各时段打卡记录判定当天考勤。
    records_by_slot: {slot_index: {'in': 'HH:MM:SS', 'out': 'HH:MM:SS'}}
    返回 dict(status, status_text, check_in, check_out, slot_index, slot_label) 或 None（非工作日无记录，不展示）"""
    completed = [si for si in sorted(records_by_slot)
                 if 'in' in records_by_slot[si] and 'out' in records_by_slot[si]]
    if completed:
        si = completed[0]
        rec = records_by_slot[si]
        slot = next((s for s in slots if s['index'] == si), None)
        flags = []
        if slot:
            if time_to_min_f(rec['in']) > slot['in_normal_end']:
                flags.append('late')
            if time_to_min_f(rec['out']) < slot['out_normal_start']:
                flags.append('early')
        if not flags:
            code, text = 'normal', '正常'
        else:
            code = '+'.join(flags)
            text = '+'.join({'late': '迟到', 'early': '早退'}[f] for f in flags)
        return {
            'status': code, 'status_text': text,
            'check_in': rec['in'], 'check_out': rec['out'],
            'slot_index': si, 'slot_label': slot['label'] if slot else '',
        }

    all_in = [records_by_slot[si]['in'] for si in sorted(records_by_slot) if 'in' in records_by_slot[si]]
    all_out = [records_by_slot[si]['out'] for si in sorted(records_by_slot) if 'out' in records_by_slot[si]]
    check_in = all_in[0] if all_in else None
    check_out = all_out[-1] if all_out else None

    if not all_in and not all_out:
        if work_date_str == today_str:
            if not is_workday:
                return {'status': 'rest', 'status_text': '休息日', 'check_in': None, 'check_out': None,
                        'slot_index': None, 'slot_label': ''}
            return {'status': 'pending_in', 'status_text': '待签到', 'check_in': None, 'check_out': None,
                    'slot_index': None, 'slot_label': ''}
        if not is_workday:
            return None
        return {'status': 'absent', 'status_text': '缺勤', 'check_in': None, 'check_out': None,
                'slot_index': None, 'slot_label': ''}

    base = {'check_in': check_in, 'check_out': check_out, 'slot_index': None, 'slot_label': ''}
    if all_in and not all_out:
        if work_date_str == today_str:
            return dict(base, status='pending_out', status_text='待签退')
        return dict(base, status='missing_out', status_text='未签退')
    if all_out and not all_in:
        return dict(base, status='missing_in', status_text='未签到')
    return dict(base, status='incomplete', status_text='未完成签到签退')


def parse_workdays(settings):
    result = set()
    for x in str(settings.get('workdays', '')).split(','):
        x = x.strip()
        if x.isdigit() and 1 <= int(x) <= 7:
            result.add(int(x))
    return result


def parse_holidays(settings):
    result = set()
    for x in str(settings.get('holidays', '')).replace('，', ',').split(','):
        x = x.strip()
        if x:
            result.add(x)
    return result


def is_workday(d, settings, workdays=None, holidays=None):
    workdays = workdays if workdays is not None else parse_workdays(settings)
    holidays = holidays if holidays is not None else parse_holidays(settings)
    return d.isoweekday() in workdays and d.isoformat() not in holidays


def compreface_headers(settings):
    return {'x-api-key': settings.get('api_key', '')}


def cf_url(settings, path):
    return settings.get('compreface_url', 'http://127.0.0.1:8000').rstrip('/') + path


def parse_date(value, default=None):
    try:
        return datetime.strptime(value, '%Y-%m-%d').date()
    except (TypeError, ValueError):
        return default


def normalize_time_slots(raw):
    """校验并规范化时间段列表，返回 (cleaned_list, error_message)"""
    if isinstance(raw, str):
        try:
            raw = json.loads(raw)
        except ValueError:
            return None, '时间段格式错误'
    if not isinstance(raw, list) or len(raw) > 3:
        return None, '最多配置 3 个时间段'
    cleaned = []
    for i, item in enumerate(raw):
        if not isinstance(item, dict):
            return None, '时间段格式错误'
        enabled = bool(item.get('enabled', True))
        start_s = str(item.get('start', '')).strip()
        end_s = str(item.get('end', '')).strip()
        if enabled or start_s or end_s:
            sm = parse_hhmm(start_s)
            em = parse_hhmm(end_s)
            if sm is None or em is None:
                return None, '第 %d 个时间段的时间格式应为 HH:MM' % (i + 1)
            if em <= sm:
                return None, '第 %d 个时间段的结束时间必须晚于开始时间' % (i + 1)
            start_s = min_to_hhmm(sm)
            end_s = min_to_hhmm(em)
        cleaned.append({'enabled': enabled, 'start': start_s, 'end': end_s})
    active = sorted([x for x in cleaned if x['enabled']], key=lambda x: x['start'])
    if not active:
        return None, '请至少启用一个时间段'
    for a, b in zip(active, active[1:]):
        if parse_hhmm(b['start']) <= parse_hhmm(a['end']):
            return None, '时间段不能重叠（%s-%s 与 %s-%s）' % (a['start'], a['end'], b['start'], b['end'])
    return cleaned, None


# ---------------------------------------------------------------------------
# 页面路由
# ---------------------------------------------------------------------------
@app.route('/')
def index():
    return redirect(url_for('page_checkin'))


@app.route('/checkin')
def page_checkin():
    settings = get_settings()
    return render_template('checkin.html', active='checkin', settings=settings,
                           slots_summary=slots_summary(build_slot_windows(settings)))


@app.route('/report')
def page_report():
    return render_template('report.html', active='report', settings=get_settings())


@app.route('/ranking')
def page_ranking():
    return render_template('ranking.html', active='ranking', settings=get_settings())


@app.route('/employees')
def page_employees():
    return render_template('employees.html', active='employees', settings=get_settings())


@app.route('/settings')
def page_settings():
    settings = get_settings()
    try:
        raw = json.loads(settings.get('time_slots') or '[]')
    except ValueError:
        raw = []
    if not isinstance(raw, list):
        raw = []
    slots = []
    for i in range(3):
        item = raw[i] if i < len(raw) and isinstance(raw[i], dict) else {}
        slots.append({
            'enabled': bool(item.get('enabled', False)),
            'start': item.get('start', ''),
            'end': item.get('end', ''),
        })
    return render_template('settings.html', active='settings', settings=settings, time_slots=slots)


# ---------------------------------------------------------------------------
# 签到 API
# ---------------------------------------------------------------------------
@app.post('/api/checkin')
def api_checkin():
    settings = get_settings()
    db = get_db()

    file = request.files.get('file')
    if file is None:
        return jsonify(ok=False, code='no_file', message='未收到照片，请重试'), 400
    image_bytes = file.read()
    if not image_bytes:
        return jsonify(ok=False, code='empty_file', message='照片内容为空，请重试'), 400

    source = request.form.get('source', 'camera')
    filename = file.filename or 'capture.jpg'
    mimetype = file.mimetype or 'image/jpeg'

    # 1. 调用 CompreFace 识别
    try:
        resp = requests.post(
            cf_url(settings, '/api/v1/recognition/recognize'),
            headers=compreface_headers(settings),
            params={
                'limit': 1,
                'prediction_count': 1,
                'det_prob_threshold': settings.get('det_prob_threshold', '0.8'),
            },
            files={'file': (filename, image_bytes, mimetype)},
            timeout=30,
        )
    except requests.RequestException:
        return jsonify(ok=False, code='service_down',
                       message='无法连接人脸识别服务，请确认 CompreFace 已启动'), 503

    if resp.status_code != 200:
        cf_msg = ''
        try:
            cf_msg = resp.json().get('message', '')
        except ValueError:
            pass
        if 'No face' in cf_msg:
            return jsonify(ok=False, code='no_face', message='未检测到人脸，请正对摄像头后重试'), 200
        if 'More than one face' in cf_msg:
            return jsonify(ok=False, code='multi_face', message='画面中有多张人脸，请确保只有一人'), 200
        return jsonify(ok=False, code='cf_error',
                       message='识别服务返回错误：%s' % (cf_msg or ('HTTP %d' % resp.status_code))), 200

    result = (resp.json() or {}).get('result') or []
    if not result:
        return jsonify(ok=False, code='no_face', message='未检测到人脸，请正对摄像头后重试'), 200

    face = result[0]
    subjects = face.get('subjects') or []
    if not subjects:
        return jsonify(ok=False, code='no_match', message='未匹配到已登记人员，请先在「人员管理」中录入人脸'), 200

    best = subjects[0]
    subject = str(best.get('subject', ''))
    similarity = float(best.get('similarity', 0) or 0)
    threshold = float(settings.get('similarity_threshold', '0.80'))

    if similarity < threshold:
        return jsonify(ok=False, code='low_similarity',
                       similarity=round(similarity, 4),
                       message='识别相似度不足（%.2f），未能确认身份' % similarity), 200

    emp = db.execute('SELECT * FROM employees WHERE subject = ?', (subject,)).fetchone()
    if emp is None:
        return jsonify(ok=False, code='unknown', similarity=round(similarity, 4),
                       message='识别到未登记人员，请先在「人员管理」中录入'), 200

    # 2. 判断当前时间落在哪个时段的哪个窗口
    now = datetime.now()
    today_str = now.strftime('%Y-%m-%d')
    time_str = now.strftime('%H:%M:%S')

    slots = build_slot_windows(settings)
    base_info = {
        'name': emp['name'], 'class_name': emp['class_name'],
        'similarity': round(similarity, 4), 'check_time': time_str,
    }
    if not slots:
        return jsonify(ok=False, code='no_slots',
                       message='尚未配置考勤时间段，请到「系统设置」中设置'), 200

    slot, kind = classify_punch(time_to_min_f(time_str), slots)
    if slot is None:
        return jsonify(ok=False, code='out_of_window',
                       message='当前不在签到/签退时间段内（%s）' % slots_summary(slots), **base_info), 200
    if kind == 'missing':
        return jsonify(ok=False, code='missing_window',
                       message='当前处于缺卡时段，无法打卡（%s %s-%s）' % (
                           slot['label'], slot['start_str'], slot['end_str']), **base_info), 200

    check_type = 'in' if kind.startswith('in') else 'out'
    punch_status = 'late' if kind == 'in_late' else ('early' if kind == 'out_early' else 'normal')
    status_text = {'normal': '正常', 'late': '迟到', 'early': '早退'}[punch_status]
    slot_desc = '%s %s-%s' % (slot['label'], slot['start_str'], slot['end_str'])

    # 3. 读取今日已有打卡记录
    rows = db.execute(
        'SELECT slot_index, check_type, check_time FROM attendance WHERE subject = ? AND work_date = ?',
        (emp['subject'], today_str),
    ).fetchall()
    by_slot = {}
    for r in rows:
        by_slot.setdefault(r['slot_index'], {})[r['check_type']] = r['check_time']

    # 任意一个时段已完成签到+签退 -> 今日已完成
    satisfied = next((si for si in sorted(by_slot)
                      if 'in' in by_slot[si] and 'out' in by_slot[si]), None)
    if satisfied is not None:
        done_slot = next((s for s in slots if s['index'] == satisfied), None)
        return jsonify(ok=False, code='done',
                       message='%s 今日已完成签到签退（%s），无需再次打卡' % (
                           emp['name'], done_slot['label'] if done_slot else '已出勤'),
                       slot_index=satisfied, slot_label=done_slot['label'] if done_slot else '',
                       check_in=by_slot[satisfied].get('in'), check_out=by_slot[satisfied].get('out'),
                       **base_info), 200

    recs = by_slot.get(slot['index'], {})
    if check_type in recs:
        return jsonify(ok=False, code='duplicate',
                       message='%s 已在%s完成%s（%s）' % (
                           emp['name'], slot['label'], '签到' if check_type == 'in' else '签退',
                           recs[check_type][:5]),
                       slot_index=slot['index'], slot_label=slot['label'],
                       check_in=recs.get('in'), check_out=recs.get('out'), **base_info), 200

    # 4. 保存抓拍照片（可选）
    photo_rel = None
    if settings.get('save_photos') == '1':
        day_dir = os.path.join(PHOTO_DIR, today_str)
        try:
            os.makedirs(day_dir, exist_ok=True)
            ext = 'png' if 'png' in mimetype else ('webp' if 'webp' in mimetype else 'jpg')
            fname = '%s_s%d_%s_%s.%s' % (emp['id'], slot['index'] + 1, check_type,
                                          now.strftime('%H%M%S'), ext)
            with open(os.path.join(day_dir, fname), 'wb') as out:
                out.write(image_bytes)
            photo_rel = '%s/%s' % (today_str, fname)
        except OSError:
            photo_rel = None

    # 5. 写入数据库
    try:
        db.execute(
            '''INSERT INTO attendance
               (employee_id, subject, class_name, name, work_date, slot_index, check_type, check_time,
                similarity, source, photo, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
            (emp['id'], emp['subject'], emp['class_name'], emp['name'], today_str,
             slot['index'], check_type, time_str, similarity, source, photo_rel,
             now.strftime('%Y-%m-%d %H:%M:%S')),
        )
        db.commit()
    except sqlite3.IntegrityError:
        return jsonify(ok=False, code='duplicate', message='请勿重复操作，该时段记录已存在', **base_info), 200

    action_text = '签到' if check_type == 'in' else '签退'
    message = '%s，%s成功（%s）' % (emp['name'], action_text, slot_desc)
    if punch_status == 'late':
        message += ' · 迟到'
    elif punch_status == 'early':
        message += ' · 早退'
    if check_type == 'out':
        if 'in' in recs:
            message += '，今日考勤已完成'
        else:
            message += '（本时段未签到）'

    recs2 = dict(recs)
    recs2[check_type] = time_str
    return jsonify(ok=True, check_type=check_type, action_text=action_text,
                   status=punch_status, status_text=status_text,
                   slot_index=slot['index'], slot_label=slot['label'],
                   check_in=recs2.get('in'), check_out=recs2.get('out'),
                   message=message, **base_info), 200


@app.get('/api/today')
def api_today():
    """今日考勤概览：统计 + 每位人员状态 + 最近扫码事件"""
    settings = get_settings()
    db = get_db()
    today = date.today()
    today_str = today.isoformat()

    rows = db.execute(
        'SELECT * FROM attendance WHERE work_date = ? ORDER BY check_time ASC',
        (today_str,),
    ).fetchall()
    by_emp = {}
    events = []
    for r in rows:
        by_emp.setdefault(r['subject'], {}).setdefault(r['slot_index'], {})[r['check_type']] = r
        events.append({
            'subject': r['subject'], 'class_name': r['class_name'], 'name': r['name'],
            'check_type': r['check_type'], 'check_time': r['check_time'],
            'slot_index': r['slot_index'], 'similarity': r['similarity'],
        })

    slots = build_slot_windows(settings)
    workday = is_workday(today, settings)
    employees = db.execute('SELECT * FROM employees WHERE active = 1 ORDER BY class_name, name').fetchall()
    items = []
    for e in employees:
        recs = by_emp.get(e['subject'], {})
        by_slot = {si: {t: row['check_time'] for t, row in rr.items()} for si, rr in recs.items()}
        ev = evaluate_day(by_slot, slots, today_str, today_str, workday)
        if ev is None:
            ev = {'status': 'rest', 'status_text': '休息日', 'check_in': None, 'check_out': None,
                  'slot_index': None, 'slot_label': ''}
        items.append({
            'subject': e['subject'], 'class_name': e['class_name'], 'name': e['name'],
            'check_in': ev['check_in'], 'check_out': ev['check_out'],
            'status': ev['status'], 'status_text': ev['status_text'],
            'slot_label': ev.get('slot_label', ''),
        })

    active_items = [i for i in items if i['status'] != 'rest']
    signed_in = sum(1 for i in active_items if i['check_in'])
    signed_out = sum(1 for i in active_items if i['check_out'])
    late = sum(1 for i in active_items if 'late' in i['status'])
    stats = {
        'date': today_str,
        'weekday': WEEKDAY_NAMES[today.weekday()],
        'is_workday': workday,
        'total': len(active_items),
        'signed_in': signed_in,
        'signed_out': signed_out,
        'late': late,
        'not_signed': len(active_items) - signed_in,
    }
    events.sort(key=lambda x: x['check_time'], reverse=True)
    return jsonify(ok=True, stats=stats, items=items, events=events[:20])


@app.get('/api/photo/<path:relpath>')
def api_photo(relpath):
    base = os.path.abspath(PHOTO_DIR)
    safe = os.path.abspath(os.path.join(base, relpath))
    try:
        inside = os.path.commonpath([base, safe]) == base
    except ValueError:
        inside = False
    if not inside or not os.path.isfile(safe):
        return jsonify(ok=False, message='not found'), 404
    from flask import send_file
    return send_file(safe)


# ---------------------------------------------------------------------------
# 人员 / 人脸管理 API
# ---------------------------------------------------------------------------
@app.get('/api/employees')
def api_employees():
    db = get_db()
    rows = db.execute(
        '''SELECT e.id, e.class_name, e.name, e.subject, e.active, e.created_at,
                  (SELECT COUNT(*) FROM face_images f WHERE f.employee_id = e.id) AS face_count
           FROM employees e ORDER BY e.class_name, e.name'''
    ).fetchall()
    return jsonify(ok=True, employees=[dict(r) for r in rows])


@app.post('/api/employees')
def api_employee_create():
    data = request.get_json(silent=True) or {}
    class_name = str(data.get('class_name', '')).strip()
    name = str(data.get('name', '')).strip()

    if not class_name:
        return jsonify(ok=False, message='请填写班级'), 400
    if not name:
        return jsonify(ok=False, message='请填写姓名'), 400
    if len(class_name) > 32:
        return jsonify(ok=False, message='班级名称过长（最多 32 个字符）'), 400
    if len(name) > 32:
        return jsonify(ok=False, message='姓名过长（最多 32 个字符）'), 400

    db = get_db()
    subject = generate_subject()
    cur = db.execute(
        'INSERT INTO employees(class_name, name, subject, active, created_at) VALUES (?, ?, ?, 1, ?)',
        (class_name, name, subject, datetime.now().strftime('%Y-%m-%d %H:%M:%S')),
    )
    db.commit()
    return jsonify(ok=True, id=cur.lastrowid, subject=subject,
                   message='%s（%s）添加成功' % (name, class_name))


@app.put('/api/employees/<int:emp_id>')
def api_employee_update(emp_id):
    data = request.get_json(silent=True) or {}
    db = get_db()
    emp = db.execute('SELECT * FROM employees WHERE id = ?', (emp_id,)).fetchone()
    if emp is None:
        return jsonify(ok=False, message='人员不存在'), 404

    class_name = str(data.get('class_name', emp['class_name'])).strip()
    name = str(data.get('name', emp['name'])).strip()
    active = 1 if data.get('active', emp['active']) else 0
    if not class_name:
        return jsonify(ok=False, message='班级不能为空'), 400
    if not name:
        return jsonify(ok=False, message='姓名不能为空'), 400

    db.execute(
        'UPDATE employees SET class_name = ?, name = ?, active = ? WHERE id = ?',
        (class_name, name, active, emp_id),
    )
    # 同步考勤记录里的姓名/班级快照
    db.execute('UPDATE attendance SET class_name = ?, name = ? WHERE subject = ?',
               (class_name, name, emp['subject']))
    db.commit()
    return jsonify(ok=True, message='保存成功')


@app.delete('/api/employees/<int:emp_id>')
def api_employee_delete(emp_id):
    db = get_db()
    emp = db.execute('SELECT * FROM employees WHERE id = ?', (emp_id,)).fetchone()
    if emp is None:
        return jsonify(ok=False, message='人员不存在'), 404

    settings = get_settings()
    warnings = []
    # 删除 CompreFace 中该人员的人脸示例和 subject（失败不影响本地删除）
    try:
        requests.delete(cf_url(settings, '/api/v1/recognition/faces'),
                        headers=compreface_headers(settings),
                        params={'subject': emp['subject']}, timeout=15)
        requests.delete(cf_url(settings, '/api/v1/recognition/subjects/%s' % emp['subject']),
                        headers=compreface_headers(settings), timeout=15)
    except requests.RequestException:
        warnings.append('CompreFace 服务未响应，人脸数据可能仍保留在识别服务中')

    db.execute('DELETE FROM face_images WHERE employee_id = ?', (emp_id,))
    db.execute('DELETE FROM employees WHERE id = ?', (emp_id,))
    db.commit()
    msg = '已删除 %s（%s）（历史考勤记录保留）' % (emp['name'], emp['class_name'])
    if warnings:
        msg += '；' + '；'.join(warnings)
    return jsonify(ok=True, message=msg)


@app.get('/api/employees/<int:emp_id>/faces')
def api_employee_faces(emp_id):
    db = get_db()
    emp = db.execute('SELECT * FROM employees WHERE id = ?', (emp_id,)).fetchone()
    if emp is None:
        return jsonify(ok=False, message='人员不存在'), 404
    rows = db.execute('SELECT * FROM face_images WHERE employee_id = ? ORDER BY id DESC', (emp_id,)).fetchall()
    return jsonify(ok=True, faces=[dict(r) for r in rows])


@app.post('/api/employees/<int:emp_id>/faces')
def api_employee_add_faces(emp_id):
    db = get_db()
    emp = db.execute('SELECT * FROM employees WHERE id = ?', (emp_id,)).fetchone()
    if emp is None:
        return jsonify(ok=False, message='人员不存在'), 404

    files = request.files.getlist('files')
    if not files:
        return jsonify(ok=False, message='请选择至少一张人脸照片'), 400

    settings = get_settings()
    added, errors = [], []
    for file in files:
        data = file.read()
        if not data:
            errors.append('%s：文件为空' % (file.filename or '照片'))
            continue
        filename = file.filename or 'face.jpg'
        mimetype = file.mimetype or 'image/jpeg'
        try:
            resp = requests.post(
                cf_url(settings, '/api/v1/recognition/faces'),
                headers=compreface_headers(settings),
                params={'subject': emp['subject']},
                files={'file': (filename, data, mimetype)},
                timeout=30,
            )
        except requests.RequestException:
            return jsonify(ok=False, message='无法连接人脸识别服务，请确认 CompreFace 已启动'), 503

        if resp.status_code in (200, 201):
            try:
                image_id = resp.json().get('image_id')
            except ValueError:
                image_id = None
            db.execute(
                'INSERT INTO face_images(employee_id, image_id, filename, created_at) VALUES (?, ?, ?, ?)',
                (emp_id, image_id, filename, datetime.now().strftime('%Y-%m-%d %H:%M:%S')),
            )
            db.commit()
            added.append({'filename': filename, 'image_id': image_id})
        else:
            cf_msg = ''
            try:
                cf_msg = resp.json().get('message', '')
            except ValueError:
                pass
            if 'No face' in cf_msg:
                reason = '未检测到人脸'
            elif 'More than one face' in cf_msg:
                reason = '照片中有多张人脸，请使用单人清晰正面照'
            else:
                reason = cf_msg or ('HTTP %d' % resp.status_code)
            errors.append('%s：%s' % (filename, reason))

    if added:
        msg = '成功录入 %d 张人脸照片' % len(added)
        if errors:
            msg += '，%d 张失败' % len(errors)
    else:
        msg = '录入失败：' + '；'.join(errors[:3])
    return jsonify(ok=bool(added), added=len(added), errors=errors, message=msg)


@app.delete('/api/employees/<int:emp_id>/faces/<int:face_id>')
def api_employee_delete_face(emp_id, face_id):
    db = get_db()
    row = db.execute('SELECT * FROM face_images WHERE id = ? AND employee_id = ?', (face_id, emp_id)).fetchone()
    if row is None:
        return jsonify(ok=False, message='记录不存在'), 404
    settings = get_settings()
    if row['image_id']:
        try:
            requests.delete(cf_url(settings, '/api/v1/recognition/faces/%s' % row['image_id']),
                            headers=compreface_headers(settings), timeout=15)
        except requests.RequestException:
            pass
    db.execute('DELETE FROM face_images WHERE id = ?', (face_id,))
    db.commit()
    return jsonify(ok=True, message='已删除该人脸照片')


@app.get('/api/face-image/<image_id>')
def api_face_image(image_id):
    """代理 CompreFace 的人脸示例图片，用于人员管理页缩略图"""
    settings = get_settings()
    try:
        resp = requests.get(
            cf_url(settings, '/api/v1/recognition/faces/%s/img' % image_id),
            headers=compreface_headers(settings), timeout=20,
        )
    except requests.RequestException:
        return jsonify(ok=False, message='face image unavailable'), 502
    if resp.status_code != 200:
        return jsonify(ok=False, message='face image unavailable'), 404
    data = resp.content
    if data[:8] == b'\x89PNG\r\n\x1a\n':
        mime = 'image/png'
    elif data[:4] == b'RIFF' and data[8:12] == b'WEBP':
        mime = 'image/webp'
    else:
        mime = 'image/jpeg'
    return Response(data, mimetype=mime)


# ---------------------------------------------------------------------------
# 报表 API
# ---------------------------------------------------------------------------
def build_report(date_from, date_to, class_name='', subject=''):
    """生成每日明细 + 人员汇总（按三时段规则判定）"""
    settings = get_settings()
    db = get_db()
    workdays = parse_workdays(settings)
    holidays = parse_holidays(settings)
    slots = build_slot_windows(settings)
    today = date.today()

    # 人员列表（按班级/姓名筛选）
    emp_rows = db.execute('SELECT * FROM employees ORDER BY class_name, name').fetchall()
    employees = []
    for e in emp_rows:
        if class_name and e['class_name'] != class_name:
            continue
        if subject and e['subject'] != subject:
            continue
        employees.append(dict(e))
    emp_by_subject = {e['subject']: e for e in employees}

    # 考勤记录
    att_rows = db.execute(
        'SELECT * FROM attendance WHERE work_date >= ? AND work_date <= ?',
        (date_from.isoformat(), date_to.isoformat()),
    ).fetchall()
    records = {}  # (subject, date) -> {slot_index: {'in': row, 'out': row}}
    for r in att_rows:
        if class_name and r['class_name'] != class_name:
            continue
        if subject and r['subject'] != subject:
            continue
        records.setdefault((r['subject'], r['work_date']), {}).setdefault(r['slot_index'], {})[r['check_type']] = r
        # 已删除人员但有历史记录的，也纳入统计展示
        if r['subject'] not in emp_by_subject:
            pseudo = {'id': None, 'subject': r['subject'], 'name': r['name'],
                      'class_name': r['class_name'], 'active': 0, 'created_at': '', '_deleted': True}
            emp_by_subject[r['subject']] = pseudo
            employees.append(pseudo)

    employees.sort(key=lambda e: (e['class_name'], e['name']))

    detail = []
    d = date_from
    day_count = 0
    while d <= date_to and day_count < 400:
        d_iso = d.isoformat()
        wd = d.isoweekday()
        workday = wd in workdays and d_iso not in holidays
        if d > today:
            break
        for e in employees:
            recs = records.get((e['subject'], d_iso))
            by_slot = {}
            if recs:
                for si, rr in recs.items():
                    by_slot[si] = {t: row['check_time'] for t, row in rr.items()}
            ev = evaluate_day(by_slot, slots, d_iso, today.isoformat(), workday)
            if ev is None:
                continue
            sim = None
            if recs:
                target_slot = ev['slot_index'] if ev['slot_index'] is not None else (
                    sorted(recs)[0] if recs else None)
                if target_slot is not None and target_slot in recs:
                    rr = recs[target_slot]
                    if 'in' in rr:
                        sim = rr['in']['similarity']
                    elif 'out' in rr:
                        sim = rr['out']['similarity']
            detail.append({
                'date': d_iso,
                'weekday': WEEKDAY_NAMES[d.weekday()],
                'is_workday': workday,
                'subject': e['subject'],
                'class_name': e['class_name'],
                'name': e['name'],
                'check_in': ev['check_in'],
                'check_out': ev['check_out'],
                'status': ev['status'],
                'status_text': ev['status_text'],
                'slot_index': ev['slot_index'],
                'slot_label': ev['slot_label'],
                'similarity': round(sim, 4) if sim is not None else None,
                'deleted': bool(e.get('_deleted')),
            })
        d += timedelta(days=1)
        day_count += 1

    # 人员汇总
    summary = []
    completed_statuses = ('normal', 'late', 'early', 'late+early')
    for e in employees:
        rows = [r for r in detail if r['subject'] == e['subject']]
        expected = sum(1 for r in rows if r['is_workday'] and r['date'] <= today.isoformat())
        present = sum(1 for r in rows if r['status'] in completed_statuses)
        late = sum(1 for r in rows if 'late' in r['status'])
        early = sum(1 for r in rows if 'early' in r['status'])
        missing_out = sum(1 for r in rows if r['status'] == 'missing_out')
        pending_out = sum(1 for r in rows if r['status'] == 'pending_out')
        missing_in = sum(1 for r in rows if r['status'] == 'missing_in')
        incomplete = sum(1 for r in rows if r['status'] == 'incomplete')
        absent = sum(1 for r in rows if r['status'] == 'absent')
        pending_in = sum(1 for r in rows if r['status'] == 'pending_in')
        in_times = [time_to_min_f(r['check_in']) for r in rows if r['check_in']]
        avg_in = min_to_hhmm(sum(in_times) / len(in_times)) if in_times else ''
        rate = round(present / expected * 100, 1) if expected > 0 else 0.0
        summary.append({
            'subject': e['subject'],
            'class_name': e['class_name'],
            'name': e['name'],
            'expected_days': expected,
            'present_days': present,
            'late_count': late,
            'early_count': early,
            'missing_out_count': missing_out,
            'pending_out_count': pending_out,
            'missing_in_count': missing_in,
            'incomplete_count': incomplete,
            'pending_in_count': pending_in,
            'absent_days': absent,
            'attendance_rate': rate,
            'avg_check_in': avg_in,
            'deleted': bool(e.get('_deleted')),
        })

    # 总计
    totals = {
        'expected_days': sum(s['expected_days'] for s in summary),
        'present_days': sum(s['present_days'] for s in summary),
        'late_count': sum(s['late_count'] for s in summary),
        'early_count': sum(s['early_count'] for s in summary),
        'missing_out_count': sum(s['missing_out_count'] for s in summary),
        'absent_days': sum(s['absent_days'] for s in summary),
        'attendance_rate': 0.0,
    }
    if totals['expected_days'] > 0:
        totals['attendance_rate'] = round(totals['present_days'] / totals['expected_days'] * 100, 1)

    return detail, summary, totals


def _report_params():
    today = date.today()
    first_day = today.replace(day=1)
    date_from = parse_date(request.args.get('date_from'), first_day)
    date_to = parse_date(request.args.get('date_to'), today)
    if date_from > date_to:
        date_from, date_to = date_to, date_from
    class_name = (request.args.get('class_name') or '').strip()
    subject = (request.args.get('subject') or '').strip()
    return date_from, date_to, class_name, subject


def _period_range(period_type, anchor):
    """按周期类型返回 (start_date, end_date)：周=周一~周日，月=自然月，年=自然年"""
    if period_type == 'week':
        start = anchor - timedelta(days=anchor.isoweekday() - 1)
        return start, start + timedelta(days=6)
    if period_type == 'year':
        return date(anchor.year, 1, 1), date(anchor.year, 12, 31)
    start = anchor.replace(day=1)
    nxt = (start + timedelta(days=32)).replace(day=1)
    return start, nxt - timedelta(days=1)


def build_ranking(period_type, anchor, class_name=''):
    """按周 / 月 / 年统计出勤率并排名（复用 build_report 的判定逻辑）

    排序规则：出勤率降序 → 实际出勤天数降序 → 迟到次数升序 → 早退次数升序 → 缺勤天数升序 → 班级 / 姓名。
    """
    period_type = period_type if period_type in ('week', 'month', 'year') else 'month'
    today = date.today()
    if anchor > today:
        anchor = today
    start, end = _period_range(period_type, anchor)
    _detail, summary, _totals = build_report(start, end, class_name, '')
    items = [dict(s) for s in summary if not s.get('deleted')]
    items.sort(key=lambda s: (-s['attendance_rate'], -s['present_days'], s['late_count'],
                              s['early_count'], s['absent_days'], s['class_name'], s['name'], s['subject']))
    for i, item in enumerate(items, 1):
        item['rank'] = i

    cur_start, _cur_end = _period_range(period_type, today)
    if period_type == 'week':
        prev_anchor = start - timedelta(days=7)
        next_start = start + timedelta(days=7)
        iso = start.isocalendar()
        label = '%d年第%d周' % (iso[0], iso[1])
    elif period_type == 'year':
        prev_anchor = date(start.year - 1, 1, 1)
        next_start = date(start.year + 1, 1, 1)
        label = '%d年' % start.year
    else:
        prev_anchor = (start - timedelta(days=1)).replace(day=1)
        next_start = (start + timedelta(days=32)).replace(day=1)
        label = '%d年%d月' % (start.year, start.month)
    next_anchor = next_start.isoformat() if next_start <= cur_start else None

    present = sum(s['present_days'] for s in items)
    expected = sum(s['expected_days'] for s in items)
    totals = {
        'expected_days': expected,
        'present_days': present,
        'attendance_rate': round(present / expected * 100, 1) if expected > 0 else 0.0,
        'late_count': sum(s['late_count'] for s in items),
        'early_count': sum(s['early_count'] for s in items),
        'absent_days': sum(s['absent_days'] for s in items),
    }
    period = {
        'type': period_type,
        'label': label,
        'start': start.isoformat(),
        'end': end.isoformat(),
        'range_text': '%s ~ %s' % (start.strftime('%m-%d'), end.strftime('%m-%d')),
        'is_current': start == cur_start,
        'prev_anchor': prev_anchor.isoformat(),
        'next_anchor': next_anchor,
        'anchor': anchor.isoformat(),
    }
    return {'period': period, 'items': items, 'totals': totals, 'total': len(items)}


@app.get('/api/ranking')
def api_ranking():
    period_type = (request.args.get('period') or 'month').strip().lower()
    anchor = parse_date(request.args.get('date'), date.today())
    class_name = (request.args.get('class_name') or '').strip()
    data = build_ranking(period_type, anchor, class_name)
    classes = [r['class_name'] for r in get_db().execute(
        "SELECT DISTINCT class_name FROM employees WHERE class_name <> '' ORDER BY class_name").fetchall()]
    return jsonify(ok=True, classes=classes, **data)


@app.get('/api/report')
def api_report():
    date_from, date_to, class_name, subject = _report_params()
    detail, summary, totals = build_report(date_from, date_to, class_name, subject)
    classes = [r['class_name'] for r in get_db().execute(
        "SELECT DISTINCT class_name FROM employees WHERE class_name <> '' ORDER BY class_name").fetchall()]
    return jsonify(ok=True, date_from=date_from.isoformat(), date_to=date_to.isoformat(),
                   detail=detail, summary=summary, totals=totals, classes=classes)


@app.get('/api/report/export')
def api_report_export():
    date_from, date_to, class_name, subject = _report_params()
    kind = request.args.get('type', 'detail')
    detail, summary, totals = build_report(date_from, date_to, class_name, subject)

    buf = io.StringIO()
    buf.write('\ufeff')  # BOM，方便 Excel 打开
    w = csv.writer(buf)

    if kind == 'summary':
        w.writerow(['考勤汇总报表', '%s 至 %s' % (date_from.isoformat(), date_to.isoformat())])
        w.writerow(['班级', '姓名', '应出勤天数', '实际出勤天数', '出勤率(%)',
                    '迟到次数', '早退次数', '未签退次数', '缺勤天数', '平均签到时间'])
        for s in summary:
            w.writerow([s['class_name'], s['name'], s['expected_days'],
                        s['present_days'], s['attendance_rate'], s['late_count'],
                        s['early_count'], s['missing_out_count'], s['absent_days'], s['avg_check_in']])
        w.writerow(['合计', '', totals['expected_days'], totals['present_days'],
                    totals['attendance_rate'], totals['late_count'], totals['early_count'],
                    totals['missing_out_count'], totals['absent_days'], ''])
        filename = 'attendance_summary_%s_%s.csv' % (date_from.isoformat(), date_to.isoformat())
    else:
        w.writerow(['考勤明细报表', '%s 至 %s' % (date_from.isoformat(), date_to.isoformat())])
        w.writerow(['日期', '星期', '班级', '姓名', '签到时间', '签退时间', '考勤状态', '时段', '签到相似度'])
        for r in detail:
            w.writerow([r['date'], r['weekday'], r['class_name'], r['name'],
                        r['check_in'] or '', r['check_out'] or '', r['status_text'],
                        r.get('slot_label', ''),
                        ('%.4f' % r['similarity']) if r['similarity'] is not None else ''])
        filename = 'attendance_detail_%s_%s.csv' % (date_from.isoformat(), date_to.isoformat())

    data = buf.getvalue().encode('utf-8')
    return Response(data, mimetype='text/csv; charset=utf-8',
                    headers={'Content-Disposition': 'attachment; filename=%s' % filename})


# ---------------------------------------------------------------------------
# 设置 API
# ---------------------------------------------------------------------------
ALLOWED_SETTINGS = ['company_name', 'workdays', 'holidays',
                    'similarity_threshold', 'det_prob_threshold',
                    'compreface_url', 'api_key', 'save_photos']


@app.get('/api/settings')
def api_settings_get():
    return jsonify(ok=True, settings=get_settings())


@app.put('/api/settings')
def api_settings_put():
    data = request.get_json(silent=True) or {}
    db = get_db()

    # 时间段单独校验
    if 'time_slots' in data:
        cleaned, error = normalize_time_slots(data['time_slots'])
        if error:
            return jsonify(ok=False, message=error), 400
        db.execute('INSERT INTO settings(key, value) VALUES (?, ?) '
                   'ON CONFLICT(key) DO UPDATE SET value = excluded.value',
                   ('time_slots', json.dumps(cleaned, ensure_ascii=False)))

    for key in ALLOWED_SETTINGS:
        if key not in data:
            continue
        value = str(data[key]).strip()
        # 基础校验
        if key in ('similarity_threshold', 'det_prob_threshold'):
            try:
                f = float(value)
                assert 0 < f <= 1
                value = str(round(f, 2))
            except (AssertionError, ValueError):
                return jsonify(ok=False, message='阈值应为 0 到 1 之间的小数'), 400
        elif key == 'save_photos':
            value = '1' if value in ('1', 'true', 'True', 'on', 'yes') else '0'
        elif key == 'compreface_url':
            if not (value.startswith('http://') or value.startswith('https://')):
                return jsonify(ok=False, message='CompreFace 地址应以 http:// 或 https:// 开头'), 400
            value = value.rstrip('/')
        db.execute('INSERT INTO settings(key, value) VALUES (?, ?) '
                   'ON CONFLICT(key) DO UPDATE SET value = excluded.value', (key, value))
    db.commit()
    return jsonify(ok=True, message='设置已保存', settings=get_settings())


@app.get('/api/settings/test')
def api_settings_test():
    """测试 CompreFace 连接与 API Key"""
    settings = get_settings()
    try:
        r = requests.get(cf_url(settings, '/api/v1/recognition/subjects/'),
                         headers=compreface_headers(settings), timeout=10)
    except requests.RequestException:
        return jsonify(ok=False, message='无法连接 CompreFace：%s' % settings.get('compreface_url')), 200
    if r.status_code == 200:
        try:
            subjects = r.json().get('subjects', [])
        except ValueError:
            subjects = []
        return jsonify(ok=True, message='连接成功，当前人脸库中有 %d 个已登记人员（subject）' % len(subjects)), 200
    if r.status_code in (401, 403):
        return jsonify(ok=False, message='API Key 无效或无权限（HTTP %d）' % r.status_code), 200
    return jsonify(ok=False, message='CompreFace 返回异常状态码：HTTP %d' % r.status_code), 200


# ---------------------------------------------------------------------------
# 启动
# ---------------------------------------------------------------------------
init_db()

if __name__ == '__main__':
    # 开发模式：python app.py（默认 5050，可用环境变量 KAOQIN_PORT 指定端口）
    _port = int(os.environ.get('KAOQIN_PORT') or 5050)
    app.run(host='127.0.0.1', port=_port, debug=False, threaded=True)
