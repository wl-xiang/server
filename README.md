# Server Manager

后台服务管理脚本：以守护方式启动任意前台命令，并提供停止、重启、重载、状态查询、健康检查、日志查看、日志滚动/清理与配置自检能力。脚本仅使用 POSIX `sh` 语法，兼容 `dash` 与 `bash`，进程在 SSH 断连后继续常驻运行。另提供 `install` 脚本与 `server.service` 模板，可注册为 systemd 开机自启服务。

## 项目概况

- **进程保活**：`setsid` + `nohup` 回退，服务进入独立会话，SSH 断连不影响服务。
- **进程组管理**：停止时向整个进程组发信号；包装进程意外退出但进程组仍有成员时，`status`/`ps`/`stop` 仍能识别并清理孤儿进程组。
- **PID 身份校验**：PID 文件记录启动时间、进程组、命令、日志路径与 `no_log` 标记；启动时间防止 PID 复用误杀，`pgid` 经数值与归属校验后才用于发信号。
- **启动判定**：至少做一次存活检查；配置健康检查后，启动必须在其就绪后才算成功；健康检查有独立超时与轮询间隔。
- **并发保护**：启动/停止/重启/重载/清理共用一把锁；优先使用 `flock`（无陈旧锁删除竞态），无 `flock` 时回退到带持有者 PID/启动时间的文件锁；支持 `LOCK_WAIT` 等待。
- **启动幂等**：服务运行中再次 `start` 不会重复启动、不会轮转日志（与 `systemctl start` 一致），需要重启请用 `restart`。
- **生命周期**：支持启动前/后钩子、`reload` 命令、停机前/后钩子、退出钩子（`ON_EXIT_COMMAND`），以及可选的 `AUTO_RESTART`。
- **日志追踪**：每次启动写入会话头、记录退出码与停止来源；支持启动时轮转、按日滚动、按大小滚动、按天清理旧备份，以及查看轮转备份。
- **配置隔离**：通过 `.env` 管理环境变量；支持 `--env-file`、`--instance` 与 `--set KEY=VALUE` 全量覆盖。
- **安全基线**：默认 `umask 077` 创建 PID/日志/状态文件；`.env` 不允许覆盖 `IFS`、`LD_PRELOAD` 等管理器关键变量；服务 `PATH` 与管理器 `PATH` 隔离；支持 `HIDE_COMMAND`。
- **诊断能力**：`config`、`configtest`、`doctor`、`status --json`、`health`、`version`。
- **systemd 集成**：`server.service` + `install enable/disable/status`，unit 使用 `Type=forking` + `PIDFile` 跟踪进程，异常退出由 `Restart=on-failure` 拉起。
- **统一输出**：控制台输出为英文；仅在 TTY 下输出颜色（遵循 `NO_COLOR`）。

## 目录结构

```
.
├── server                  # 服务管理脚本（主入口）
├── install                 # systemd 开机自启安装脚本（enable/disable/status）
├── server.service          # systemd unit 模板（由 install 渲染）
├── test_server.py          # 用于测试/演示的示例前台服务
├── tests/run.sh            # 自动化回归测试
├── .github/workflows/ci.yml# CI：语法检查、shellcheck、unit 校验、dash/bash/busybox 测试
├── docs/review/            # 代码审查报告
├── .env.example            # 环境变量配置模板
├── .gitignore
└── README.md
```

运行时会在脚本目录（或 `STATE_DIR`）下产生：

```
server.pid               # PID 与进程元数据（含 log_file/no_log）
.server.pid.lock         # flock 锁文件（持久存在，内容为当前持有者）
.server.pid.exit         # 最近一次退出状态（status=... time=...）
.server.pid.state        # start_count / last_start_at / last_stop_at
.server.pid.start.<pid>  # 启动窗口内 runner 上报 PID 的临时文件
.server.pid.runner.<pid> # 启动窗口内私有 runner 脚本（启动后删除）
logs/server.log          # 当前日志
logs/server.log.bak.N    # 轮转备份
```

## 快速开始

```bash
cp .env.example .env
# 编辑 .env，填写 START_COMMAND
./server start
./server status
./server logs -f
./server stop
```

示例（不写 `.env`，直接命令行指定）：

```bash
./server start --command "python3 test_server.py"
./server --set START_COMMAND="python3 test_server.py" --set STOP_TIMEOUT=10 start
```

### 开机自启（systemd）

```bash
# root：安装到 /etc/systemd/system 并 enable
./install enable
# 普通用户：安装到 ~/.config/systemd/user 并 enable
./install --user enable

./install status            # 查看安装/启用/运行状态
./install enable --now      # enable 后立即 start
./install disable           # 取消开机自启并移除已安装的 unit
./install uninstall         # disable 的别名
./install --unit-name demo enable  # 安装为 demo.service（多实例）
./install --dry-run enable  # 只打印将要写入的 unit 与执行的 systemctl 命令
./install --version
```

`install` 从 `server.service` 模板渲染当前目录的绝对路径，并通过 `server config` 获取生效的 `PID_FILE`、`STOP_TIMEOUT`、`START_WAIT`、`HEALTH_TIMEOUT`，据此生成 `PIDFile=` 与 `TimeoutStartSec=`/`TimeoutStopSec=`。unit 使用 `Type=forking` + `PIDFile=` 跟踪包装进程，服务异常退出时由 systemd 按 `Restart=on-failure` 拉起；正常停止仍通过 `./server stop` 完成。

> systemd 服务不会继承安装时的 shell 环境，持久配置请写在 `.env` 中；修改安装目录、`STATE_DIR`、`PID_FILE_NAME` 或超时配置后需重新执行 `./install enable`。用户级 unit 需开启 lingering（`loginctl enable-linger <user>`）才能在未登录时随开机启动，`install` 会检测并提示。默认 unit 名为 `server.service`，多实例可用 `--unit-name NAME` 生成 `NAME.service`。

## 命令说明

| 命令 | 说明 |
|------|------|
| `start` | 后台启动服务，包含 preflight、启动前/后钩子与启动校验；服务已在运行时不重复启动；`--foreground` 可前台调试 |
| `stop` | 优雅停止（SIGTERM），超时后升级 SIGKILL；支持 `--force` 与 `--timeout` |
| `shutdown` | 立即强制停止（SIGKILL；等价于 `stop --force`） |
| `restart` | 重启服务；未运行时直接启动；缺失 `START_COMMAND` 时可回退使用 PID 文件记录的 `cmd` |
| `reload` | 对运行中的服务执行 `RELOAD_COMMAND` |
| `status` | 查看状态，支持 `--json`、`--quiet`、`--no-health`；退出码见下文 |
| `health` | 执行 `HEALTH_COMMAND` 并输出结果 |
| `paths` | 以 `KEY=VALUE` 形式输出解析后的路径 |
| `config` | 以 `KEY=VALUE` 形式输出解析后的完整配置 |
| `configtest` | 校验配置值、`START_COMMAND`/`RELOAD_COMMAND` 语法与 `WORK_DIR` |
| `doctor` | 检查配置、目录可写性、`/proc`、必需/可选命令与 `.env` |
| `ps` | 列出服务的整棵进程树；包装进程退出后列出进程组成员 |
| `logs` | 查看日志，支持 `-n`、`-f`、`-b N`（轮转备份）、`--all` |
| `clean` | 清理日志、轮转备份与崩溃残留临时文件；`--state` 同时清理状态文件 |
| `version` | 输出版本号 |
| `help` | 显示帮助 |

### 全局选项（位于命令之前）

| 选项 | 说明 |
|------|------|
| `--env-file FILE` | 从 FILE 加载配置（默认 `<脚本目录>/.env`；显式指定但文件不存在时报错） |
| `--set KEY=VALUE` | 覆盖任意配置项，优先级最高（可重复） |
| `--instance NAME` | 当 `PID_FILE_NAME`/`LOG_FILE_NAME` 未设置时，默认使用 `NAME.pid`/`NAME.log` |
| `--version`, `-V` | 输出版本并退出 |

### status 退出码

| 退出码 | 含义 |
|--------|------|
| `0` | 运行中（配置了 `HEALTH_COMMAND` 且检查通过，或未配置健康检查） |
| `1` | 运行中，但健康检查失败 |
| `3` | 未运行（LSB 约定） |

`status` 会显示启动命令、日志路径、运行时长（主进程存活且 `/proc` 可用时）与健康状态；停止状态下优先读取 `.server.pid.exit`，缺失时回退到当前/轮转日志里的最后一次退出记录，并显示 `start_count`。

`status --json` 输出单行 JSON，字段包括：`status`、`pid`、`pgid`、`main_alive`、`log`、`command`、`health`、`exit_status`、`exit_time`、`last_exit`、`uptime_seconds`、`starts`。`--quiet` 只保留退出码。`--no-health` 跳过健康检查。

### paths / config / configtest / doctor

- `./server paths`：输出 `SCRIPT_DIR`、`LOG_DIR`、`LOG_FILE`、`STATE_DIR`、`PID_FILE`、`LOCK_FILE`、`WORK_DIR`，每行 `KEY=VALUE`。路径已按 `.env` 与相对路径规则解析为绝对路径。
- `./server config`：在 `paths` 基础上输出 `EXIT_FILE`、`STATE_FILE`、`ENV_FILE`、`INSTANCE`、超时/日志/钩子/命令等全部生效配置。
- `./server configtest`：校验数值/文件名配置、`START_COMMAND` 与 `RELOAD_COMMAND` 的 shell 语法、`WORK_DIR` 是否存在；不创建目录。
- `./server doctor`：执行更完整的诊断，包括目录可用性、`/proc`、`awk/sed/grep/head/tail/tr/cut/date` 必需命令、`setsid/timeout/flock/readlink/getconf` 可选命令与 `.env` 是否存在。

### ps

列出当前服务的整棵进程树：以 PID 文件记录的包装进程为根，按父子关系逐层缩进，显示 PID、父 PID、进程组、状态、运行时长和命令行。若包装进程已退出但进程组仍有成员，则列出该进程组的成员。服务未运行时退出码为 `3`。

```
$ ./server ps
Server process tree (PID: 868183, PGID: 868183, 2 process(es)):
  PID     PPID    PGID    STATE ELAPSED    COMMAND
  868183  1800    868183  S     01:20:15   sh -c (wrapper) python3 app.py
    868184  868183  868183  S     01:20:15   python3 app.py
```

第一行的 PID 是包装 shell，业务进程是它的后代；`stop` 时整个进程组都会收到信号。

### start / restart 选项

| 选项 | 说明 |
|------|------|
| `-c, --command CMD` | 设置启动命令 |
| `-b, --before CMD` | 启动前执行的命令（失败则中止启动） |
| `-a, --after CMD` | 启动后执行的命令（失败仅告警） |
| `--no-log` | 不写日志文件，丢弃全部服务输出 |
| `--log` | 强制写日志（覆盖 `.env` 中的 `NO_LOG=1`） |
| `--log-rotate` | 开启按日滚动（见下文） |
| `--no-log-rotate` | 关闭按日滚动（覆盖 `.env` 中的 `LOG_ROTATE_DAILY=1`） |
| `--foreground` | 前台运行并直接输出，用于调试；不写 PID 文件、不后台化 |
| `-h, --help` | 显示帮助 |

`start --foreground` 会执行 `BEFORE_COMMAND`、在当前终端运行 `START_COMMAND`、随后执行 `AFTER_COMMAND`，并把业务退出码作为自己的退出码。

### stop / shutdown 选项

| 选项 | 说明 |
|------|------|
| `-f, --force` | 强制停止（SIGKILL），等价于 `shutdown` |
| `--timeout SECONDS` | 本次停止覆盖 `STOP_TIMEOUT` |

`stop` 先执行 `BEFORE_STOP_COMMAND`（失败则中止停止），向进程组发送 SIGTERM，等待超时后升级 SIGKILL；成功后执行 `AFTER_STOP_COMMAND` 与 `ON_EXIT_COMMAND`（失败仅告警）。

### logs 选项

| 选项 | 说明 |
|------|------|
| `-n, --lines NUM` | 只显示最后 NUM 行（非负整数，不允许前导零） |
| `-f, --follow` | 持续跟踪日志（探测并使用 `tail -F`，不支持时使用 `tail -f`，不会因运行期失败重复启动 tail） |
| `-b, --backup N` | 读取轮转备份 `.bak.N` |
| `-a, --all` | 按从旧到新的顺序输出所有备份与当前日志（不能与 `--follow`/`--backup` 同用） |

默认输出整个日志文件（不是最后 10 行）。

### clean 选项

| 选项 | 说明 |
|------|------|
| `-y, --yes` | 跳过确认；非交互环境必须显式指定 |
| `-n, --dry-run` | 只列出将被删除的文件 |
| `--state` | 同时删除 `.server.pid.exit` 与 `.server.pid.state` |

服务运行时拒绝清理。标准输入为 TTY 且未指定 `-y` 时会要求确认，取消返回 0；非交互环境（cron/CI）下未指定 `-y` 会直接报错拒绝。确认发生在获取互斥锁之前，未及时回答不会阻塞 `start`/`stop` 等命令。除当前日志与 `.bak.N` 外，`clean` 也会清理 `server.log.hook.*`、`server.pid.tmp.*`、`.server.pid.start.*`、`.server.pid.runner.*` 等崩溃残留临时文件。

## 环境变量配置

所有参数均可通过 `.env`、shell 环境变量、`--set KEY=VALUE` 或对应命令行开关设置。

| 变量 | 是否必填 | 默认值 | 说明 |
|------|----------|--------|------|
| `START_COMMAND` | `start`/`restart` 必填 | - | 启动命令，支持完整 shell 语法 |
| `BEFORE_COMMAND` | 可选 | 空 | 启动前执行的命令，非 0 退出则中止启动 |
| `AFTER_COMMAND` | 可选 | 空 | 启动后执行的命令，失败仅告警 |
| `HEALTH_COMMAND` | 可选 | 空 | 就绪/健康检查命令，退出 0 视为健康 |
| `RELOAD_COMMAND` | 可选 | 空 | `reload` 执行的命令 |
| `BEFORE_STOP_COMMAND` | 可选 | 空 | 停止前执行的命令，非 0 退出则中止停止 |
| `AFTER_STOP_COMMAND` | 可选 | 空 | 停止后执行的命令，失败仅告警 |
| `ON_EXIT_COMMAND` | 可选 | 空 | 服务退出时执行的命令（自退出与管理器停止均触发） |
| `HIDE_COMMAND` | 可选 | `0` | 为真值时在 PID 元数据与日志会话头中隐藏 `START_COMMAND` |
| `LOG_DIR` | 可选 | `logs` | 日志目录，相对路径基于脚本目录 |
| `LOG_FILE_NAME` | 可选 | `server.log` | 日志文件名（不能含 `/`、通配符，也不能是 `.` 或 `..`） |
| `LOG_MAX_BACKUPS` | 可选 | `2` | 日志备份保留份数；`0` 表示不保留备份 |
| `LOG_MAX_SIZE` | 可选 | `0` | 当前日志超过该字节数时由 watcher 轮转；`0` 关闭 |
| `LOG_MAX_AGE_DAYS` | 可选 | `0` | 启动时清理超过该天数的 `.bak.N`；`0` 关闭 |
| `NO_LOG` | 可选 | `0` | 等价 `--no-log`；`--log` 可覆盖 |
| `LOG_ROTATE_DAILY` | 可选 | `0` | 等价 `--log-rotate`；`--no-log-rotate` 可覆盖 |
| `LOG_ROTATE_INTERVAL` | 可选 | `300` | watcher 检查日切/大小滚动的间隔秒数 |
| `STATE_DIR` | 可选 | 脚本目录 | PID/锁/退出状态/状态文件目录，相对路径基于脚本目录 |
| `PID_FILE_NAME` | 可选 | `server.pid` | PID 文件名（不能含 `/`、通配符，也不能是 `.` 或 `..`） |
| `INSTANCE` | 可选 | 空 | 实例名；未设置文件名时默认 `<INSTANCE>.pid`/`<INSTANCE>.log` |
| `WORK_DIR` | 可选 | 脚本目录 | 服务与钩子的工作目录 |
| `START_WAIT` | 可选 | `1` | 启动后等待就绪的秒数 |
| `STOP_TIMEOUT` | 可选 | `30` | SIGTERM 后等待退出的秒数，超时升级 SIGKILL |
| `HOOK_TIMEOUT` | 可选 | `0` | 钩子超时秒数；`0` 不限制 |
| `HEALTH_TIMEOUT` | 可选 | `5` | 单次健康检查超时秒数；`0` 不限制 |
| `HEALTH_INTERVAL` | 可选 | `1` | 启动期间健康检查轮询间隔秒数 |
| `LOCK_WAIT` | 可选 | `0` | 等待状态锁的秒数；`0` 表示冲突立即失败 |
| `AUTO_RESTART` | 可选 | `0` | 内置崩溃重启（非 0 退出后重启）；推荐使用 systemd `Restart=on-failure` |
| `RESTART_DELAY` | 可选 | `5` | `AUTO_RESTART` 的重启间隔秒数 |

数值类配置必须是非负整数且不能带前导零（例如 `08` 会被拒绝）。

### 配置优先级

1. 命令行：`--set KEY=VALUE` 与命令开关（如 `-c/-b/-a/--log/--log-rotate/--no-log-rotate`）最高。
2. shell 环境变量次之。
3. `.env` 文件最低（可用 `--env-file` 指定其他文件）。

同一个键如果在 shell 中已经导出且非空，`.env` 不会覆盖它（符合常见 dotenv 约定）。空值视为未设置；`--set KEY=` 可显式覆盖为空（对 `START_COMMAND` 等有效）。

### 布尔值约定

`NO_LOG`、`LOG_ROTATE_DAILY`、`AUTO_RESTART`、`HIDE_COMMAND` 接受 `1` / `true` / `yes` / `on`（不区分大小写）作为真值，其余值视为关闭。命令行开关优先级最高：`--log-rotate` 可强制开启，`--no-log-rotate` 可强制关闭；`--no-log` 与 `--log` 可互相覆盖。`NO_LOG=1` 时日志滚动自动失效。

### `.env` 语法

- `KEY=VALUE`，键两侧与值两侧的空格/Tab 会被裁剪。
- 支持用一对单引号或双引号包裹整个值；引号会被去掉（仅当值首尾为同一引号时）。
- 支持整行注释（`#` 开头）与行尾注释（`#` 前有空白、且位于引号之外）。引号内的 `#` 不会被当作注释，例如 `START_COMMAND=echo "a # b" # 备注` 的值是 `echo "a # b"`；引号未闭合时不剥离行尾注释。
- 支持 CRLF（Windows）换行。
- 值按字面量读取，**不做**变量展开、命令替换或多行值。需要展开时在 shell 中 `export` 后再启动。
- 键必须匹配 `[A-Za-z_][A-Za-z0-9_]*`；非法行/非法键会被忽略并向 stderr 输出告警。
- 安全保留键会被忽略：`IFS`、`ENV`、`BASH_ENV`、`CDPATH`、`GLOBIGNORE`、`PS1`–`PS4`、`SHELLOPTS`、`BASHOPTS`、`PROMPT_COMMAND`、`LD_PRELOAD`、`LD_AUDIT`、`LD_LIBRARY_PATH`、`BASH_FUNC_*`。
- `.env` 中设置的 `PATH` 只作用于服务/钩子/runner；管理器自身始终使用启动时的原始 `PATH`，避免内部工具被劫持。若 shell 已导出非空 `PATH`，按优先级规则 `.env` 的 `PATH` 不会生效。

### 配置示例

```bash
# .env
START_COMMAND=python3 test_server.py --port 8080
BEFORE_COMMAND=mkdir -p ./data && echo preparing   # 失败会中止启动
AFTER_COMMAND=
RELOAD_COMMAND=echo reloaded >> reload.log
BEFORE_STOP_COMMAND=
AFTER_STOP_COMMAND=
ON_EXIT_COMMAND=echo exited >> exit.log
LOG_DIR=logs
LOG_FILE_NAME=server.log
LOG_MAX_BACKUPS=5
LOG_MAX_SIZE=10485760
LOG_MAX_AGE_DAYS=14
LOG_ROTATE_DAILY=1
LOG_ROTATE_INTERVAL=300
START_WAIT=3
STOP_TIMEOUT=20
HEALTH_COMMAND=python3 ./healthcheck.py 8080
HEALTH_TIMEOUT=5
HEALTH_INTERVAL=1
LOCK_WAIT=5
HIDE_COMMAND=0
AUTO_RESTART=0
RESTART_DELAY=5
```

## 日志管理

日志默认位于 `logs/server.log`。

### 日志滚动

每次 `start` 前自动滚动，最多保留 `LOG_MAX_BACKUPS` 份：

- `server.log` — 当前日志
- `server.log.bak.1` — 上一次运行
- `server.log.bak.2` — 上上次运行

`LOG_MAX_BACKUPS=0` 时旧日志直接删除、不留备份。滚动失败时不会截断现有日志，只会告警并继续追加，避免丢日志。

### 不写日志（`--no-log`）

服务已经稳定、不需要排查时，`start`/`restart` 加 `--no-log`（或 `.env` 设 `NO_LOG=1`）：服务输出、钩子输出和管理器生命周期标记全部写入 `/dev/null`，不创建日志目录与日志文件。该模式下日志滚动自动失效，`stop` 也不会向历史遗留的日志文件追加停止标记。`--log` 可强制恢复写日志。

### 按日滚动（`--log-rotate`）

`start`/`restart` 加 `--log-rotate`（或 `.env` 设 `LOG_ROTATE_DAILY=1`）后，内置 watcher 每 `LOG_ROTATE_INTERVAL` 秒（默认 300）检查一次日期；跨天时复用现有滑动窗口归档当前日志为 `.bak.1`、旧备份顺延，备份份数仍由 `LOG_MAX_BACKUPS` 控制。`.env` 开启后可用 `--no-log-rotate` 在命令行关闭。

### 按大小滚动与按天清理

- 设置 `LOG_MAX_SIZE`（字节）后，即使未开启按日滚动，watcher 也会按 `LOG_ROTATE_INTERVAL` 检查当前日志大小，超过阈值即触发同样的 copytruncate 滚动。
- 设置 `LOG_MAX_AGE_DAYS` 后，每次 `start` 会清理超过该天数的 `.bak.N` 备份（需要系统提供 `find`）。

滚动采用 **copytruncate**：先把当前日志复制为 `.bak.1`，再将当前文件截断为空。业务命令持有打开的日志文件描述符，这种方式保证滚动后输出继续写入当前文件（与 `logrotate copytruncate` 语义一致）；复制失败时跳过截断与归档，宁可少归档也不丢日志。截断后会写入一行轮转标记，便于定位归档边界。

> 说明：copytruncate 在复制与截断之间极小概率会丢失少量并发写入的行（与 `logrotate` 相同的固有取舍）；对完整性要求高的服务建议业务侧自行切割。

### 日志内容约定

每次启动都会写入会话头与生命周期标记，便于定位“哪次运行出的问题”：

```
===== 2026-10-21 10:00:00 | start | command: python3 app.py =====
===== [before hook] 2026-10-21 10:00:01 =====
...服务输出...
===== [manager] log rotated to logs/server.log.bak.1 at 2026-10-22 00:04:12 =====
...滚动后的服务输出...
[manager] service exited with status 1; restarting in 5s at 2026-10-21 10:05:33
[manager] service exited with status 1 at 2026-10-21 10:05:38
[manager] service stopped by manager (SIGTERM) at 2026-10-21 10:10:02
===== [on_exit hook] 2026-10-21 10:10:02 =====
```

- `service exited with status N`：服务自行退出（崩溃/正常结束）。
- `restarting in Ns`：`AUTO_RESTART=1` 时自动重启的标记。
- `service stopped by manager (...)`：由 `stop`/`shutdown` 停止，括号内为最终信号（`--no-log` 模式下不写入）。
- `log rotated to ...`：按日/按大小滚动把当前日志归档为 `.bak.1` 并截断。

### 查看与清理日志

```bash
./server logs              # 当前日志全部
./server logs -n 50        # 最后 50 行
./server logs -f           # 跟踪（支持时使用 tail -F）
./server logs -b 1         # 查看 .bak.1
./server logs --all        # 从旧到新查看所有备份与当前日志
./server clean --dry-run   # 预览
./server clean -y          # 直接删除（非交互环境必须 -y）
./server clean -y --state  # 同时清理 exit/state 文件
```

> 服务运行时禁止清理；清理动作与启动/停止共用互斥锁，不会与启动竞态。`clean` 同时移除 `server.log.hook.*`、`server.pid.tmp.*`、`.server.pid.start.*`、`.server.pid.runner.*` 等崩溃残留临时文件。

## 进程管理说明

### 启动

1. 预检 `START_COMMAND` 的 shell 语法（`sh -n -c`）；已运行时直接返回（幂等），不重复启动、不轮转日志。
2. 获取互斥锁（优先 `flock`；可用 `LOCK_WAIT` 等待）。
3. 执行 `BEFORE_COMMAND`，非 0 退出则中止：此时不轮转日志，上一次运行的日志保持原样，钩子输出追加到当前日志。
4. 滚动并截断日志，写入会话头与钩子输出；按 `LOG_MAX_AGE_DAYS` 清理过期备份。
5. 将 runner 脚本写入 `STATE_DIR` 下的私有临时文件（`0600`），以 `setsid sh <runner> ...` 启动，脱离终端会话；业务命令在子 shell 中执行并清空位置参数，`exec`/`exit` 不会跳过收尾与退出码记录。
6. 包装 shell 自行上报 PID（不依赖 `$!`，即使 `setsid` 需要 fork 也能正确跟踪），管理器轮询等待上报文件；随后删除私有 runner 文件并写 PID 文件（含 `log_file`/`no_log`）。
7. 在 `START_WAIT` 窗口内做存活/健康检查（健康检查受 `HEALTH_TIMEOUT` 与 `HEALTH_INTERVAL` 控制）。
8. 检查失败时杀掉整个进程组、删除 PID 文件并回显日志尾部；成功后更新 `.server.pid.state` 的 `start_count` 与 `last_start_at`。

`START_WAIT=0` 时仍会做一次存活检查。配置 `HEALTH_COMMAND` 时，它作为就绪门禁：窗口内未通过则启动失败。

> 业务命令在子 shell 中执行且位置参数被清空，`$1`–`$4` 不再暴露 runner 内部参数；需要传参时请使用环境变量或在命令中显式写出。

### 停止

- 优先向**进程组**发送信号；`setsid` 不可用时退化为只向主 PID 发送。
- `stop`：SIGTERM → 等待 `STOP_TIMEOUT`（或 `--timeout`）→ 仍在运行则 SIGKILL。
- `stop --force` / `shutdown`：直接 SIGKILL。
- 执行 `BEFORE_STOP_COMMAND`（失败中止停止）；停止成功后执行 `AFTER_STOP_COMMAND` 与 `ON_EXIT_COMMAND`，并写入 `.server.pid.exit` 与 `last_stop_at`。
- 只有确认主进程与整个进程组都退出后才删除 PID 文件；否则保留 PID 文件并返回 1。
- 包装进程意外退出但进程组仍有成员时，`stop` 仍会向记录的进程组发送信号并清理。

### PID / 退出 / 状态文件

PID 文件第一行是 PID（兼容 `cat server.pid`），随后是元数据：

```
12345
start=123456789
pgid=12345
pgid_valid=1
cmd=python3 app.py
log_file=/path/to/logs/server.log
no_log=0
```

- `start` 为 `/proc/<pid>/stat` 的进程启动时间，用于识别 PID 复用；`pgid_valid=1` 表示该进程是独立进程组首进程。
- `pgid` 会被校验为大于 1 的数字；主进程存活时优先使用 `/proc` 中观察到的真实进程组，绝不向与主进程无关的进程组发信号。
- `log_file` / `no_log` 记录启动时的实例日志设置，`stop`/`reload`/`status` 优先使用实例元数据，避免修改 `.env` 后写错日志。
- `.server.pid.exit` 记录最近一次退出状态（runner 写入 `status=N`，管理器停止写入 `status=manager`）；`.server.pid.state` 记录 `start_count`、`last_start_at`、`last_stop_at`。

> 第一行的 PID 是**启动包装 shell** 的 PID（它同时是服务进程组的首进程），实际服务通常是它的子进程。不要只凭这个 PID 判断业务进程是否健康，请使用 `status` 或 `HEALTH_COMMAND`。

> **升级提示**：旧版本写入的 PID 文件只有一行 PID，没有身份信息，脚本会按兼容模式直接信任它。升级后建议删除旧的 `server.pid`，避免把复用后的 PID 误认成服务进程。

### 并发与中断

- `start`/`stop`/`shutdown`/`restart`/`reload`/`clean` 共用一把锁，任何时刻只允许一个状态变更操作。
- 有 `flock` 时使用内核锁（锁文件持久存在，内容为当前持有者）；没有 `flock` 时回退到 `set -C` + 持有者 PID/启动时间协议。`LOCK_WAIT > 0` 时会重试等待。
- 启动窗口内收到 `INT`/`TERM`：脚本会杀掉刚启动的服务、删除 PID/临时文件、释放锁再退出。
- `HUP` 被捕获（不退出），SSH 断连不会让启动过程留下残留锁；子进程仍保持默认处置。

## 健康检查

配置 `HEALTH_COMMAND` 后：

- `start` 把它作为就绪门禁：在 `START_WAIT` 秒内按 `HEALTH_INTERVAL` 轮询，单次执行超过 `HEALTH_TIMEOUT` 会被终止；超时未通过则判定启动失败。
- `status` 会执行它：通过返回 0，失败返回 1；`status --no-health` 可跳过。
- `./server health` 单独执行并返回 0/1。

健康命令在 `WORK_DIR` 中执行，并使用服务 `PATH`。示例：

```bash
HEALTH_COMMAND=python3 -c "import socket,sys; s=socket.socket(); s.settimeout(1); s.connect(('127.0.0.1',8080))"
HEALTH_TIMEOUT=3
HEALTH_INTERVAL=1
```

## 生命周期钩子

| 钩子 | 触发时机 | 失败行为 |
|------|----------|----------|
| `BEFORE_COMMAND` | 启动前（日志轮转前） | 中止启动 |
| `AFTER_COMMAND` | 启动校验通过后 | 仅告警 |
| `RELOAD_COMMAND` | `server reload` | 命令返回非 0 |
| `BEFORE_STOP_COMMAND` | 停止发信号前 | 中止停止 |
| `AFTER_STOP_COMMAND` | 停止完成后 | 仅告警 |
| `ON_EXIT_COMMAND` | 服务自退出或管理器停止后 | 仅告警 |

- 钩子输出写入实例日志文件，并带独立的分节标记。
- `HOOK_TIMEOUT > 0` 时，钩子会被强制超时（优先使用 `timeout`，否则使用内置 watchdog）。
- 钩子以 `sh -c` 执行，支持完整 shell 语法，使用服务 `PATH`。**请确保 `.env` 与环境变量可信。**

## 安全与隔离

- 脚本以 `umask 077` 运行，新建的 PID、锁、退出/状态文件、runner 脚本与日志默认仅当前用户可读写。
- `HIDE_COMMAND=1` 时，PID 元数据与日志会话头中的启动命令显示为 `(hidden)`（`restart` 不会尝试复用隐藏命令）。
- `.env` 的保留键（`IFS`、`LD_PRELOAD` 等）会被忽略；非法行/键会告警。
- 服务/钩子使用 `.env` 指定的 `PATH`（并附加原始 `PATH` 兜底）；管理器自身始终使用原始 `PATH`。
- 脚本不提供沙箱或权限隔离；`START_COMMAND` 与钩子具备完整 shell 执行能力。

## 兼容性

- `#!/bin/sh`，仅使用 POSIX 语法；已在 `dash`、`bash` 与 `busybox ash` 下通过 `tests/run.sh` 回归测试。
- 不依赖 `[[ ]]`、`BASH_SOURCE`、`echo -e`、`disown`、`local`。
- 进程组信号兼容不同 `kill` 实现的参数差异（dash 需要 `--`，busybox ash 不接受 `--`）。
- 进程身份校验依赖 `/proc`；非 Linux 平台退化为 `kill -0`（不校验启动时间）。`hidepid` 环境下对其他用户进程的存活判断尽力而为（识别 EPERM 视为存活）。
- 进程组信号依赖 `setsid`；系统没有 `setsid` 时退化为 `nohup` + 只向主 PID 发送信号，子进程清理能力随之下降。
- `flock` 缺失时回退到文件锁协议；`timeout` 缺失时钩子/健康检查超时使用内置 watchdog；`tail -F` 缺失时回退 `tail -f`。
- 通过符号链接调用时会解析真实路径，`.env`、日志与状态文件始终留在脚本真实目录。
- `LOG_DIR`、`STATE_DIR`、`WORK_DIR` 的相对路径均基于脚本目录，不受调用者当前目录影响。

## 已知限制

1. **仅支持前台运行型命令**。自行 `fork` 后退出的命令（如 `nginx` 默认模式）会被判定为启动失败，脚本会清理其残留进程组。请让服务保持前台运行（`daemon off` / `--foreground`）。
2. **自动重启**：推荐通过 `./install enable` 交给 systemd（`Restart=on-failure`）；独立运行时可选 `AUTO_RESTART=1`（非 0 退出时按 `RESTART_DELAY` 无限重启，退出码 0 不重启；需要停止时使用 `stop`）。包装进程会把业务退出码透传给父进程。
3. **`reload` 需要显式配置 `RELOAD_COMMAND`**；脚本不猜测业务对 `SIGHUP` 的语义。
4. **单机多实例**：可设置不同 `PID_FILE_NAME`/`LOG_FILE_NAME`/`STATE_DIR` 或使用 `--instance`/`--env-file`；systemd unit 名当前固定为 `server.service`。
5. **不处理服务内部自身的 daemon 化与进程组逃逸**（如子进程自行 `setsid`）。
6. **非 Linux 平台没有 PID 复用防护**；Linux 上 `/proc` 不可读（如 `hidepid=2`）时退化为 `kill -0` 存活判断。
7. 钩子与 `START_COMMAND` 具备完整 shell 执行能力，脚本本身不提供沙箱或权限隔离。
8. 未内置逐行日志时间戳；管理器自身的会话头、钩子、退出与轮转标记带时间戳。

## 测试

### 自动化回归测试

```bash
sh tests/run.sh                    # 默认用 /bin/sh 运行管理脚本
SHELL='bash' sh tests/run.sh       # 换一种 shell 再跑一遍
SHELL='busybox sh' sh tests/run.sh
```

测试在临时目录中启动示例服务 `test_server.py`，覆盖启停与进程组清理、重复 `start` 幂等、`restart`、`ps` 进程树、钩子失败时日志不轮转、`.env` 解析边界、陈旧锁清理、参数校验、`paths`/`config`/`configtest`/`doctor`、`--env-file`/`--set`/`--instance`、`status --json/--quiet`、日志备份查看、`clean` 非交互保护与多文件删除、reload/stop/on_exit 钩子、前台模式、健康检查超时、孤儿进程组清理、`stop --timeout/--force`，以及 `install enable/disable`（使用临时 unit 目录与伪 `systemctl`，不会改动系统配置），全部通过时退出码为 0。工作区不会被修改。

仓库提供 [CI workflow](.github/workflows/ci.yml)：语法检查、`shellcheck`、渲染后的 `systemd-analyze verify`，以及 `sh` / `bash` / `busybox sh` 矩阵测试。

### 手动演示

仓库内提供了示例服务 `test_server.py`：

```bash
# 正常启动
./server start --command "python3 test_server.py"

# 带健康检查的启动（端口就绪后才算启动成功）
HEALTH_COMMAND="python3 -c 'import socket; s=socket.socket(); s.settimeout(1); s.connect((\"127.0.0.1\",8080))'" \
  ./server start --command "python3 test_server.py --port 8080"

# 模拟启动后很快崩溃（用足够的 START_WAIT 观察启动判定）
START_WAIT=3 ./server start --command "python3 test_server.py --crash-after 1"

# 模拟忽略 SIGTERM（用于验证 SIGKILL 升级）
STOP_TIMEOUT=2 ./server start --command "python3 test_server.py --ignore-term"
```

`test_server.py` 支持 `--port`、`--start-delay`、`--crash-after`、`--ignore-term`。
