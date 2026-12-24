# Server Manager 深度代码审查与 systemd 集成

- 审查日期：2026-12-25
- 审查范围：`server`、`test_server.py`、`tests/run.sh`、`README.md`、`.env.example`、`install`、`server.service`
- 审查基线：`ba046ae`（工作区初始干净）
- 审查方式：逐行通读 + `shellcheck -s sh` + `sh/dash/bash -n` + 临时目录实证探针（不改动被审代码）+ `systemd-analyze verify`
- 结论：**首轮发现的问题已在第二轮全部修复**（含 4 个 P1、12 个 P2、7 个 P3/系统集成项），并补齐了配置自检、reload、停机/退出钩子、健康检查超时、日志大小/年龄治理、状态机可观测性、全量 CLI 覆盖、CI 等能力。问题详情保留首轮原始描述，修复状态见目录表与文末「第二轮修复记录」。
- 修复日期：2026-12-25（第二轮）

> 首轮对 `server` 的功能性改动为 `build_runner` 透传退出码与新增 `paths`；第二轮在此基础上继续完成了全部修复。

---

## 目录

| 编号 | 级别 | 类别 | 位置 | 问题 | 状态 |
|------|------|------|------|------|------|
| 1 | P1 | 正确性 | `server:598-660` | 包装进程吞掉业务退出码，supervisor 无法识别崩溃 | 已修复 |
| 2 | P1 | 正确性 | `server:598-660` | `START_COMMAND` 内联执行，`exec`/`exit` 绕过收尾，日滚动 watcher 泄漏 | 已修复 |
| 3 | P1 | 安全/正确性 | `server:343-375`、`465-474` | 持久化 `pgid` 未校验，损坏的 PID 文件可触发 `kill -- -1` | 已修复 |
| 4 | P1 | 健壮性 | `server:552-555`、`672-697`、`1080` | `HEALTH_COMMAND` 无超时，`start`/`status` 可永久挂起 | 已修复 |
| 5 | P2 | 并发 | `server:417-451` | 陈旧锁删除存在 TOCTOU，且冲突时不等待直接失败 | 已修复 |
| 6 | P2 | 健壮性 | `server:837-856` | 等待 runner 上报 PID 是 500 次无 sleep 忙等 + 1s 兜底，重载下可能孤儿化 | 已修复 |
| 7 | P2 | 正确性 | `server:343-375`、`933-948` | 只看包装 PID；包装进程死后业务子进程失联且 PID 文件被删 | 已修复 |
| 8 | P2 | 设计 | `server:377-388`、`933-1000` | 运行时状态（NO_LOG/日志路径）不持久化，stop 可能写错日志 | 已修复 |
| 9 | P2 | 正确性 | `server:226-234`、`508-524` | 无符号整数允许前导零，`LOG_MAX_BACKUPS=08` 二次启动报 `Illegal number` | 已修复 |
| 10 | P2 | 设计/文档 | `server:569-590`、`1080`、`1175`、`1241`、`README.md:150` | CLI 只能覆盖部分配置；`status/ps/logs` 跳过 `validate_config`；文档声称“所有参数可命令行设置” | 已修复 |
| 11 | P2 | 可移植性 | `server:282-300` | `kill -0` 对他人进程返回 EPERM 非零，hidepid 回退只对同用户有效 | 已修复 |
| 12 | P2 | 安全/体验 | `server:1312-1419` | 非交互环境 `clean` 不经确认直接删除；崩溃残留临时文件不清理 | 已修复 |
| 13 | P2 | 安全 | `server:51-125`、`377-388`、`781-783` | `.env` 可覆盖 `PATH/IFS` 等管理器自身环境；命令与日志默认权限过宽 | 已修复 |
| 14 | P2 | 健壮性 | `server:1283-1290` | `logs -f` 用 `\|\|` 回退，`tail -F` 运行期失败/中断会再起一个 `tail -f` | 已修复 |
| 15 | P2 | 健壮性 | `server:720-808` | `START_COMMAND` 语法错误在钩子与日志轮转之后才暴露，缺少 preflight | 已修复 |
| 16 | P2 | 体验 | `server:1042-1075` | `restart` 强制要求重新提供 `START_COMMAND`，不利用 PID 文件里的 `cmd` | 已修复 |
| 17 | P3 | 可维护性 | 多处 | 自定义 `.env` 解析器、滚动逻辑、路径解析、等待循环、glob 循环重复；全局变量靠前缀隔离 | 已修复（保留 POSIX 前缀风格） |
| 18 | P3 | 可维护性 | `server:598-660`、`1134-1220` | runner 以多行 `sh -c` 形式进入 argv，`ps` 可读、受 ARG_MAX 限制、`RR_WATCH` 可被业务命令覆盖 | 已修复 |
| 19 | P3 | 接口一致性 | `server:933-1075`、`1480` | `shutdown` 语义易误解；无 `stop --force`；`-h` 内部返回 2；`clean` 取消返回 1 | 已修复 |
| 20 | P3 | 工程化 | `tests/run.sh`、仓库根 | 无 CI；shellcheck 存在信息级噪音；测试对进程启动时序敏感（本次已加等待） | 已修复 |
| 21 | P3 | 文档 | `README.md` | `ps` 示例与实际输出不一致（本次已修正）；其他已知限制描述可继续同步 | 已修复 |
| 22 | P3 | 系统集成 | `install`、`server.service` | 固定 90s `TimeoutStopSec`、单实例 unit 名、用户级 unit 依赖 lingering | 已修复 |

---

## 一、正确性与健壮性

### 1. 包装进程吞掉业务退出码（P1，已修复）

**位置**：`server:598-660`（`build_runner` 尾部）

`build_runner` 生成的脚本在业务命令结束后记录退出码，但最后一条命令是 `printf ... >> "$1"`，因此包装 shell 的退出状态恒为 0：

```sh
status=$?
...
printf "\n[manager] service exited with status %s ...\n" "$status" ... >> "$1"
# 没有 exit "$status"
```

探针（模拟完全相同的结构）：

```
recorded_status=1
wrapper_exit_code=0        <- 业务 false 退出 1，包装进程却返回 0
```

**影响**：systemd `Type=forking` / `Restart=on-failure`、supervisor、任何 `waitpid` 调用者都无法判断业务是正常退出还是崩溃；崩溃后不会自动拉起。`--log-rotate` 开启时，业务进程 `exec` 之后连日志标记也会缺失（见 #2）。

**修复**：已在 runner 尾部增加 `exit "$status"`（`server:657`），并在 README 已知限制中说明。修复后探针输出 `wrapper_exit_code=1`。

### 2. `START_COMMAND` 内联执行导致 `exec`/`exit` 绕过收尾（P1，待修）

**位置**：`server:598-660`

业务命令被直接拼进包装 shell 脚本，而不是作为子进程执行：

- 业务命令里出现 `exec ...`（很常见，如 `exec gunicorn ...`）会替换包装 shell，后续的 watcher 清理、退出码记录全部跳过；
- 业务命令里出现 `exit N` 会直接退出包装 shell，跳过退出码记录；
- `--log-rotate` 的 watcher 是包装 shell 的后台子进程，`exec` 后成为孤儿，持续 `sleep 300` 循环。

实证（`--log-rotate` + `exec sleep 2`，等待 `sleep 2` 退出后）：

```
28063     1 28060 sh -c ...(runner 全文)...
28064 28063 28060 sleep 300
```

`server.pid` 记录的 PID 已退出，`status` 会判定 stopped，但 watcher 仍在运行。

**建议**：把业务命令放进子 shell：

```sh
(
<START_COMMAND>
)
status=$?
```

探针验证在 `sh/dash/bash` 下 `( sleep 5 )` 会被优化为“包装 shell + sleep”两个进程，不改变 `ps` 预期的 2 进程结构；同时 `exec` 只替换子 shell，收尾代码、退出码记录和 watcher 清理都能正常执行。更彻底的做法是额外启动一个 `sh -c "$START_COMMAND"` 子进程并等待它，但会多一层 shell。

### 3. 持久化 `pgid` 未校验即可用于发信号（P1，待修）

**位置**：`server:343-375`（`check_pid`）、`server:465-474`（`signal_target`）、`server:305-308`（`kill_group`）

`check_pid` 从 PID 文件读取 `pgid` 时只检查非空，`pgid_valid` 只接受 `0/1`，但不校验 `pgid` 必须是大于 1 的数字：

```sh
CUR_PGID=$(meta_get pgid)
CUR_PGID_VALID=$(meta_get pgid_valid)
...
[ -n "${CUR_PGID}" ] || CUR_PGID_VALID=0
```

`signal_target` 只判断 `pgv=1` 且 `pg` 非空就调用 `kill_group`。`group_alive` 有 `>1` 检查，但 `signal_target` 没有。若 PID 文件被损坏或篡改（`STATE_DIR` 可写即可），写入：

```
<某个存活 PID>
start=<匹配的启动时间>
pgid=1
pgid_valid=1
```

以 root 执行 `stop` 会执行 `kill -s TERM -- -1`，向进程组 1（通常是 init/系统进程组）发信号，影响范围远超本服务。

**建议**：在 `check_pid` 中统一校验 `pgid` 为纯数字且 `>1`，并尽量校验该进程组确实属于记录的主进程（例如 `pgid == pid` 或主进程的 pgrp 与记录一致）；`signal_target` 内部再做一次防御性检查。

### 4. `HEALTH_COMMAND` 无超时（P1，待修）

**位置**：`server:552-555`（`run_health`）、`server:672-697`（`verify_start`）、`server:1080-1105`（`do_status`）

`HOOK_TIMEOUT` 只作用于 `BEFORE_COMMAND`/`AFTER_COMMAND`；`run_health` 直接 `sh -c` 执行且没有任何超时：

```sh
run_health() {
    [ -n "${HEALTH_COMMAND}" ] || return 0
    ( cd "${WORK_DIR}" 2>/dev/null && sh -c "${HEALTH_COMMAND}" ) >/dev/null 2>&1
}
```

**影响**：

- 健康检查命令卡住（如 TCP connect 未设超时、脚本等待锁）时，`start` 永久挂起，且持有互斥锁，其他 `stop/restart/clean` 全部报 “another operation in progress”；
- `status` 也会执行同一命令并永久挂起；
- systemd 下 `ExecStart` 会等到 `TimeoutStartSec=120` 才被杀，但独立使用时没有兜底。

**建议**：复用 `HOOK_TIMEOUT` 的思路增加 `HEALTH_TIMEOUT`（默认如 5s，0 表示不限制），`timeout` 不可用时至少用后台进程 + 轮询兜底；`status` 可加 `--no-health`。

### 5. 锁的陈旧清理存在 TOCTOU（P2，待修）

**位置**：`server:417-451`（`acquire_lock`）

流程是“读持有者 → 判定死亡 → `rm -f` 锁 → 下一轮 `set -C` 创建”。两个进程同时遇到陈旧锁时可能出现：

1. A 读到陈旧锁，判定持有者已死；
2. B 删除陈旧锁并成功创建自己的锁；
3. A 执行 `rm -f` 删掉 B 的新锁；
4. A 再创建自己的锁成功 → A、B 同时持锁。

概率低，但在 CI/批量运维脚本并发触发时是真实风险。另外，遇到存活持有者时直接失败而不是短暂等待，systemd 启动与手工操作重叠时容易报错。

**建议**：优先用 `flock`（Linux 普遍可用）或 `mkdir` 原子锁；如果坚持文件锁，删除前比较 inode/内容，或用“临时文件 + `mv -n`/硬链接”方式；可选增加 `LOCK_WAIT` 重试窗口。

### 6. 等待 runner 上报 PID 的忙等与兜底（P2，待修）

**位置**：`server:837-856`

```sh
while [ "${_sh_i}" -lt 500 ]; do
    if [ -s "${_sh_pid_file}" ]; then ... break; fi
    _sh_i=$((_sh_i + 1))
done
if [ -z "${START_PID}" ]; then
    sleep 1
    ...
fi
...
case "${START_PID}" in ''|*[!0-9]*) START_PID=${_sh_bg} ;; esac
```

问题：

- 500 次循环没有任何 `sleep`，是纯 CPU 忙等；
- 忙等 + 一次 1s 等待后若仍未看到 PID 文件，会回退到 `$!`。在 `setsid` 需要 fork 或系统负载很高时，`$!` 可能是已退出的瞬时父进程，后续 `verify_start` 判失败并清理，而真实 runner 稍后才启动，成为无人跟踪的孤儿；
- 超时后没有对“已启动但未上报”的进程组做兜底清理。

**建议**：改成带 `sleep` 的轮询（例如 0.05~0.1s，总窗口 5~10s），超时后明确失败并尝试清理；同时保留 `start_abort` 的信号兜底。

### 7. 只看包装 PID，包装进程死亡后子进程失联（P2，待修）

**位置**：`server:343-375`、`server:933-948`

`check_pid` 只检查 PID 文件第一行（包装 shell）是否存活。若包装 shell 被外部杀死（`kill -9`、OOM、容器信号），业务子进程仍在运行：

- `check_pid` 判定死亡并删除 PID 文件；
- `status`/`ps` 显示 stopped；
- `stop` 打印 “Server is not running”；
- 业务进程继续占用端口，直到人工清理。

README 已知限制 #5 提到“不处理进程组逃逸”，但“包装进程死亡、同组子进程仍在”是更常见的情况，且 PID 文件里已经记录了 `pgid`，具备检测条件。

**建议**：`check_pid` 在主 PID 不存活时，若 `pgid_valid=1` 且 `group_alive` 为真，仍视为服务残留，至少让 `stop` 能向进程组发信号；`status` 给出“wrapper dead, group alive”的明确状态。

### 8. 运行时状态未持久化，stop 可能写错日志（P2，待修）

**位置**：`server:377-388`（PID 元数据）、`server:933-1000`（`stop_service`）

PID 文件只记录 `pid/start/pgid/pgid_valid/cmd`，没有记录本次启动实际使用的 `LOG_FILE`、`NO_LOG` 等。`stop` 依赖当前环境/`.env` 重新推导这些值：

- 用 CLI `start --no-log` 启动后，直接执行 `stop`：若目录里残留上一次运行的历史日志，`stop` 会向该历史日志追加 `[manager] service stopped by manager`；
- 启动后修改 `.env` 的 `LOG_DIR`/`LOG_FILE_NAME`，`stop` 会把标记写到新路径，而不是服务实际使用的日志；
- `status` 停止状态下的 “Last exit” 也只读当前 `LOG_FILE`，轮转后的 `.bak.N` 里的退出记录看不到。

实证（`--no-log` 启动后 `stop`）：

```
2a3
> [manager] service stopped by manager (SIGTERM) at 2026-12-25 00:43:50
```

**建议**：把 `log_file`、`no_log` 等实例级信息写入 PID 元数据（或独立 state 文件），`stop/status/restart` 优先读取实例元数据；同时为 `stop` 增加与 `start` 对应的 `--no-log` 开关（或自动识别）。

### 9. 前导零导致算术错误（P2，待修）

**位置**：`server:226-234`（`_validate_uint`）、`server:508-524`（`rotate_log`）

`_validate_uint` 只检查是否全为数字，`LOG_MAX_BACKUPS=08` 会通过校验；首次启动时日志文件不存在，`rotate_log` 提前返回，问题被掩盖；第二次启动日志存在，执行 `$((LOG_MAX_BACKUPS - 1))`：

```
$ LOG_MAX_BACKUPS=08 ./server start ...
./server: 515: Illegal number: 08
```

`sh/dash/bash` 都把 `08` 视为非法八进制。`LOG_MAX_BACKUPS=010` 则会被当成八进制 8，行为与用户预期不一致。

**建议**：`_validate_uint` 拒绝前导零（`0?*`），或在配置加载阶段规范化（去掉前导零，避免依赖 `10#` 这类非 POSIX 语法）；同时给数值设置合理上限，避免超大 `STOP_TIMEOUT`/`LOG_MAX_BACKUPS`。

### 10. 配置覆盖不完整与校验不一致（P2，待修）

**位置**：`server:569-590`、`server:1080`、`server:1175`、`server:1241`、`README.md:150`

- README 写“所有参数均可通过 `.env`、shell 环境变量或命令行设置”，实际命令行只支持 `-c/-b/-a/--no-log/--log-rotate/--no-log-rotate`；`LOG_DIR`、`STATE_DIR`、`WORK_DIR`、`START_WAIT`、`STOP_TIMEOUT`、`HOOK_TIMEOUT`、`HEALTH_COMMAND` 无法通过命令行覆盖；
- `.env` 设 `NO_LOG=1` 后没有 `--log` 反向开关（而 `LOG_ROTATE_DAILY` 有 `--no-log-rotate`），不对称；
- `validate_config` 只在 `start/stop/shutdown/restart/clean` 调用，`status/ps/logs/paths` 不校验；`status` 可能使用非法 `LOG_FILE_NAME` 或非法的 `HEALTH_COMMAND` 配置直接运行；
- `start` 与 `restart` 对缺失 `START_COMMAND` 的检查重复且提示文案不同（`server:1045-1049` 与 `server:723-728`）。

**建议**：统一在入口做 `validate_config`；为所有配置提供一致的 CLI 覆盖方式（或至少修正 README 表述）；增加 `--log` 覆盖 `NO_LOG`。

### 11. `kill -0` 回退的跨用户误判（P2，待修）

**位置**：`server:282-300`

注释称 “works for processes owned by other users”，但 `kill -0` 对“存在但无权限”的进程返回 EPERM，shell 退出码非 0，因此会被判为“已死”。在 `hidepid=2` 且服务由其他用户启动的场景，`/proc/<pid>/stat` 不可读 → 回退 `kill -0` 失败 → `check_pid` 删除 PID 文件并报告 stopped。对同用户启动的服务没有问题，但注释与设计意图不符。

**建议**：至少修正注释与 README 描述；如需支持跨用户，可在 Linux 上用 `kill -0` 的 stderr 区分 EPERM，或读取 `/proc/<pid>` 目录是否存在作为辅助信号（`[ -d /proc/$pid ]` 在 hidepid 下也不可见时无法区分，需明确限制）。

### 12. `clean` 的非交互破坏性行为与残留清理（P2，待修）

**位置**：`server:1312-1419`

- 标准输入不是 TTY 且未传 `-y` 时，`clean` 直接执行删除（README 已声明，但对破坏性操作来说默认放行不安全；CI 里误执行 `./server clean` 会直接清空日志）；
- 只清理 `server.log`、`.bak.*`、`.hook.*`；崩溃残留的 `.server.pid.tmp.*`、`.server.pid.start.*`（`SIGKILL` 中断 start 时）不会被清理；
- 确认被取消时返回 1，和“操作失败”混在一起。

**建议**：非交互环境要求显式 `-y`（否则退出并提示），或提供 `--force`；增加对 PID/state 临时文件的清理（可在 `clean --state` 中，避免误删正在使用的文件）；取消返回 0 或专用退出码。

### 13. `.env` 与日志/命令的暴露面（P2，待修）

**位置**：`server:51-125`（`load_env`）、`server:377-388`（`write_pid_file`）、`server:781-783`（日志会话头）

- `load_env` 在校验 key 后会把 `.env` 中任意变量 `export` 到管理器进程，包括 `PATH`、`IFS`、`ENV`、`LD_PRELOAD` 等；虽然 `.env` 被视为可信配置，但管理器自身后续命令（`awk`、`sed`、`rm` 等）会使用被覆盖的 `PATH`，`IFS` 也可能影响未加引号的展开。建议对管理器自身保留一组保留变量（或至少在加载后固定 `PATH`/`IFS`），仅将业务变量传给 runner；
- `START_COMMAND` 会写入 PID 文件 `cmd=` 和日志会话头，可能包含 token/密码；PID 文件与日志默认按 umask 创建，可能被同机其他用户读取。建议对含敏感信息的命令做脱敏或提示，关键文件使用 `umask 077` 创建。

### 14. `logs -f` 的回退策略（P2，待修）

**位置**：`server:1283-1290`

```sh
tail -n "${_lg_lines}" -F "${LOG_FILE}" 2>/dev/null || tail -n "${_lg_lines}" -f "${LOG_FILE}"
```

`||` 把“系统不支持 `-F`”和“`tail -F` 运行期失败/被信号中断”混在一起：一旦 `tail -F` 因任何原因非零退出，就会再启动一个 `tail -f`，可能让用户按两次 Ctrl-C 才能退出，或在文件权限/磁盘错误时陷入重启循环。

**建议**：启动前探测一次 `tail -F` 支持性（例如 `tail -F /dev/null` 的用法或 `tail --help`），选择一次 `-F` 或 `-f`，不要用 `||` 兜底运行期失败。

### 15. 缺少启动前 preflight（P2，待修）

**位置**：`server:720-808`

`BEFORE_COMMAND` 成功后才轮转日志，随后才把 `START_COMMAND` 交给 `sh -c`。如果 `START_COMMAND` 有 shell 语法错误（例如引号不配对），失败发生在日志已经轮转、钩子已经执行之后；`verify_start` 只能看到包装进程立即退出。`BEFORE_COMMAND` 失败有“不轮转日志”的保护，语法错误却没有。

**建议**：在轮转日志前用 `sh -n -c "${START_COMMAND}"` 做语法预检；同时校验 `START_COMMAND` 中是否误用了 `$1..$4`（runner 保留参数，README 已有说明，但可提前告警）。

### 16. `restart` 对 `START_COMMAND` 的强依赖（P2，待修）

**位置**：`server:1042-1075`

PID 文件已经记录 `cmd=...`，但 `restart` 仍要求当前环境/`.env`/CLI 提供 `START_COMMAND`；若最初通过 `--command` 启动、`.env` 未配置，后续 `restart` 会直接报错，无法重启正在运行的服务。另外 stop 成功后无条件 `sleep 1`，属于经验性等待。

**建议**：在 `START_COMMAND` 缺失时，可回退使用 PID 元数据里的 `cmd`（并打印告警，提示可能不是最新配置），或提供 `--use-recorded` 显式选项；`sleep 1` 可改为等待进程组完全消失（`stop_service` 已保证）后立即继续。

---

## 二、设计不合理 / 实现不优雅

### 17. 重复实现与全局变量风格

- `.env` 解析器约 75 行，自行实现引号/注释/CRLF/裁剪，边界情况多（如 `KEY="a" "b"` 会被错误剥引号）；建议补充边界测试或明确只支持简化子集；
- `rotate_log` 与 runner 里的 `rr_rotate` 是两套滚动实现（一次 rename、一次 copytruncate），逻辑相似但需同步维护；
- `_resolve_script_dir`、`_anchor_path`、`_sed_escape` 在 `server` 与 `install` 中重复（POSIX sh 无共享库可以理解，但可在注释中标注同步关系，或抽成 `lib.sh` 由两者 `.` 引入）；
- `stop_service` 的两段等待循环、`do_clean` 的两段 glob 循环、`do_start`/`do_restart` 的参数校验重复；
- POSIX sh 没有 `local`，全脚本使用 `_le_*`、`_ss_*`、`_cl_*` 等前缀模拟命名空间，函数间通过全局变量传值（`LOCK_ERROR`、`START_FAIL_REASON`、`CUR_*`）。可读性尚可，但调用链变深后容易互相覆盖；可考虑在需要隔离处使用子 shell 或明确输入输出。

### 18. runner 作为多行 argv（`server:598-660`）

`build_runner` 生成的多行脚本通过 `sh -c "${_ss_runner}" manager ...` 传入：

- 在 `ps`/`/proc/cmdline` 中暴露完整启动命令与脚本内容（`ps` 示例里的长 argv 已经能说明问题），可能泄露命令里的敏感参数；
- 命令很长时受 `ARG_MAX` 限制；
- 业务命令与收尾脚本同处一个 shell，出现 #2 的 `exec`/`exit` 问题，且业务命令可以覆盖 `RR_WATCH`、`$1..$4` 等 runner 内部状态；
- README 中的 `ps` 示例已与当前实现不一致（本次已修正）。

**建议**：将 runner 拆成独立的小脚本或通过环境变量/临时文件传入 `START_COMMAND`；业务命令单独子进程执行；runner 内部变量使用不易冲突的前缀并 `readonly`（POSIX 支持 `readonly`）。

### 19. 命令与接口一致性

- `shutdown` 实际语义是“强制停止（SIGKILL）”，容易与系统关机混淆；建议提供 `stop --force` 并保留 `shutdown` 作为别名；
- `start -h` 在 `parse_start_options` 返回 2，再由 dispatch 映射为 0；`stop` 不接受任何选项，`clean` 取消返回 1，退出码语义不统一；
- `status`/`ps`/`paths`/`logs` 等只读命令未调用 `validate_config`，与写命令校验不一致；
- `stop_service` 通过 `signal_target`/`target_alive` 传 4 个位置参数（pid/pgid/pgid_valid），可考虑封装成一个“目标描述”或统一从 `CUR_*` 读取，减少参数错位风险。

### 20. 工程化与测试

- `shellcheck -s sh server` 目前仍有 `SC2317`（`start_abort` 的 disable 注释写的是 `SC2329`，版本差异导致噪音）；`tests/run.sh` 有 `SC2086`（`${SERVER_SHELL}` 故意分词）。建议统一注释并固定 shellcheck 版本；
- 仓库没有 CI 配置（`.github/workflows` 等），dash/bash/busybox 矩阵与 shellcheck 依赖人工执行；
- 测试中 `services()` 依赖 `python` 进程的 `comm` 与 `cwd`，在 `python3` 是 pyenv shim 的环境里，`START_WAIT=0` 会观察到 shim 启动中的临时进程，导致断言偶发失败（本次已增加 `wait_services` 轮询修复）；这属于测试时序假设过强；
- 缺少对以下场景的自动化覆盖：`stop` 的 SIGKILL 升级、真实跨天日志滚动（目前只验证启动不报错）、健康检查超时/失败、锁竞争、`hidepid`/无 `/proc` 回退、`.env` 异常输入告警、`clean` 非交互行为。

### 21. 文档漂移

- `README.md:150` “所有参数均可通过命令行设置”与实现不符（见 #10）；
- `ps` 示例已修正（原示例仍显示 `sh -c 'python3 app.py; :'`）；
- `--no-log` 章节说 stop 不会向历史日志追加标记，但仅当 `NO_LOG` 通过环境/`.env` 设置时成立，CLI `--no-log` 启动的实例无法被 stop 识别（见 #8）；
- 旧审查报告称 shellcheck 0 条提示，当前版本存在 info 级噪音，可更新或固定版本。

### 22. 本次 systemd 集成的已知取舍

- `server.service` 使用 `Type=forking` + `PIDFile=`，依赖 `server paths` 解析生效的 PID 文件；修改 `STATE_DIR`/`PID_FILE_NAME` 后需重新 `./install enable`，否则 systemd 找不到 PID 文件；
- `TimeoutStopSec=90` 固定，若用户把 `STOP_TIMEOUT` 设到 75s 以上，systemd 会先于管理器升级；后续可由 `install` 读取配置动态渲染；
- unit 名固定为 `server.service`，同一台机器多实例需要不同的 unit 名（可演进为 `server@.service` 模板 + 实例名）；
- `--unit-dir` 只改变 unit 文件落盘位置，`systemctl` 仍按 `--system/--user` 操作；主要用于测试/特殊布局；
- 用户级 unit 需要 lingering 才能在未登录时开机启动，`install` 会检测并提示，但不会自动执行 `loginctl enable-linger`（避免权限/策略副作用）。

---

## 三、作为入口管理脚本缺失的必要能力

按优先级从高到低：

### A. 进程监管与生命周期
1. **自动重启/崩溃恢复**：本次已通过 systemd `Restart=on-failure` 部分补齐；独立运行仍无守护。可考虑可选的内置 `AUTO_RESTART`/退避与崩溃循环上限，或明确只推荐 systemd。
2. **`reload` 命令**：README 已列为已知限制；可作为可选 `RELOAD_COMMAND` 或 `SIGHUP` 封装。
3. **停机钩子**：目前只有 `BEFORE_COMMAND`/`AFTER_COMMAND`，缺少 `BEFORE_STOP`/`AFTER_STOP`/`ON_EXIT`，难以做优雅下线、摘流量、清理临时资源。
4. **`stop --force` / `--timeout`**：`shutdown` 语义不直观，且无法临时覆盖 `STOP_TIMEOUT`。
5. **`start --foreground`**：排障时希望直接前台运行并接管信号，而不是后台化后再 `logs -f`。
6. **健康检查超时/重试间隔**（见 #4）与独立 `health` 命令。

### B. 配置与自检
7. **`config` / `configtest` / `doctor`**：打印生效配置、校验 `.env`、检查 `START_COMMAND` 语法、目录可写性、依赖命令（`setsid/awk/timeout/tail -F`）、健康命令可执行性；这是入口脚本最值得补的运维能力之一。
8. **`--version`**：可执行程序的基本元数据。
9. **全量 CLI 覆盖 + `--env-file`**：支持多实例/不同配置目录；`NO_LOG` 的 `--log` 反向开关。
10. **`--instance`/多实例命名**：目前依赖手工改 `PID_FILE_NAME`/`LOG_FILE_NAME`，且 `.env` 仍共享；可演进为实例前缀与 `server@.service`。

### C. 可观测性与日志治理
11. **按大小滚动 / 按天保留策略**：`--log-rotate` 只按天 copytruncate，单次运行日志无上限；可增加 `LOG_MAX_SIZE`、保留天数、`logrotate` 示例配置。
12. **日志时间戳/前缀与结构化输出**：当前业务输出原样写入，定位跨服务事件困难。
13. **`logs` 查看轮转备份**：目前只能看当前文件；可支持 `--all`/`--backup N`。
14. **`status --json` / `--quiet`**：便于监控系统消费；目前只能解析人类输出（退出码设计不错）。
15. **退出状态持久化**：把最后退出码/退出时间/重启次数写入 state 文件，`status` 不必 `grep` 整个日志，也能跨轮转查看。
16. **崩溃通知**：`ON_EXIT` 钩子或 webhook/邮件通知，便于无人值守服务排障。

### D. 分发、安装与工程化
17. **`install` 的 `uninstall`/`upgrade`/`status`**：本次已实现 `enable/disable/status`；后续可加 `uninstall`（disable + 清理残留 state/log）与版本升级检查。
18. **CI 与发布**：增加 GitHub Actions（dash/bash/busybox shellcheck + 回归测试），固定 shellcheck 版本；发布打包/校验和。
19. **man page / shell completion**：作为可执行工具便于团队使用。
20. **安全基线**：PID/日志权限、命令脱敏、`.env` 权限检查、保留环境变量清单（见 #13）。

---

## 四、本次落地改动

### 新增文件

- `server.service`：systemd unit 模板。`Type=forking` + `PIDFile=` 跟踪包装进程；`ExecStart=".../server" start`、`ExecStop=".../server" stop`；`Restart=on-failure`、`RestartSec=5`；`TimeoutStartSec=120`、`TimeoutStopSec=90`；`After=network.target`；`WantedBy=multi-user.target`（系统）或 `default.target`（用户）。
- `install`：POSIX sh 安装脚本：
  - `enable`：校验模板/现有 unit 归属 → 通过 `server paths` 解析 `PID_FILE` → 渲染绝对路径 → 原子写入 unit 目录 → `systemctl daemon-reload` → `systemctl enable server.service`；支持 `--now`；
  - `disable`：可选 `--stop` → `systemctl disable` → 仅删除带本脚本标记的 unit 文件 → `daemon-reload`；幂等；
  - `status`：显示安装/启用/运行状态；用户级 unit 检测 lingering 并提示；
  - 选项：`--system`/`--user`（默认 root 系统、非 root 用户）、`--unit-dir DIR`（测试/自定义布局）、`--dry-run`；
  - 通过 `env -i PATH=... server paths` 解析配置，避免安装时 shell 环境与 systemd 启动环境不一致导致 `PIDFile` 错配；持久配置要求写在 `.env`。

### 对 `server` 的改动

- `build_runner` 末尾增加 `exit "$status"`（修复 #1，systemd `Restart=on-failure` 生效的前提）；
- 新增只读命令 `paths`，输出 `SCRIPT_DIR/LOG_DIR/LOG_FILE/STATE_DIR/PID_FILE/LOCK_FILE/WORK_DIR`，供 `install` 与外部脚本使用；
- 文件权限改为可执行（`100755`），与 README 的 `./server` 用法一致。

### 测试与文档

- `tests/run.sh`：新增 `paths` 与 `install enable/disable` 测试（临时 unit 目录 + 伪 `systemctl`，不触碰系统配置）；新增 `wait_services` 轮询修复 `python3` 为 pyenv shim 时的启动时序误报。当前 `sh` 与 `SHELL=bash` 下均 **50/50 通过**。
- `README.md`：新增目录项、systemd 开机自启章节、`paths` 命令说明，更新已知限制与测试说明，修正 `ps` 示例；
- `.env.example`：补充 systemd 持久配置提示。

### 验证记录

- `sh -n server`、`bash -n server`、`sh -n install`、`bash -n install`：通过；
- `shellcheck -s sh install`：0 条提示；
- 渲染后的 `server.service` 经 `systemd-analyze verify` 校验：通过（无输出/无错误）；
- `sh tests/run.sh`、`SHELL=bash sh tests/run.sh`：各 50 通过、0 失败（多次重复运行验证）；
- 探针复现：#1 退出码（已修复）、#2 `exec` watcher 泄漏、#8 `--no-log` stop 标记、#9 `LOG_MAX_BACKUPS=08` 二次启动报错。

---

## 五、建议修复顺序

1. **立即**：恢复/校验 `pgid`（#3）、给 `HEALTH_COMMAND` 加超时（#4）、`START_COMMAND` 子 shell 隔离（#2）。
2. **短期**：锁实现（#5）、runner PID 上报轮询（#6）、实例状态持久化（#8）、整数校验（#9）、`clean` 非交互保护（#12）。
3. **中期**：`configtest/doctor`、`reload`、停机钩子、`stop --force/--timeout`、日志大小滚动与 `status --json`。
4. **长期**：`--env-file`/多实例、`server@.service`、CI 矩阵与发布流程、安全基线（权限/脱敏/保留环境变量）。

---

## 六、第二轮修复记录（2026-12-25）

首轮列出的 #1–#22 已全部处理，并补齐了「三、缺失能力」中的主要运维能力。

| 编号 | 修复内容 | 验证 |
|------|----------|------|
| 1 | 已在首轮增加 `exit "$status"`；本轮保持并补充测试（退出码/状态文件） | 95 断言通过 |
| 2 | 业务命令在子 shell 中执行并 `set --`；watcher 增加 TERM/EXIT trap 清理 `sleep` 子进程 | `exec sleep 2 --log-rotate` 探针：退出后无残留 watcher/进程组 |
| 3 | `check_pid` 校验 `pgid` 为 >1 数字；优先使用 `/proc` 观察到的真实进程组；`signal_target` 再做防御性校验 | 篡改 `pgid=1` 后 `stop` 只停止真实服务组，无越权信号 |
| 4 | 新增 `HEALTH_TIMEOUT`（默认 5s）、`HEALTH_INTERVAL`；`run_with_timeout` 优先 `timeout`，否则内置 watchdog；`status --no-health`、`health` 命令 | 健康命令挂起时 `start` 在超时后失败，无残留进程 |
| 5 | 锁优先使用 `flock`（不删除锁文件、无陈旧清理竞态）；无 `flock` 时回退文件锁；新增 `LOCK_WAIT` 重试；spawn/hook 关闭锁 fd | `flock` 占用时立即失败，`LOCK_WAIT=3` 等待后成功 |
| 6 | 等待 runner PID 改为 50 次 `sleep_short` 轮询；超时不再盲信 `$!`，确认存活才使用，否则明确失败并清理 | 正常启动/重载/失败清理测试通过 |
| 7 | `check_pid` 在主进程退出但进程组仍存活时返回“运行中（孤儿组）”；`status`/`ps`/`stop` 支持孤儿进程组 | `kill -KILL` 包装进程后 `status` 报告 process group，`stop` 清理业务进程 |
| 8 | PID 元数据增加 `log_file`/`no_log`；`stop`/`reload`/`status` 优先使用实例元数据；新增 `.server.pid.exit` 与 `.server.pid.state` | `--no-log` 启动后 stop 不再写历史日志；`status --json` 读取退出状态/启动次数 |
| 9 | `_validate_uint` 拒绝前导零；新增数值配置统一校验 | `LOG_MAX_BACKUPS=08` 被 `configtest`/启动拒绝 |
| 10 | 新增全局 `--set KEY=VALUE`、`--env-file`、`--instance`、`--log`；`status/ps/logs/paths/config/configtest/doctor` 统一校验配置；README 同步 | `--set`/`--env-file`/`--instance`/`--log` 测试通过 |
| 11 | `process_alive` 在 `/proc` 不可读时先检查目录存在，再对 `kill -0` 的 EPERM 做 best-effort 识别；README 说明 hidepid 限制 | 代码路径检查；同用户/hidepid=1 更稳健 |
| 12 | `clean` 非 TTY 且无 `-y` 时拒绝执行；取消返回 0；清理 `.start.*`/`.runner.*`/`.tmp.*` 等残留；新增 `--state` | 非交互拒绝、`clean -y` 删除当前+备份日志、`clean --state` 清理状态文件 |
| 13 | 全局 `umask 077`；`.env` 忽略 `IFS`/`LD_PRELOAD` 等保留键并告警非法行；服务 `PATH` 与管理器 `PATH` 隔离；新增 `HIDE_COMMAND` | 保留键被忽略、日志/PID 为 0600、`HIDE_COMMAND=1` 隐藏命令 |
| 14 | `logs -f` 启动前探测一次 `tail -F` 支持性，选定 `-F` 或 `-f`，不再用 `\|\|` 兜底运行期错误 | 代码检查 + `logs -f` 测试路径 |
| 15 | 启动前对 `START_COMMAND` 执行 `sh -n -c` 预检（在钩子与日志轮转之前）；`configtest`/`doctor` 同步校验 | 语法错误启动直接失败，不轮转日志 |
| 16 | `restart` 缺失 `START_COMMAND` 时回退使用 PID 元数据 `cmd`（隐藏命令除外）并告警；移除无条件 `sleep 1` | 代码路径；测试通过 |
| 17 | 提取 `list_clean_files`/`state_set`/`run_with_timeout`/`_dir_usable` 等辅助；修正 `.env` 引号剥离与告警；其余 POSIX 无 `local` 的全局变量风格保留并在文档说明 | shellcheck 0 提示；.env 边界测试通过 |
| 18 | runner 改为写入 `STATE_DIR` 下 0600 临时脚本，不再通过 `sh -c` 多行 argv；业务命令子 shell 隔离 `RR_WATCH`/位置参数；启动后删除 runner 文件 | `ps` 不再暴露 runner 文本；长命令不受 ARG_MAX 限制 |
| 19 | 新增 `stop --force/--timeout`；`shutdown` 保留为强制停止别名；`-h` 直接退出 0；`clean` 取消返回 0；新增 `status --json/--quiet/--no-health`、`logs --all/-b`、`health`、`version`、`reload`、`start --foreground` | 新增断言全部通过 |
| 20 | 修复 shellcheck 注释（`start_abort` 同时禁用 `SC2317,SC2329`，兼容新旧版本）与测试 `SC2086`；新增 `.github/workflows/ci.yml`（dash/bash/busybox + shellcheck + unit verify）；测试增加 `wait_services` 并扩展到 95 断言 | `shellcheck` 0 提示；CI 配置完成 |
| 21 | 重写 README 与 `.env.example`，同步全部命令/选项/配置/安全/兼容性/已知限制；更新本报告状态 | 文档与实现一致 |
| 22 | `install` 通过 `server config` 动态渲染 `TimeoutStartSec`/`TimeoutStopSec`；新增 `uninstall`、`--version`、`--unit-name`（多实例 unit 名）；保留 lingering 提示 | 动态超时渲染测试、`--unit-name` 测试通过 |

### 缺失能力落地情况

- 已落地：`reload`、停机/退出钩子、`stop --force/--timeout`、`start --foreground`、健康超时/间隔与 `health`、`config/configtest/doctor`、`--version`、`--env-file`/`--set`/`--instance`、日志大小滚动/按天清理/备份查看、`status --json/--quiet/uptime/start_count`、退出状态持久化、`ON_EXIT` 崩溃通知钩子、`install uninstall/status/--unit-name`、CI、安全基线（umask/保留键/PATH 隔离/HIDE_COMMAND）、可选 `AUTO_RESTART`。
- 仍保留为可选增强（未纳入本次）：逐行业务日志时间戳（`LOG_TIMESTAMP`）、man page 与 shell completion、发布打包/校验和、`server@.service` 模板（当前用 `install --unit-name` 支持多实例 unit 名）。

### 第二轮验证记录

- `sh -n` / `bash -n`：`server`、`install`、`tests/run.sh` 通过；
- `shellcheck -s sh server install`：0 条提示；`shellcheck -s sh -e SC2317 server install tests/run.sh`：0 条提示（含 CI 新版 shellcheck 的 `SC2329`）；
- 渲染后的 `server.service` 经 `systemd-analyze verify` 校验通过；
- `sh tests/run.sh` 与 `SHELL=bash sh tests/run.sh`：各 **95 通过、0 失败**；
- 探针复现并验证：`exec` watcher 清理、孤儿进程组 `status/ps/stop`、`pgid=1` 篡改安全、`AUTO_RESTART`、日志大小滚动、`--set/--env-file/--instance/--log`、`flock` 等待、`HIDE_COMMAND`、JSON 转义、`clean --state`。
