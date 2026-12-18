#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""生成演示数据（纯虚构人员：张三、李四……示例1班/示例2班），用于体验系统或截取 README 截图。

不会连接 CompreFace，也不需要人脸照片；仅向 SQLite 考勤库写入示例人员与最近若干工作日的考勤记录。
可用于单独的演示数据目录，避免污染真实考勤库：

    python scripts/seed_demo.py --data-dir demo-data
    set KAOQIN_DATA_DIR=demo-data
    python app.py
"""
import argparse
import os
import sqlite3
import sys
from datetime import date, datetime, timedelta

PROJECT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

DEMO_EMPLOYEES = [
    # (班级, 姓名, 内部 subject)
    ('示例1班', '张三', 's_demo_0001'),
    ('示例1班', '李四', 's_demo_0002'),
    ('示例1班', '王五', 's_demo_0003'),
    ('示例1班', '赵六', 's_demo_0004'),
    ('示例2班', '钱七', 's_demo_0005'),
    ('示例2班', '孙八', 's_demo_0006'),
    ('示例2班', '周九', 's_demo_0007'),
    ('示例2班', '吴十', 's_demo_0008'),
]


def parse_args():
    ap = argparse.ArgumentParser(description='生成演示用考勤数据（虚构人员与记录）')
    ap.add_argument('--data-dir', default='',
                    help='考勤数据目录（默认使用环境变量 KAOQIN_DATA_DIR，否则为项目目录下的 data）')
    ap.add_argument('--days', type=int, default=14, help='生成最近多少个工作日的记录（默认 14）')
    return ap.parse_args()


def main():
    args = parse_args()
    if args.data_dir:
        os.environ['KAOQIN_DATA_DIR'] = os.path.abspath(args.data_dir)
    sys.path.insert(0, PROJECT_DIR)
    import app  # 导入时自动初始化数据库（建表、默认设置）

    db_path = app.DB_PATH
    con = sqlite3.connect(db_path)
    con.row_factory = sqlite3.Row
    created_at = datetime.now().strftime('%Y-%m-%d %H:%M:%S')

    # 1) 演示人员（按 subject 幂等写入）
    emp_ids = {}
    for class_name, name, subject in DEMO_EMPLOYEES:
        row = con.execute('SELECT id FROM employees WHERE subject = ?', (subject,)).fetchone()
        if row:
            emp_ids[subject] = row['id']
            con.execute('UPDATE employees SET class_name = ?, name = ?, active = 1 WHERE id = ?',
                        (class_name, name, row['id']))
        else:
            cur = con.execute(
                'INSERT INTO employees(class_name, name, subject, active, created_at) VALUES (?, ?, ?, 1, ?)',
                (class_name, name, subject, created_at),
            )
            emp_ids[subject] = cur.lastrowid

    # 2) 清理旧的演示考勤记录后重新生成
    subjects = [s for _, _, s in DEMO_EMPLOYEES]
    con.execute('DELETE FROM attendance WHERE subject IN (%s)' % ','.join('?' * len(subjects)), subjects)
    con.execute('DELETE FROM face_images WHERE employee_id IN (%s)' % ','.join('?' * len(subjects)),
                [emp_ids[s] for s in subjects])

    def add(subject, work_date, slot_index, check_type, check_time, similarity):
        class_name, name, _ = next(e for e in DEMO_EMPLOYEES if e[2] == subject)
        con.execute(
            '''INSERT INTO attendance
               (employee_id, subject, class_name, name, work_date, slot_index, check_type,
                check_time, similarity, source, photo, created_at)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'demo', NULL, ?)''',
            (emp_ids[subject], subject, class_name, name, work_date, slot_index, check_type,
             check_time, similarity, '%s %s' % (work_date, check_time)),
        )

    today = date.today()
    workdays = []
    d = today - timedelta(days=1)
    while len(workdays) < args.days and (today - d).days < 60:
        if d.isoweekday() <= 5:
            workdays.append(d)
        d -= timedelta(days=1)
    workdays.reverse()

    for idx, day in enumerate(workdays):
        ds = day.isoformat()
        # 示例1班：张三正常、李四迟到（部分日期未签退）、王五早退、赵六缺勤
        add('s_demo_0001', ds, 0, 'in', '08:52:10', 0.9621)
        add('s_demo_0001', ds, 0, 'out', '11:15:32', 0.9583)
        add('s_demo_0002', ds, 0, 'in', '09:31:05', 0.9412)
        if idx % 4 == 3:
            pass  # 未签退
        else:
            add('s_demo_0002', ds, 0, 'out', '11:18:40', 0.9476)
        add('s_demo_0003', ds, 0, 'in', '08:58:22', 0.9534)
        add('s_demo_0003', ds, 0, 'out', '10:51:30', 0.9507)
        # 示例2班：钱七正常、孙八迟到（部分日期早退）、周九正常、吴十缺勤
        add('s_demo_0005', ds, 1, 'in', '14:45:10', 0.9722)
        add('s_demo_0005', ds, 1, 'out', '17:16:02', 0.9688)
        add('s_demo_0006', ds, 1, 'in', '15:08:33', 0.9348)
        if idx % 3 == 2:
            add('s_demo_0006', ds, 1, 'out', '16:55:12', 0.9391)
        else:
            add('s_demo_0006', ds, 1, 'out', '17:20:45', 0.9402)
        add('s_demo_0007', ds, 2, 'in', '19:34:18', 0.9615)
        add('s_demo_0007', ds, 2, 'out', '21:12:09', 0.9659)

    # 3) 今天：部分已完成、部分待签退、其余待签到
    ts = today.isoformat()
    add('s_demo_0001', ts, 0, 'in', '08:53:21', 0.9644)
    add('s_demo_0001', ts, 0, 'out', '11:16:40', 0.9602)
    add('s_demo_0002', ts, 0, 'in', '09:26:48', 0.9421)
    add('s_demo_0002', ts, 0, 'out', '11:19:05', 0.9455)
    add('s_demo_0003', ts, 0, 'in', '08:57:33', 0.9518)  # 已签到，待签退
    add('s_demo_0005', ts, 1, 'in', '14:46:15', 0.9703)
    add('s_demo_0005', ts, 1, 'out', '17:14:38', 0.9677)

    con.commit()
    total = con.execute('SELECT COUNT(*) FROM employees').fetchone()[0]
    att = con.execute('SELECT COUNT(*) FROM attendance').fetchone()[0]
    con.close()
    print('演示数据已写入: %s' % db_path)
    print('  人员: %d 人（示例1班 4 人、示例2班 4 人）' % len(DEMO_EMPLOYEES))
    print('  考勤记录: %d 条（最近 %d 个工作日 + 今天）' % (att, len(workdays)))
    print('  数据库当前人员总数: %d' % total)
    print('下一步: 设置环境变量 KAOQIN_DATA_DIR 指向同一数据目录后运行 python app.py（或启动桌面 exe）')


if __name__ == '__main__':
    main()
