# 人脸考勤系统

基于 **CompreFace** 人脸识别 + **Flask** + **SQLite** 的本地人脸考勤系统：班级制人员管理、刷脸签到/签退（自动识别）、三时段考勤规则、考勤报表与 CSV 导出、周 / 月 / 年考勤排行，并且支持打包成 **Windows 桌面 exe** 与制作 **离线一键部署包**（把程序、CompreFace、Docker 镜像和数据库全部装进一个文件夹，拷到另一台电脑双击即可安装）。

所有数据（考勤记录、抓拍照片、人脸特征）都保存在本机，不依赖任何云服务。

![人脸签到](docs/screenshots/checkin.png)

## 功能特性

- **刷脸签到 / 签退（自动识别）**：调用本机 CompreFace 识别服务，摄像头实时画面持续自动识别人脸，无需按键；当天第一次识别为签到、第二次为签退，自动判定正常 / 迟到 / 早退，带提示音与结果展示；识别结果展示 12 秒后自动继续下一位。
- **三时段考勤规则**：默认三个固定时段（09:00–11:30、14:40–17:30、19:30–21:30，可在系统设置中修改或停用）；**任一时段内完成「签到 + 签退」即算出勤**，当日满足后无需再打卡。
- **班级制人员管理**：人员只有「班级 + 姓名」（内部自动生成 CompreFace subject）；支持新增 / 编辑 / 停用 / 删除、搜索，支持本地照片上传、拖拽和「拍照上传」现场拍摄录入人脸；打开「人脸」弹窗时自动启动摄像头。
- **考勤报表**：按日期范围、班级、姓名筛选，筛选条件变化自动刷新；每日明细（班级 / 姓名 / 签到时间 / 签退时间 / 考勤状态 / 相似度）与人员汇总（应出勤、实际出勤、出勤率、迟到、早退、未签退、缺勤、平均签到时间），支持导出 CSV（UTF-8 BOM，Excel 可直接打开）。
- **考勤排行**：按周 / 月 / 年统计每位人员的出勤率并排名（前三名领奖台 + 完整榜单 + 出勤率进度条），支持上一期 / 下一期浏览、回到本期与班级筛选；出勤率相同依次比较实际出勤天数、迟到 / 早退 / 缺勤次数。
- **系统设置**：三个时段、工作日、节假日 / 特殊休息日、CompreFace 地址与 API Key、相似度阈值、人脸检测阈值、是否保存签到抓拍照片、系统名称。
- **Windows 桌面 exe**：PyInstaller + pywebview 打包，独立窗口运行（无浏览器地址栏）；自动拉起 Docker Desktop / CompreFace，启动时显示启动页；端口被占用自动切换（5050–5060）；摄像头自动授权；pywebview 不可用时回退 Edge 应用窗口。
- **离线一键部署包**：`一键安装.bat` 自动检测环境、启用 WSL2 / 安装 Docker Desktop、导入 5 个 CompreFace 镜像、恢复数据库、部署程序并创建桌面快捷方式；支持重启后续装、幂等重跑、重复运行保留已录入人脸。

## 界面截图

| 考勤排行 | 考勤报表 · 每日明细 |
| --- | --- |
| ![考勤排行](docs/screenshots/ranking.png) | ![每日明细](docs/screenshots/report-detail.png) |

| 考勤报表 · 人员汇总 | 人员管理 |
| --- | --- |
| ![人员汇总](docs/screenshots/report-summary.png) | ![人员管理](docs/screenshots/employees.png) |

| 系统设置 |
| --- |
| ![系统设置](docs/screenshots/settings.png) |

> 截图使用虚构演示数据（示例1班 / 示例2班：张三、李四、王五、赵六、钱七、孙八、周九、吴十）与演示摄像头画面，不包含任何真实人员信息。

## 技术栈与架构

- **后端**：Python 3.10+（开发验证使用 3.12）、Flask 3、requests、SQLite（Python 内置 `sqlite3`）
- **前端**：原生 HTML / CSS / JavaScript，无任何 CDN 或外部依赖
- **人脸识别**：CompreFace 1.2.0（5 个 Docker 容器：postgres-db、admin、api、fe、core；接口地址默认 `http://127.0.0.1:8000`）
- **桌面端**：pywebview（Edge WebView2 原生窗口）+ PyInstaller onefile
- **离线部署**：PowerShell 安装脚本 + Docker Desktop 离线安装器 + WSL2 安装包 + `docker save` 镜像归档 + `pg_dump` 数据库快照

```
┌─────────────────────────── 桌面窗口 / 浏览器 ───────────────────────────┐
│  签到页      考勤报表      考勤排行      人员管理      系统设置          │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ HTTP (127.0.0.1:5050)
┌───────────────────────────────▼────────────────────────────────────────┐
│  Flask 应用 (app.py / desktop.py)                                        │
│  ├─ SQLite: data/attendance.db  (employees / attendance / face_images / settings)
│  ├─ 抓拍照片: data/photos/YYYY-MM-DD/*.jpg                              │
│  └─ 调用 CompreFace REST API (x-api-key)                                 │
└───────────────────────────────┬────────────────────────────────────────┘
                                │ HTTP (127.0.0.1:8000)
┌───────────────────────────────▼────────────────────────────────────────┐
│  CompreFace 1.2.0 (Docker Compose，5 个容器)                             │
│  compreface-ui / admin / api / core + PostgreSQL (frs)                  │
└────────────────────────────────────────────────────────────────────────┘
```

## 快速开始（源码运行）

### 1. 准备 CompreFace 人脸识别服务

需要本机已安装 Docker Desktop（Windows 上使用 WSL2 后端）。

```bash
cd deploy/compreface
cp .env.example .env
docker compose up -d
```

首次启动约需 30 秒～2 分钟，访问 `http://localhost:8000/` 注册管理员账号，然后：

1. 新建应用（例如 `kaoqin`）；
2. 在应用中新建 **RECOGNITION** 类型的人脸识别服务（例如 `attendance`）；
3. 复制该服务的 **API Key** 备用。

> `deploy/compreface/docker-compose.yml` 来自 CompreFace 官方部署文件（v1.2.0），`.env` 中仅调整了 Java 堆内存参数，未包含任何密钥。

### 2. 启动考勤系统

```bash
python -m pip install -r requirements.txt
python app.py
```

打开 `http://127.0.0.1:5050/checkin`：进入「系统设置」填写 CompreFace 地址（默认 `http://127.0.0.1:8000`）和上一步的 API Key，点击「测试 CompreFace 连接」，保存即可。

Windows 下也可以双击 `start.bat` 启动、`stop.bat` 停止。

### 3. 用演示数据体验界面

不想马上录入人脸？可以用内置脚本生成虚构的演示人员与考勤记录（张三、李四……示例1班 / 示例2班）：

```bash
python scripts/seed_demo.py --data-dir demo-data
set KAOQIN_DATA_DIR=demo-data     # PowerShell: $env:KAOQIN_DATA_DIR="demo-data"
python app.py
```

演示数据写入独立目录，不会影响 `data/` 下的真实考勤库；截图即由这份演示数据生成。

## 考勤规则（固定班 · 最多三个时段）

默认时段：**第1时段 09:00–11:30、第2时段 14:40–17:30、第3时段 19:30–21:30**（可在系统设置中修改时间或启用/停用；最多 3 个，至少启用 1 个，时段不能重叠）。

**任一个时段内完成「签到 + 签退」即算出勤**（当日满足后无需再打卡）。

每个时段 `[开始 S, 结束 E]` 的打卡窗口：

| 窗口 | 时间范围 | 结果 |
| --- | --- | --- |
| 正常签到 | 从时段开放到 `S+20min` | 正常 |
| 迟到签到 | `S+20min` ～ `S+50min` | 迟到 |
| 缺卡时段 | `S+50min` ～ `E-50min` | 无法打卡 |
| 早退签退 | `E-50min` ～ `E-20min` | 早退 |
| 正常签退 | `E-20min` 至时段关闭 | 正常 |

- 首时段开放时间 = `S-2h`，末时段关闭时间 = `E+3h`；
- 相邻时段以「前一时段结束与后一时段开始的中点」衔接（例如 11:30 与 14:40 之间以 13:05 / 13:06 为界）；
- 工作日无打卡：当天显示「待签到」，过去的工作日记「缺勤」；非工作日不计缺勤；
- 只签到未签退：当天「待签退」，之后记「未签退」；只有签退记「未签到」；
- 签到与签退不在同一时段记「未完成签到签退」；
- 出勤率 = 完成签到 + 签退的天数 ÷ 应出勤天数。

## 打包成 Windows 桌面 exe

需要 Windows 10/11 64 位，并已安装 [edge WebView2 Runtime](https://developer.microsoft.com/microsoft-edge/webview2/)（Windows 11 与新版 Windows 10 通常自带）。

```bat
python -m venv .venv
.venv\Scripts\python.exe -m pip install -r requirements-desktop.txt
build-exe.bat
```

构建产物：`dist\人脸考勤系统.exe`（onefile、无控制台窗口、带应用图标，约 14.5 MB）。

桌面启动器（`desktop.py`）的行为：

- 在进程内后台线程启动 Flask 服务，打开独立原生窗口（标题「人脸考勤系统」，约 1280×860，可缩放）；关闭窗口即退出；
- 启动时检查 CompreFace：未运行时自动尝试启动 Docker Desktop 并在 CompreFace 目录执行 `docker compose up -d`，等待期间显示「正在启动人脸识别服务」启动页；
- 自动允许摄像头（WebView2 `--use-fake-ui-for-media-stream`），保证签到页 `getUserMedia` 可用；
- 端口 5050 已被本系统占用时直接复用；被其他程序占用时自动尝试 5050–5060；
- pywebview 初始化失败时回退到 Edge `--app` 独立窗口模式；
- 支持参数 / 环境变量：

| 参数 | 环境变量 | 说明 |
| --- | --- | --- |
| `--port <端口>` | `KAOQIN_PORT` | 首选端口（默认 5050） |
| `--browser` | — | 强制用 Edge `--app` 窗口或默认浏览器打开 |
| `--no-window` | — | 只启动本地服务（调试用） |
| `--no-compreface` | — | 不尝试自动拉起 CompreFace |
| — | `KAOQIN_DATA_DIR` | 指定数据目录（`attendance.db`、`photos`、日志） |
| — | `KAOQIN_COMPREFACE_DIR` | 指定 CompreFace 的 `docker-compose.yml` 所在目录 |
| — | `KAOQIN_BUILD_VENV` / `KAOQIN_BUILD_DIR` | 构建 exe 时指定构建虚拟环境 / 中间目录 |

## 制作离线一键部署包

部署包可以把整个系统（考勤 exe、考勤数据、CompreFace 配置 / 数据库 / 镜像、WSL 与 Docker Desktop 安装器、安装脚本和文档）装进一个文件夹，目标电脑**完全不需要联网**即可安装。

仓库不包含大型二进制文件和第三方安装器（Docker Desktop 安装器、WSL 安装包、约 2.1 GB 的 CompreFace 镜像归档、构建出的 exe），需要在制作机上按以下步骤组装：

1. **构建 exe**：按上一节生成 `dist\人脸考勤系统.exe`。
2. **准备 CompreFace 源目录**：把 `deploy\compreface\docker-compose.yml` 与 `.env` 放到与项目目录同级的 `CompreFace\` 目录（或运行时用 `-CompreFaceDir` 指定），并已经用 `docker compose up -d` 运行起 5 个容器。
3. **准备部署包目录**：创建与项目目录同级的 `dist\人脸考勤系统-部署包\`，在其中放入：
   - `一键安装.bat`（来自 `deploy\一键安装.bat`）
   - `install\install.ps1`（来自 `deploy\install\install.ps1`）
   - `install\Docker Desktop Installer.exe`、`install\wsl.3.0.5.0.x64.msi`（自行从官方渠道下载的离线安装器）
   - `部署说明.md`、`使用说明.txt`（来自 `docs\`）
4. **刷新部署包**（复制 exe 与考勤数据、同步 compose 与 `.env`、导出 CompreFace 数据库、导出镜像）：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File deploy\update-package.ps1 -Images
   ```
   首次使用 `-Images` 会执行 `docker save` + gzip 生成 `compreface\images\compreface-images.tar.gz`（约 2.1 GB，需数分钟）。以后录入新人脸或修改配置后，直接运行 `deploy\更新部署包.bat`（默认跳过镜像导出）即可刷新。

目标电脑上的安装流程：把整个部署包文件夹复制到本地磁盘 → 双击 `一键安装.bat` → UAC 点「是」→（若提示重启则重启后自动续装）→ 完成。安装到 `C:\kaoqin`，并在公共桌面与开始菜单创建「人脸考勤系统」快捷方式。详细步骤、可选参数、数据备份迁移与常见问题见 [docs/部署说明.md](docs/部署说明.md)，日常操作见 [docs/使用说明.txt](docs/使用说明.txt)。

安装脚本常用参数（`powershell -NoProfile -ExecutionPolicy Bypass -File install\install.ps1 <参数>`）：

| 参数 | 作用 |
| --- | --- |
| `-CheckOnly` | 只读检测环境，不修改系统、不写文件、不需要管理员权限 |
| `-SkipLaunch` | 安装完成后不自动启动考勤程序 |
| `-NoPopup` | 不弹出提示框（便于无人值守 / 自动化测试） |
| `-ResetCompreFace` | 强制清空 `frs` 数据库并从包内 `frs.sql` 重新恢复人脸库 |
| `-Resume` | 重启 / 重新登录后由 RunOnce 调用续装 |

## 目录结构

```
face-attendance-system/
├─ app.py                      # Flask 后端：页面 + REST API + SQLite + CompreFace 对接 + 三时段规则
├─ desktop.py                  # 桌面启动器：后台起服务 + pywebview 窗口 + 自动拉起 CompreFace + 端口/回退处理
├─ build_exe.py / build-exe.bat# PyInstaller 构建脚本
├─ requirements.txt            # 运行依赖（flask、requests）
├─ requirements-desktop.txt    # 桌面构建依赖（pywebview、pyinstaller）
├─ start.bat / stop.bat        # 源码模式启动 / 停止（Windows）
├─ assets/                     # 应用图标（app.ico）、图标生成脚本
├─ templates/                  # 页面模板
│  ├─ base.html                # 顶部导航与页脚
│  ├─ checkin.html             # 签到页（摄像头 + 结果 + 今日考勤）
│  ├─ report.html              # 考勤报表（每日明细 / 人员汇总 / 导出）
│  ├─ ranking.html             # 考勤排行（周 / 月 / 年出勤率排名）
│  ├─ employees.html           # 人员管理（列表 + 人脸弹窗）
│  └─ settings.html            # 系统设置（三时段 / 工作日 / CompreFace）
├─ static/
│  ├─ css/style.css
│  └─ js/{checkin,report,ranking,employees,settings}.js
├─ scripts/
│  └─ seed_demo.py             # 生成虚构演示数据（README 截图与界面体验）
├─ deploy/
│  ├─ 一键安装.bat             # 部署包安装入口（UAC 提权 → install\install.ps1）
│  ├─ install/install.ps1      # 一键安装脚本（WSL / Docker / 镜像 / 数据库 / 快捷方式 / 重启续装）
│  ├─ 更新部署包.bat / update-package.ps1  # 刷新部署包（重建 exe、pg_dump、复制数据、可选导出镜像）
│  └─ compreface/
│     ├─ docker-compose.yml    # CompreFace 1.2.0 五容器编排
│     └─ .env.example          # 配置示例（复制为 .env 使用）
├─ docs/
│  ├─ 部署说明.md              # 部署包使用与维护说明
│  ├─ 使用说明.txt             # 给最终使用人员的日常操作说明
│  └─ screenshots/             # README 截图（演示数据）
└─ data/                       # 运行时数据（已 .gitignore：attendance.db、photos、日志）
```

## 数据库表

- `employees`：人员（`id`、`class_name` 班级、`name` 姓名、`subject` 内部 CompreFace 标识、`active` 在职状态、`created_at`）
- `attendance`：考勤记录（`employee_id`、`subject`、班级 / 姓名快照、`work_date`、`slot_index` 时段序号、`check_type` = `in`/`out`、`check_time`、`similarity`、`source`、`photo`、`created_at`；`UNIQUE(subject, work_date, slot_index, check_type)`）
- `face_images`：人员人脸照片记录（关联 CompreFace 返回的 `image_id` 与文件名）
- `settings`：键值配置（系统名称、时段 JSON、工作日、节假日、阈值、CompreFace 地址、API Key、是否保存照片）

数据库位于数据目录下的 `attendance.db`，启动时自动建表并写入默认设置；旧版本（无 `slot_index`）数据库会自动迁移。

## 主要 API

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/`、`/checkin`、`/report`、`/employees`、`/settings` | 页面 |
| POST | `/api/checkin` | 刷脸签到 / 签退（multipart：`file`，可选 `source`） |
| GET | `/api/today` | 今日考勤统计、人员状态与最近事件 |
| GET / POST | `/api/employees` | 人员列表 / 新增人员（`class_name`、`name`） |
| PUT / DELETE | `/api/employees/<id>` | 编辑 / 删除人员（删除同时移除 CompreFace 人脸） |
| GET / POST | `/api/employees/<id>/faces` | 查询 / 上传人脸照片（注册到 CompreFace） |
| DELETE | `/api/employees/<id>/faces/<face_id>` | 删除某张人脸照片 |
| GET | `/api/face-image/<image_id>` | 代理读取 CompreFace 中的人脸图片 |
| GET | `/api/photo/<path>` | 读取本地签到抓拍照片 |
| GET | `/api/report` | 报表数据（`date_from`、`date_to`、`class_name`、`subject`） |
| GET | `/api/report/export` | 导出 CSV（`type=detail` / `summary`） |
| GET | `/api/ranking` | 考勤排行（`period=week/month/year`、`date=YYYY-MM-DD`、`class_name`） |
| GET / PUT | `/api/settings` | 读取 / 保存系统设置 |
| GET | `/api/settings/test` | 测试 CompreFace 连接与 API Key |

## 环境变量

| 变量 | 说明 |
| --- | --- |
| `KAOQIN_PORT` | 服务端口（默认 5050） |
| `KAOQIN_DATA_DIR` | 数据目录（`attendance.db`、`photos`、日志）；默认项目目录（或 exe 同目录 / 上级目录）下的 `data` |
| `KAOQIN_COMPREFACE_DIR` | CompreFace 目录（桌面启动器自动 `docker compose up -d` 时使用） |
| `KAOQIN_BUILD_VENV` / `KAOQIN_BUILD_DIR` | `build_exe.py` 使用的构建虚拟环境 / 中间目录 |

## 隐私与数据说明

- 仓库内**不包含**任何真实人员名单、人脸照片、考勤记录、CompreFace 数据库快照、API Key 或管理员凭据；`data/`、`dist/`、`build/`、`*.log` 均已加入 `.gitignore`。
- 默认 `api_key` 为空，需要在你自己的 CompreFace 服务中创建应用与识别服务后，在「系统设置」中填写。
- 人脸识别（CompreFace 5 个容器）与考勤数据（SQLite + 本地照片目录）全部运行 / 存储在本机，不上传云端。
- 人脸属于敏感个人信息，请妥善保管 `data/` 目录与 CompreFace 的 `frs` 数据库备份，并在录入人脸前取得本人同意。
- README 截图来自 `scripts/seed_demo.py` 生成的虚构演示数据与演示摄像头画面。

## 常见问题

- **签到页提示「无法访问摄像头」**：检查摄像头是否被其他程序（会议软件、相机应用、其他浏览器页）占用；桌面 exe 已自动允许摄像头，浏览器访问时需在地址栏允许权限。`http://127.0.0.1:5050` 属于安全上下文，可直接调用摄像头；若改为局域网访问，需要 HTTPS 才能调用摄像头。
- **提示无法连接人脸识别服务 / API Key 无效**：确认 Docker Desktop 与 CompreFace 容器正在运行（`docker compose ps`），在「系统设置」检查地址与 API Key 并点「测试 CompreFace 连接」。
- **录人脸提示「未检测到人脸」/「照片中有多张人脸」**：使用单人、正面、光线充足、五官无遮挡的照片，每人 1–3 张。
- **部署包安装要多久 / 需要联网吗**：安装全程离线；Docker Desktop 静默安装约 2–5 分钟，镜像导入数分钟，重启续装由 RunOnce 自动完成。
- **如何备份**：关闭程序后复制数据目录下的 `attendance.db` 与 `photos\`；人脸库用 `docker exec compreface-postgres-db pg_dump -U postgres -d frs -f /tmp/frs_backup.sql` 备份（详见 `docs/部署说明.md`）。

## 相关项目

- [exadel-inc/CompreFace](https://github.com/exadel-inc/CompreFace) — 开源人脸识别服务（本项目的识别引擎）
