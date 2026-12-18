# Server Manager 代码审查报告

- 审查日期：2026-12-18
- 审查范围：`server`（1177 行，POSIX sh）、`test_server.py`（87 行）、`.env.example`、`README.md`、`.gitignore`
- 审查基线：`main` @ `7509e63`，工作区干净
- 审查方式：逐行通读 + `shellcheck -s sh` + `sh/dash/bash -n` 语法检查 + 临时目录实证探针（不改动项目文件）
- 结论：**changes_required**。脚本整体质量不错（shellcheck 仅 1 条误报、原子锁/PID 复用防护/信号升级等设计到位），但存在 **1 个 P1、2 个 P2、11 个 P3** 问题，其中 3 个已通过探针复现。
- 修复状态（2026-12-18）：**14 个问题全部已解决**，详见文末「修复记录」。

> 下文「问题详情」保留审查时的原始描述作为记录；每条问题的状态见目录表与「修复记录」。

---

## 目录

| 编号 | 级别 | 问题 | 是否已复现 | 状态 |
|------|------|------|-----------|------|
| 1 | P1 | 对已运行的服务再次 `start` 会产生双实例并丢失对旧实例的跟踪 | 已复现 | 已解决 |
| 2 | P2 | 进程组识别存在竞态，负载下 15% 启动退化为“只杀包装进程”，`stop` 报成功但业务进程泄漏 | 已复现（6/40） | 已解决 |
| 3 | P2 | busybox ash 的 `kill` 不支持 `--`，与“兼容 busybox”声明矛盾 | 已复现 | 已解决 |
| 4 | P3 | `setsid` 在调用方为进程组首进程时会 fork，`$!` 指向瞬时父进程 | 部分复现 | 已解决 |
| 5 | P3 | `_anchor_path` 在目录不可进入时返回空串，派生路径变成 `/server.log` | 已复现 | 已解决 |
| 6 | P3 | `/proc` 不可读时直接判定进程已死，并删除 PID 文件 | 代码推断 | 已解决 |
| 7 | P3 | `.env` 值中间含引号时行尾注释不剥离 | 已复现 | 已解决 |
| 8 | P3 | `clean` 持锁期间阻塞等待用户确认 | 代码推断 | 已解决 |
| 9 | P3 | `logs -f` 使用 `tail -f`，日志轮转后停止跟踪 | 代码推断 | 已解决 |
| 10 | P3 | 锁文件只记录 PID，PID 复用时误判为“操作进行中” | 代码推断 | 已解决 |
| 11 | P3 | 日志轮转发生在钩子执行与启动校验之前 | 已复现（随 #1） | 已解决 |
| 12 | P3 | `stop/shutdown/status/clean` 不校验多余参数 | 代码推断 | 已解决 |
| 13 | P3 | 无自动化测试，README 声称的“完整跑通测试”无法在仓库内复现 | 事实 | 已解决 |
| 14 | P3 | 文档与实现不一致（4 处） | 事实 | 已解决 |

---

## P1

### 1. 对已运行的服务再次 `start` 会产生双实例并丢失对旧实例的跟踪

**位置**：`server:573-685`（`start_service`），`server:687-700`（`do_start`）

**问题描述**

`do_start` 只做了互斥锁，`start_service` 内部从不调用 `check_pid` 判断服务是否已在运行。服务运行中再次执行 `start` 时会依次发生：

1. `rotate_log`（605 行）把当前正在写入的 `server.log` 重命名为 `server.log.bak.1` 并新建空日志——旧实例的输出从此继续写入 `.bak.1`，新日志里看不到它的任何输出；
2. 执行 `BEFORE_COMMAND`，再启动第二个实例；
3. `write_pid_file`（657 行）用新实例的 PID **覆盖** PID 文件，旧实例从此失联：`status` 看不到它、`stop` 停不掉它；
4. 返回 `Server started successfully`。

655 行注释称“this also closes the duplicate-start window”，实际只关闭了**并发**窗口（两个 `start` 同时抢锁），没有处理**顺序**重复启动。

**复现记录**（临时目录，`START_WAIT=0`）

```
1st start rc=0  pid=828342
2nd start rc=0  pid=828375     <- 第二次也返回成功，PID 文件被覆盖
./server stop   -> rc=0
still alive after stop: 3      <- 第一个实例（包装进程 + python）成为孤儿
```

**影响**

- 端口冲突：第二个实例通常因端口被占而启动失败，此时 668-670 行会 `signal_target KILL` 杀掉**第二个**实例并删除 PID 文件，而真正在服务的旧实例也同时失联，用户看到的是“启动失败 + status 显示 stopped + 服务其实还在跑”。
- 日志分裂、运维误判，属于典型的“双实例”事故。

**建议方案**

在 `start_service` 进入日志轮转**之前**增加幂等检查（此时已持锁，无竞态）：

```sh
start_service() {
    START_PID=""
    START_PGID=""
    START_PGID_VALID=0

    if [ -z "${START_COMMAND}" ]; then
        ...
    fi

    # 已在运行：与 systemctl start 一致，按幂等处理，不重复启动
    if check_pid; then
        print_warn "Server is already running (PID: ${CUR_PID}); nothing to start"
        print_info "Use '$0 restart' to restart it"
        return 0
    fi

    if ! ensure_dir "${STATE_DIR}"; then
        ...
```

`check_pid` 对陈旧 PID 文件会自动清理，所以服务已崩溃退出的情况下不受影响，仍会正常走启动流程。

**验收**

- 启动后再次 `start`：输出 already running，退出码 0，`pgrep -f` 仅一套进程，`server.pid` 不变，`server.log` 不被轮转。
- 服务崩溃后再 `start`：正常启动。

---

## P2

### 2. 进程组识别存在竞态，`stop` 可能只杀包装进程却报告成功

**位置**：`server:635-648`（spawn 后读取 pgrp），`server:407-428`（`signal_target` / `target_alive`）

**问题描述**

`setsid sh -c ... &` 之后，脚本**立刻**用 `proc_field "${START_PID}" 3` 读取子进程的进程组，并要求 `pgid == pid` 才置 `START_PGID_VALID=1`（643-647 行）。但子进程从 `fork` 到真正执行 `setsid()` 之间有窗口：`setsid` 二进制需要先被 `exec`，再调用 `setsid()`，然后才 `exec sh`。父进程这边只是 fork 了一个 `awk` 去读 `/proc`，两边是在赛跑。

一旦父进程先读到，pgid 仍等于管理脚本自己的组（≠ 子进程 PID），`START_PGID_VALID` 被永久写成 `0` 并存入 PID 文件（657 行）。之后：

- `signal_target` 只向包装 shell 的 PID 发信号，不再向进程组发；
- 包装 shell 收到 SIGTERM 立即退出，业务进程（它的子进程）被过继给 init 继续运行；
- `target_alive` 在 `pgid_valid=0` 时只检查包装进程 PID → 判定“已退出”。

**复现记录**

- 空载 40 次启停：`pgid_valid=0` 出现 0 次；
- **CPU 满载（8 核全部打满）40 次启停：`pgid_valid=0` 出现 6 次（15%）**；
- 将 PID 文件改为 `pgid_valid=0` 后执行 `stop`：

```
Stopping server (PID: 833827)...
Server stopped successfully        <- rc=0
LEAK: service process 833832 still running after stop
```

**影响**

负载较高的机器上（构建机、CI、业务高峰期重启），约六分之一的 `stop/restart` 会把业务进程漏掉并报告“停止成功”。`restart` 场景更糟：旧实例没停掉，新实例因端口占用启动失败。

**建议方案**

最小修复：spawn 后轮询等待 pgrp 就绪，而不是只读一次；并在启动校验结束后刷新 PID 文件。

```sh
if [ -n "${START_PID}" ]; then
    # 等待 setsid() 完成：最多约 1 秒
    _ss_i=0
    while [ "${_ss_i}" -lt 20 ]; do
        _ss_pg=$(proc_field "${START_PID}" 3)
        if [ "${_ss_pg}" = "${START_PID}" ]; then
            START_PGID=${_ss_pg}
            START_PGID_VALID=1
            break
        fi
        process_alive "${START_PID}" || break
        sleep 0.05
        _ss_i=$((_ss_i + 1))
    done
fi
```

在 `verify_start` 成功之后、`trap - INT TERM` 之前再刷新一次：

```sh
# 启动校验期间 setsid 必然已完成，用最终值覆盖 PID 文件
_ss_pg=$(proc_field "${START_PID}" 3)
if [ -n "${_ss_pg}" ] && [ "${_ss_pg}" = "${START_PID}" ]; then
    START_PGID=${_ss_pg}
    START_PGID_VALID=1
fi
write_pid_file "${START_PID}" "$(proc_field "${START_PID}" 20)" \
    "${START_PGID}" "${START_PGID_VALID}"
```

更彻底的方案（同时解决 #4 和 nohup 回退的子进程泄漏）：不再依赖 `$!`，让 runner 自己上报 PID 与 pgid：

```sh
# build_runner 生成的脚本开头增加：
printf '%s\n' 'printf "%s\n%s\n" "$$" "$(ps -o pgid= -p $$ 2>/dev/null | tr -d " ")" > "$2"'
# 管理脚本启动后轮询等待该临时文件出现（有上限），再据此写 PID 文件
```

两种方案任选其一即可；建议至少落地最小修复。

**验收**

- 在 CPU 满载下连续 40 次启停，`server.pid` 中 `pgid_valid` 全部为 `1`。
- 对任一实例执行 `stop` 后，`pgrep -f <业务命令>` 为 0。

---

### 3. busybox ash 的 `kill` 不支持 `--`，与“兼容 busybox”声明矛盾

**位置**：`server:4`（头注释）、`server:266-275`（`group_alive`）、`server:407-416`（`signal_target`）、`README.md:263-266`

**问题描述**

脚本头注释写明 “POSIX sh compatible (dash / bash / busybox ash)”，README 兼容性一节也只声明 `setsid` 缺失时的退化。但进程组信号统一写成：

```sh
kill -s 0 -- "-${_ga_pg}"        # group_alive
kill -s "${_sg_sig}" -- "-${_sg_pg}"   # signal_target
```

实测三种 shell 对 `kill` 的解析并不一致：

| 写法 | bash | dash | busybox ash |
|------|------|------|-------------|
| `kill -s 0 -- -PGID` | OK | OK | **`sh: invalid number '--'`** |
| `kill -s 0 -PGID` | OK | **`Illegal option -8`** | OK |

在 Alpine、OpenWrt、各类嵌入式/busybox-only 环境中：

- `group_alive` 永远返回失败；
- `signal_target` 向进程组发信号失败，静默回退为只向主 PID 发信号 → 业务进程（包装 shell 的子进程）收不到 SIGTERM，被过继后继续运行；
- `target_alive` 因 `group_alive` 失败而只看包装进程 → 包装进程一死就判定“已停止”。

效果与 #2 相同（子进程泄漏 + 误报成功），但在 busybox 上是 **100% 必现**。

**建议方案**

没有一种写法能同时通吃三种 shell，用“先 `--`、失败再回退”的封装函数即可；语法错误发生在发送信号之前，所以第一次失败不会导致重复发送：

```sh
# 向进程组发信号。dash 只接受 "--" 形式，busybox ash 只接受不带 "--" 的形式。
kill_group() {
    kill -s "$1" -- "-$2" 2>/dev/null && return 0
    kill -s "$1" "-$2" 2>/dev/null
}
```

然后把 `group_alive` 和 `signal_target` 中的 `kill ... --` 都替换为 `kill_group 0 "${_ga_pg}"` / `kill_group "${_sg_sig}" "${_sg_pg}"`。同时把 busybox ash 加入 README 声明的验证矩阵，或者把声明收敛为 dash/bash。

**验收**

- 在 busybox ash 下（`busybox sh server start ...`）：`stop` 后无残留进程。
- dash / bash 下行为不变。

---

## P3

### 4. `setsid` 在调用方为进程组首进程时会 fork，`$!` 指向瞬时父进程

**位置**：`server:635-640`

**问题描述**

util-linux `setsid` 的规则是：若自身已是进程组首进程（无法直接 `setsid()`），会 fork 一个子进程由其完成 `setsid`，父进程立即退出。实测：

```
$ bash -c 'set -m; setsid sh -c "echo real=\$\$" & echo job=$!'
job=828235
real=828236      <- $! 与真实进程 PID 不同
```

正常在终端执行 `./server start` 时脚本内部未开启作业控制，`&` 任务与脚本同组，不会触发 fork；但在 `set -m` 环境、`source ./server` 或某些包装器中会触发。此时 `START_PID=$!` 是一个马上退出的进程：`verify_start` 报 “process exited during startup”，`signal_target KILL` 对一个已退出的 PID 发信号，**真实服务成为无人跟踪的孤儿**。

**建议方案**

采用 #2 的“彻底方案”（runner 自己上报 `$$`）即可根治；若只做 #2 的最小修复，至少在 `verify_start` 判定失败、准备清理之前，把 pgid 再读一次并按进程组清理。

### 5. `_anchor_path` 在目录不可进入时返回空串，派生路径变成 `/server.log`

**位置**：`server:108-119`，消费方 `server:121 / 126 / 132`

**问题描述**

```sh
if [ -d "${_ap_path}" ]; then
    ( cd "${_ap_path}" 2>/dev/null && pwd )   # cd 失败时整个函数输出空串
else
    printf '%s\n' "${_ap_path}"
fi
```

目录存在但无执行权限（`chmod 000`）时，`cd` 失败，函数输出为空，`LOG_DIR=""` → `LOG_FILE="/server.log"`、`STATE_DIR=""` → `PID_FILE="/server.pid"`、`LOCK_FILE="/.server.pid.lock"`。实测报错变成：

```
Error: log file does not exist: /server.log
```

用户看到的是根目录下的路径，完全无法定位到真正的配置项。

**建议方案**

`cd` 失败时回退为原路径，把真正的目录名暴露出来：

```sh
_anchor_path() {
    case "$1" in
        /*) _ap_path=$1 ;;
        *)  _ap_path="${SCRIPT_DIR}/$1" ;;
    esac
    if [ -d "${_ap_path}" ]; then
        ( cd "${_ap_path}" 2>/dev/null && pwd ) || printf '%s\n' "${_ap_path}"
    else
        printf '%s\n' "${_ap_path}"
    fi
}
```

### 6. `/proc` 不可读时直接判定进程已死，并删除 PID 文件

**位置**：`server:249-264`（`process_alive`），`server:301-333`（`check_pid`）

**问题描述**

`HAVE_PROC=1` 时 `process_alive` 只信 `/proc/PID/stat`：

```sh
_pa_state=$(proc_field "${_pa_pid}" 1)
[ -n "${_pa_state}" ] || return 1
```

在挂载了 `hidepid=2` 的 Linux（多用户共享主机常见）上，非 root 用户读不到他人进程的 `/proc`，于是 `process_alive` 返回“已死”，`check_pid` 在 312 行 `rm -f "${PID_FILE}"`。结果：服务明明在运行，`status` 却显示 stopped，`stop` 显示 “Server is not running”，并且丢失了 PID 文件里唯一的启动时间/进程组信息。

**建议方案**

`/proc` 读不到时回退 `kill -0`（它能感知其他用户进程的存在，EPERM 也视为存在），并保持 zombie 判断仅在 `/proc` 可用时生效：

```sh
if [ "${HAVE_PROC}" = 1 ]; then
    _pa_state=$(proc_field "${_pa_pid}" 1)
    if [ -n "${_pa_state}" ]; then
        [ "${_pa_state}" = "Z" ] && return 1
        return 0
    fi
    # /proc 存在但不可读（hidepid 等）：退化为 kill -0
fi
kill -0 "${_pa_pid}" 2>/dev/null
```

`check_pid` 中 PID 复用校验也应改为：`/proc` 不可读时**不删除** PID 文件，只跳过校验（当前逻辑 `_cp_now` 为空时已是这样，但前面的 `process_alive` 会先一步删掉）。

### 7. `.env` 值中间含引号时行尾注释不剥离

**位置**：`server:77-82`

**问题描述**

```sh
case "${_le_val}" in
    \"*|\'*) ;;              # 以引号开头：跳过
    *'"'*|*"'"*) ;;         # 任意位置含引号：也跳过
    *" #"*) _le_val=${_le_val%%" #"*} ;;
```

只要值里任何位置出现引号，行尾注释就不剥离。实测（dash）：

```
A=echo "hi" # trailing comment  ->  [echo "hi" # trailing comment]
B="v"   # c                      ->  [v]
D=val   # c                      ->  [val]
```

对 `START_COMMAND` 这类交给 `sh -c` 的值无害（sh 自己会把 `#` 当注释），但对非 shell 语义的配置会出错，例如 `LOG_FILE_NAME=server.log # "备注"` 会把整串当成文件名；也与 README “支持行尾注释（`#` 前有空白时）”的描述不符。

**建议方案**

先按引号配对扫描、只对引号**外**的 ` #` 做截断，再做引号剥离。一个保持 POSIX 的写法：

```sh
# 仅当首个引号已经闭合、且其后的内容以空白+# 开头时，才视为行尾注释
case "${_le_val}" in
    \"*\"[[:space:]]#*|\'*\'[[:space:]]#*) _le_val=${_le_val%%[[:space:]]#*} ;;
    \"*|\'*) ;;
    *'"'*|*"'"*) ;;
    *" #"*)     _le_val=${_le_val%%" #"*} ;;
    *"${TAB}#"*) _le_val=${_le_val%%"${TAB}#"*} ;;
esac
```

若不想改动解析器，至少在 README `.env 语法` 一节明确“值中含有引号时行尾注释不会被剥离”。

### 8. `clean` 持锁期间阻塞等待用户确认

**位置**：`server:957`（`acquire_lock`）→ `server:1000-1012`（`read -r` 确认）

**问题描述**

`do_clean` 先取锁，再在 TTY 下提示 `Delete N log file(s)? [y/N]` 并阻塞 `read`。用户没有及时回答时，锁一直被持有，此时执行 `start/stop/restart` 会直接报 “another operation is in progress” 而失败。`acquire_lock` 对存活持有者不做等待，所以这个窗口会一直持续到用户按键。

**建议方案**

把确认交互移到取锁之前；取锁后只需再次校验 `check_pid`（现有 964 行已经做了），服务运行状态在取锁后仍是准确的：

```sh
# 先统计文件数并确认，再 acquire_lock；锁内保留 check_pid 与重新统计
```

### 9. `logs -f` 使用 `tail -f`，日志轮转后停止跟踪

**位置**：`server:911-923`

**问题描述**

`tail -f` 跟踪的是文件描述符（inode）。每次 `start` 都会 `rotate_log` 把 `server.log` 改名，用户正在跟踪的 inode 变成 `.bak.1`，终端上不再出现新日志，必须手动退出重开。README 推荐 `./server logs -f` 作为常规排障手段，这个体验不符合预期。

**建议方案**

优先使用 `tail -F`（GNU、BSD、busybox 均支持，按文件名重新打开），失败时回退 `-f`：

```sh
if [ "${_lg_follow}" = 1 ]; then
    if [ -n "${_lg_lines}" ]; then
        tail -n "${_lg_lines}" -F "${LOG_FILE}" 2>/dev/null || tail -n "${_lg_lines}" -f "${LOG_FILE}"
    else
        tail -F "${LOG_FILE}" 2>/dev/null || tail -f "${LOG_FILE}"
    fi
```

### 10. 锁文件只记录 PID，PID 复用时误判为“操作进行中”

**位置**：`server:364`（写入），`server:372-388`（判定）

**问题描述**

锁文件只存 `$$`。管理脚本被 `SIGKILL` 或机器断电后留下陈旧锁，若该 PID 已被系统复用给一个长寿命进程（在 PID 空间较小的嵌入式设备上并不罕见），`process_alive "${_al_owner}"` 为真，此后所有 `start/stop/restart/clean` 都会报 “another operation is in progress”，直到该无关进程退出。PID 文件已经有 `start=` 启动时间防复用，锁文件没有。

**建议方案**

锁文件写入 `PID STARTTIME` 两列，判定存活时同时比较 `proc_field PID 20`，与 `check_pid` 的逻辑对齐：

```sh
if ( set -C; printf '%s %s\n' "$$" "$(proc_field "$$" 20)" > "${LOCK_FILE}" ) 2>/dev/null; then
...
# 判定：
read -r _al_owner _al_start < "${LOCK_FILE}"
if [ -n "${_al_owner}" ] && process_alive "${_al_owner}" \
   && { [ -z "${_al_start}" ] || [ "$(proc_field "${_al_owner}" 20)" = "${_al_start}" ]; }; then
```

### 11. 日志轮转发生在钩子执行与启动校验之前

**位置**：`server:605-625`

**问题描述**

`start` 一进来就 `rotate_log` 并截断日志，之后才执行 `BEFORE_COMMAND` 和启动校验。钩子失败或启动失败时，上一次运行的完整日志已经被挪到 `.bak.1`，当前 `server.log` 只剩本次失败的几十行；若用户连续失败几次，上次正常运行的日志会被挤到 `.bak.N` 之外而丢失（默认 `LOG_MAX_BACKUPS=2`）。

**建议方案**

把轮转推迟到 `BEFORE_COMMAND` 成功之后、spawn 之前：钩子日志先追加到旧日志末尾（或临时文件），钩子通过后再轮转并把钩子输出写入新日志。这与 #1 的“先检查再轮转”可以一起调整。

### 12. `stop/shutdown/status/clean` 不校验多余参数

**位置**：`server:1136-1166`

**问题描述**

`./server stop foo`、`./server status logs` 会被静默忽略并执行；`./server clean -f` 虽然会报错，但 `./server stop -f` 不会。误敲参数时得不到任何提示，与 `logs/clean` 的严格校验不一致。

**建议方案**

在 `do_stop/do_shutdown/do_status` 开头加 `[ $# -eq 0 ] || { print_error "Error: unknown option: $1"; return 1; }`。

### 13. 无自动化测试

**位置**：仓库根目录；`README.md:263`、`README.md:280-299`

**问题描述**

README 兼容性一节写“已在 `dash` 与 `bash` 下完整跑通测试”，但仓库内只有示例服务 `test_server.py` 和 5 条手工命令；提交历史 `28aaf70 feat: 清理多余测试文件` 删除了测试后没有补回。本报告中的 #1、#2、#3 都是几分钟内用脚本就能稳定检出的回归，却没有测试兜底。

**建议方案**

增加 `tests/run.sh`（POSIX sh），用 `test_server.py` 作为被管服务，至少覆盖：

- 正常启动/状态/停止；`START_WAIT=0` 快速路径
- 重复 `start` 幂等（#1）
- 每次启动后 `server.pid` 的 `pgid_valid=1`，停止后无残留进程（#2）
- `pgid_valid=0` 时 `stop` 仍能清理子进程（#2 彻底方案）
- 在 `dash`、`bash`、`busybox sh` 下分别跑一遍（#3）
- `.env` 解析边界：引号、行尾注释、CRLF（#7）

并在 README 补一行运行方式（`sh tests/run.sh`）。

### 14. 文档与实现不一致

| 位置 | 文档描述 | 实际实现 | 建议 |
|------|----------|----------|------|
| `server:4`、`README.md:263` | 兼容 busybox ash | 进程组信号在 busybox 下失效（#3） | 修复 #3 或收敛声明 |
| `README.md:135` | 支持行尾注释（`#` 前有空白时） | 值中含引号时不剥离（#7） | 修复 #7 或补充说明 |
| `README.md:194` | `./server logs -f` 持续跟踪 | 轮转后停止跟踪（#9） | 修复 #9 |
| `README.md:108` | `START_COMMAND` “必填” | `start` 未定义时报错，但 `stop/status/logs/clean` 均可在没有 `START_COMMAND` 的情况下工作，`restart` 的报错文案与 `start` 不一致（`server:807-810` 与 `server:578-583`） | 统一为“start/restart 必填” |

---

## 验证缺口

以下场景本次未做实证，结论基于代码推断：

- `setsid` 缺失时的 `nohup` 回退路径（本机有 `setsid`）：该路径下 `pgid_valid` 必然为 0，`stop` 只杀包装进程，README 已声明“子进程清理能力随之下降”，但建议在 #2 的彻底方案中一并处理。
- 非 Linux 平台（macOS/BSD）的 `kill -0` 回退路径。
- `hidepid` 真实环境（#6 为代码推断）。
- `set -m` 下 `setsid` fork 的完整启停流程（#4 仅验证了 `setsid` 二进制的 fork 行为）。

## 本次审查用到的探针

所有探针均在 `/tmp` 临时副本中执行，项目目录零改动，测试进程已清理：

- `shellcheck -s sh server`：仅 1 条 SC2329（`start_abort` 通过 trap 调用，误报）。
- `sh -n` / `dash -n` / `bash -n`、`python3 -m py_compile`：全部通过。
- 探针 A：连续两次 `start`（#1）。
- 探针 B：空载与 8 核满载各 40 次启停，统计 `pgid_valid=0`（#2）。
- 探针 C：手工置 `pgid_valid=0` 后 `stop`，确认业务进程残留（#2）。
- `setsid` fork 行为、三种 shell 的 `kill` 进程组语法（#3、#4）。
- `_anchor_path` 不可进入目录、`.env` 解析边界（#5、#7）。

---

## 修复记录（2026-12-18）

全部 14 个问题已修复，改动文件：`server`、`tests/run.sh`（新增）、`README.md`、`.gitignore`。

| 编号 | 修复内容 | 验证结果 |
|------|----------|----------|
| 1 | `start_service` 在轮转日志之前调用 `check_pid`：已运行则提示并返回 0 | 连续两次 `start`：第二次提示 already running，PID 文件与日志均未变化，仅一套进程 |
| 2 | runner 自行上报 PID（`build_runner` 首行写入临时文件），管理脚本等待该文件后再读进程组；启动校验结束后再刷新一次 PID 文件 | 8 核满载 40 次启停：`pgid_valid=0` 从 6/40 降为 **0/40**，无进程泄漏 |
| 3 | 新增 `kill_group`：先试 `--` 形式，失败再试不带 `--` 的形式；`group_alive`/`signal_target` 改用它 | busybox ash 下 `start`→`stop` 正常，无残留进程 |
| 4 | 同 #2：不再依赖 `$!`，`setsid` fork 时也能拿到真实 PID；`start_abort` 兜底读取临时 PID 文件 | 由 #2 的 runner 上报机制覆盖（未在 `set -m` 场景单独复测） |
| 5 | `_anchor_path` 在 `cd` 失败时回退输出原路径 | 报错变为 `.../nox/server.log`，能定位到真实目录 |
| 6 | `process_alive` 在 `/proc` 不可读时回退 `kill -0` | 代码路径（未在 `hidepid` 环境实测） |
| 7 | `.env` 行尾注释改为从左到右扫描，只剥离引号之外的 ` #` | 13 个边界用例在 dash/bash/busybox 下结果一致且符合预期 |
| 8 | `clean` 的统计、预览、确认移到取锁之前，锁内复核运行状态 | 锁被占用时 `clean --dry-run` 正常输出 |
| 9 | `logs -f` 优先使用 `tail -F`，不支持时回退 `tail -f` | 跟踪期间重启服务，能读到轮转后的新日志 |
| 10 | 锁文件记录 `PID 启动时间`，判定持有者存活时同时比对启动时间 | 写入 `1 1`（PID 存活但启动时间不符）的陈旧锁，`stop` 正常清理并执行 |
| 11 | `BEFORE_COMMAND` 先执行并把输出写入临时文件，钩子成功后才轮转日志 | 钩子失败时：返回 1、不产生 `.bak.1`、钩子输出保留在当前日志 |
| 12 | `stop`/`shutdown`/`status` 拒绝多余参数 | `stop foo`、`status extra` 均返回 1 并提示 |
| 13 | 新增 `tests/run.sh`（29 个断言） | dash、bash、busybox sh 下各 **29/29 通过** |
| 14 | README 同步：启动幂等、`.env` 注释规则、`tail -F`、`clean` 确认时机、启动流程、兼容性与测试说明 | 文档与实现一致 |

### 回归自检

- 语法：`sh -n`、`dash -n`、`bash -n`、`busybox sh -n` 全部通过。
- `shellcheck -s sh server tests/run.sh`：0 条提示。
- `SHELL=... sh tests/run.sh`：dash / bash / busybox sh 各 29 通过、0 失败。
- 满载 40 次启停：0 次启动/进程组/停止失败，0 个临时文件残留，0 个服务进程泄漏。
