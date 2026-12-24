#!/bin/sh
# =============================================================================
# Regression tests for the server manager.
#
# Usage:
#   sh tests/run.sh                    # run the manager with /bin/sh
#   SHELL='bash' sh tests/run.sh       # run the manager with another shell
#   SHELL='busybox sh' sh tests/run.sh
#
# Each test starts the demo service (test_server.py) in a temporary copy of
# the repository, so nothing in the working tree is touched. Requires Linux
# (/proc is used to count leaked service processes).
# =============================================================================
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SERVER_SHELL=${SHELL:-sh}
TMP=$(mktemp -d 2>/dev/null) || { echo "cannot create a temp dir" >&2; exit 2; }
PASS=0
FAIL=0

# shellcheck disable=SC2329  # invoked through the traps below
cleanup() {
    if [ -f "${TMP}/server.pid" ]; then
        (cd "${TMP}" && "${SERVER_SHELL}" ./server stop >/dev/null 2>&1)
    fi
    rm -rf "${TMP}"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM

cp "${ROOT}/server" "${ROOT}/test_server.py" "${ROOT}/install" "${ROOT}/server.service" "${TMP}/"
chmod +x "${TMP}/server" "${TMP}/install"

# Run the manager inside the temp dir (START_WAIT=0 keeps the tests fast).
# LOG_DIR is unset so a host environment value cannot redirect test logs away
# from the temporary directory.
srv() {
    # shellcheck disable=SC2086  # SERVER_SHELL may be "busybox sh"
    (cd "${TMP}" && env -u LOG_DIR START_WAIT="${START_WAIT:-0}" ${SERVER_SHELL} ./server "$@" 2>&1)
}

srv_stdin_null() {
    # shellcheck disable=SC2086
    (cd "${TMP}" && env -u LOG_DIR START_WAIT="${START_WAIT:-0}" ${SERVER_SHELL} ./server "$@" </dev/null 2>&1)
}

inst() {
    # shellcheck disable=SC2086
    (cd "${TMP}" && PATH="${TMP}/bin:${PATH}" SYSTEMCTL_LOG="${TMP}/systemctl.log" \
        ${SERVER_SHELL} ./install "$@" 2>&1)
}

pid_of() { head -n 1 "${TMP}/server.pid" 2>/dev/null; }

meta() { sed -n "s/^$1=//p" "${TMP}/server.pid" 2>/dev/null; }

# Number of demo service processes whose working directory is the temp dir.
services() {
    _n=0
    for _p in /proc/[0-9]*; do
        if [ "$(readlink "${_p}/cwd" 2>/dev/null)" = "${TMP}" ] \
            && grep -q python "${_p}/comm" 2>/dev/null; then
            _n=$((_n + 1))
        fi
    done
    printf '%s\n' "${_n}"
}

# Wait until the demo service has finished exec'ing (python3 may be a wrapper
# such as a pyenv shim, so START_WAIT=0 can observe it mid-startup).
wait_services() {
    _ws_want=$1
    _ws_i=0
    while [ "${_ws_i}" -lt 50 ]; do
        if [ "$(services)" = "${_ws_want}" ]; then
            return 0
        fi
        sleep 0.1
        _ws_i=$((_ws_i + 1))
    done
    return 1
}

assert_ok() {
    PASS=$((PASS + 1))
    echo "ok   - $1"
}

assert_fail() {
    FAIL=$((FAIL + 1))
    echo "FAIL - $1 (expected [$2], got [$3])"
}

assert_eq() {
    if [ "$2" = "$3" ]; then
        assert_ok "$1"
    else
        assert_fail "$1" "$2" "$3"
    fi
}

# -----------------------------------------------------------------------------
echo "== start / status / stop (manager shell: ${SERVER_SHELL}) =="
out=$(srv start -c "python3 test_server.py")
assert_eq "start succeeds and reports the PID" "0" "$?"
assert_eq "PID file is created" "1" "$([ -f "$TMP/server.pid" ] && echo 1 || echo 0)"

if command -v setsid >/dev/null 2>&1; then
    assert_eq "process group detected (pgid_valid=1)" "1" "$(meta pgid_valid)"
else
    echo "skip - setsid not available, pgid_valid check skipped"
fi

srv status >/dev/null
assert_eq "status returns 0 while running" "0" "$?"

wait_services 1
out=$(srv ps)
assert_eq "ps returns 0 while running" "0" "$?"
case "${out}" in
    *"2 process(es)"*"python3 test_server.py"*)
        assert_ok "ps lists the wrapper and the service process" ;;
    *) assert_fail "ps lists the wrapper and the service process" "2 processes" "${out}" ;;
esac
srv stop >/dev/null
srv ps >/dev/null
assert_eq "ps returns 3 when stopped" "3" "$?"
srv ps unexpected >/dev/null
assert_eq "ps rejects unknown arguments" "1" "$?"

srv start -c "python3 test_server.py" >/dev/null
wait_services 1

assert_eq "exactly one service process is running" "1" "$(services)"

srv stop >/dev/null
assert_eq "stop succeeds" "0" "$?"
srv status >/dev/null
assert_eq "status returns 3 when stopped" "3" "$?"
assert_eq "no service process survives stop" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== start is idempotent while the service is running =="
rm -rf "${TMP}/logs"
srv start -c "python3 test_server.py" >/dev/null
wait_services 1
first_pid=$(pid_of)
out=$(srv start -c "python3 test_server.py")
assert_eq "second start succeeds without starting a duplicate" "0" "$?"
case "${out}" in
    *"already running"*) assert_ok "second start reports the running instance" ;;
    *) assert_fail "second start reports the running instance" "already running" "${out}" ;;
esac
assert_eq "PID file is unchanged" "${first_pid}" "$(pid_of)"
assert_eq "live log is not rotated" "0" "$([ -f "$TMP/logs/server.log.bak.1" ] && echo 1 || echo 0)"
assert_eq "still exactly one service process" "1" "$(services)"
srv stop >/dev/null

# -----------------------------------------------------------------------------
echo "== restart =="
srv start -c "python3 test_server.py" >/dev/null
old_pid=$(pid_of)
out=$(srv restart -c "python3 test_server.py")
assert_eq "restart succeeds" "0" "$?"
if [ "$(pid_of)" != "${old_pid}" ]; then
    assert_ok "restart spawns a new process"
else
    assert_fail "restart spawns a new process" "new pid" "${old_pid}"
fi
if command -v setsid >/dev/null 2>&1; then
    assert_eq "restarted process group detected (pgid_valid=1)" "1" "$(meta pgid_valid)"
fi
srv stop >/dev/null
assert_eq "no service process survives stop after restart" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== --no-log discards all output =="
rm -rf "${TMP}/logs"
srv start -c "python3 test_server.py" --no-log >/dev/null
wait_services 1
assert_eq "no-log service is running" "1" "$(services)"
assert_eq "no log file is created" "0" "$([ -f "$TMP/logs/server.log" ] && echo 1 || echo 0)"
srv stop >/dev/null
assert_eq "no service survives no-log stop" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== --log-rotate starts the service with daily rotation =="
rm -rf "${TMP}/logs"
srv start -c "python3 test_server.py" --log-rotate >/dev/null
wait_services 1
assert_eq "log-rotate service is running" "1" "$(services)"
assert_eq "log file is created" "1" "$([ -f "$TMP/logs/server.log" ] && echo 1 || echo 0)"
srv stop >/dev/null
assert_eq "no service survives log-rotate stop" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== BEFORE_COMMAND failure keeps the previous log =="
rm -rf "${TMP}/logs"
srv start -c "python3 test_server.py" >/dev/null
srv stop >/dev/null
out=$(srv start -c "python3 test_server.py" -b "echo hook-out; false")
assert_eq "start fails when BEFORE_COMMAND fails" "1" "$?"
assert_eq "no backup is created on hook failure" "0" "$([ -f "$TMP/logs/server.log.bak.1" ] && echo 1 || echo 0)"
if grep -q "hook-out" "${TMP}/logs/server.log" 2>/dev/null; then
    assert_ok "hook output lands in the current log"
else
    assert_fail "hook output lands in the current log" "hook-out" "missing"
fi
assert_eq "no service is started after hook failure" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== .env parsing =="
cat > "${TMP}/.env" <<'EOF'
T_A=echo "hi" # trailing comment
T_B="v"   # c
T_C=echo 'x' # c
T_D=val   # c
T_E="a b"
T_F="it's a # not comment"
T_G=echo "unterminated # x
T_H=a#b # c
BEFORE_COMMAND=env | grep '^T_' | sort
START_COMMAND=sleep 30
EOF
rm -rf "${TMP}/logs"
srv start >/dev/null
assert_eq "start succeeds with .env" "0" "$?"
got=$(grep '^T_' "${TMP}/logs/server.log" 2>/dev/null | tr '\n' '|')
want="T_A=echo \"hi\"|T_B=v|T_C=echo 'x'|T_D=val|T_E=a b|T_F=it's a # not comment|T_G=echo \"unterminated # x|T_H=a#b|"
assert_eq "quoted values and comments are parsed as documented" "${want}" "${got}"
srv stop >/dev/null
rm -f "${TMP}/.env"

# -----------------------------------------------------------------------------
echo "== locking and argument validation =="
echo "1 1" > "${TMP}/.server.pid.lock"
out=$(srv stop)
assert_eq "a stale lock (recycled PID) is removed" "0" "$?"
case "${out}" in
    *"another operation"*) assert_fail "stale lock is not reported as live" "not running" "${out}" ;;
    *) assert_ok "a stale lock does not block stop" ;;
esac

srv start -c "python3 test_server.py" >/dev/null
echo "$$ 1" > "${TMP}/.server.pid.lock"
out=$(srv clean --dry-run)
assert_eq "clean --dry-run works without taking the lock" "0" "$?"
case "${out}" in
    *"would remove"*) assert_ok "clean --dry-run lists files while the lock is held" ;;
    *) assert_fail "clean --dry-run lists files while the lock is held" "would remove" "${out}" ;;
esac
rm -f "${TMP}/.server.pid.lock"
srv stop >/dev/null

srv stop unexpected >/dev/null
assert_eq "stop rejects unknown arguments" "1" "$?"
srv status unexpected >/dev/null
assert_eq "status rejects unknown arguments" "1" "$?"

# -----------------------------------------------------------------------------
echo "== server paths =="
out=$(srv paths)
assert_eq "paths succeeds" "0" "$?"
case "${out}" in
    *"PID_FILE=${TMP}/server.pid"*) assert_ok "paths reports the effective PID file" ;;
    *) assert_fail "paths reports the effective PID file" "PID_FILE=${TMP}/server.pid" "${out}" ;;
esac

# -----------------------------------------------------------------------------
echo "== config / configtest / doctor / version =="
out=$(srv version)
assert_eq "version succeeds" "0" "$?"
case "${out}" in
    *"server manager"*) assert_ok "version prints the version" ;;
    *) assert_fail "version prints the version" "server manager" "${out}" ;;
esac
out=$(srv config)
assert_eq "config succeeds" "0" "$?"
case "${out}" in
    *"PID_FILE=${TMP}/server.pid"*"START_WAIT="*) assert_ok "config prints resolved values" ;;
    *) assert_fail "config prints resolved values" "PID_FILE/START_WAIT" "${out}" ;;
esac
srv --set START_COMMAND="sleep 1" configtest >/dev/null
assert_eq "configtest accepts valid configuration" "0" "$?"
srv --set LOG_MAX_BACKUPS=08 configtest >/dev/null
assert_eq "configtest rejects leading zeros" "1" "$?"
srv --set START_COMMAND="sleep 1" doctor >/dev/null
assert_eq "doctor succeeds for a usable configuration" "0" "$?"

printf 'START_COMMAND=sleep 9\nSTOP_TIMEOUT=7\n' > "${TMP}/alt.env"
out=$(srv --env-file alt.env config)
case "${out}" in
    *"STOP_TIMEOUT=7"*) assert_ok "--env-file loads an alternate env file" ;;
    *) assert_fail "--env-file loads an alternate env file" "STOP_TIMEOUT=7" "${out}" ;;
esac
out=$(srv --set STOP_TIMEOUT=3 --set NO_LOG=0 config)
case "${out}" in
    *"STOP_TIMEOUT=3"*"NO_LOG=0"*) assert_ok "--set overrides configuration" ;;
    *) assert_fail "--set overrides configuration" "STOP_TIMEOUT=3 NO_LOG=0" "${out}" ;;
esac
out=$(srv --instance foo config)
case "${out}" in
    *"LOG_FILE=${TMP}/logs/foo.log"*"PID_FILE=${TMP}/foo.pid"*) assert_ok "--instance derives instance file names" ;;
    *) assert_fail "--instance derives instance file names" "foo.pid/foo.log" "${out}" ;;
esac
rm -f "${TMP}/alt.env"

# -----------------------------------------------------------------------------
echo "== status json/quiet, logs backups, clean =="
rm -rf "${TMP}/logs"
srv start -c "python3 test_server.py" >/dev/null
wait_services 1
out=$(srv status --json)
assert_eq "status --json succeeds while running" "0" "$?"
case "${out}" in
    *'"status":"running"'*'"pid":'*) assert_ok "status --json reports running state" ;;
    *) assert_fail "status --json reports running state" "running json" "${out}" ;;
esac
srv status --quiet >/dev/null
assert_eq "status --quiet succeeds while running" "0" "$?"
srv stop >/dev/null
srv start -c "sleep 5" >/dev/null
srv stop >/dev/null
out=$(srv logs --all)
case "${out}" in
    *"==> "*"server.log.bak.1"*) assert_ok "logs --all includes rotated backups" ;;
    *) assert_fail "logs --all includes rotated backups" "bak.1 header" "${out}" ;;
esac
out=$(srv logs -b 1)
case "${out}" in
    *"start"*) assert_ok "logs --backup reads a rotated backup" ;;
    *) assert_fail "logs --backup reads a rotated backup" "backup content" "${out}" ;;
esac
out=$(srv_stdin_null clean)
assert_eq "clean refuses without --yes when non-interactive" "1" "$?"
out=$(srv clean -y)
assert_eq "clean -y removes files" "0" "$?"
if [ ! -f "${TMP}/logs/server.log" ] && [ ! -f "${TMP}/logs/server.log.bak.1" ]; then
    assert_ok "clean removes both current and backup logs"
else
    assert_fail "clean removes both current and backup logs" "no log files" "$(ls "${TMP}/logs" 2>/dev/null)"
fi

# -----------------------------------------------------------------------------
echo "== hooks / reload / on_exit / foreground / health timeout =="
cat > "${TMP}/.env" <<'EOF'
START_COMMAND=sleep 30
RELOAD_COMMAND=echo reloaded > reload.out
BEFORE_STOP_COMMAND=echo before >> stop_hooks.out
AFTER_STOP_COMMAND=echo after >> stop_hooks.out
ON_EXIT_COMMAND=echo onexit >> exit_hook.out
EOF
srv start >/dev/null
assert_eq "start with hooks succeeds" "0" "$?"
srv reload >/dev/null
assert_eq "reload succeeds" "0" "$?"
assert_eq "reload command ran" "1" "$([ -f "${TMP}/reload.out" ] && echo 1 || echo 0)"
srv stop >/dev/null
assert_eq "stop with hooks succeeds" "0" "$?"
if grep -q before "${TMP}/stop_hooks.out" 2>/dev/null && grep -q after "${TMP}/stop_hooks.out" 2>/dev/null; then
    assert_ok "before/after stop hooks ran in order"
else
    assert_fail "before/after stop hooks ran in order" "before+after" "$(cat "${TMP}/stop_hooks.out" 2>/dev/null)"
fi
if grep -q onexit "${TMP}/exit_hook.out" 2>/dev/null; then
    assert_ok "on_exit hook runs on manager stop"
else
    assert_fail "on_exit hook runs on manager stop" "onexit" "$(cat "${TMP}/exit_hook.out" 2>/dev/null)"
fi
rm -f "${TMP}/exit_hook.out"
cat > "${TMP}/.env" <<'EOF'
START_COMMAND=exit 3
ON_EXIT_COMMAND=echo onexit >> exit_hook.out
EOF
srv --set START_WAIT=1 start >/dev/null
assert_eq "start fails when the service exits during startup" "1" "$?"
assert_eq "on_exit hook ran" "1" "$([ -f "${TMP}/exit_hook.out" ] && echo 1 || echo 0)"
case "$(cat "${TMP}/.server.pid.exit" 2>/dev/null)" in
    *"status=3"*) assert_ok "exit status is persisted in the exit state file" ;;
    *) assert_fail "exit status is persisted in the exit state file" "status=3" "$(cat "${TMP}/.server.pid.exit" 2>/dev/null)" ;;
esac
rm -f "${TMP}/.env" "${TMP}/reload.out" "${TMP}/stop_hooks.out" "${TMP}/exit_hook.out"
out=$(srv start --foreground -c "echo fg-ok; exit 7")
assert_eq "foreground start returns the command status" "7" "$?"
case "${out}" in
    *"fg-ok"*) assert_ok "foreground start attaches command output" ;;
    *) assert_fail "foreground start attaches command output" "fg-ok" "${out}" ;;
esac
out=$(srv --set HEALTH_COMMAND='sleep 10' --set HEALTH_TIMEOUT=1 --set START_WAIT=0 start -c "sleep 5")
assert_eq "health check timeout aborts start" "1" "$?"
assert_eq "no service is left after health timeout" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== orphan group / stop options =="
srv start -c "python3 test_server.py" >/dev/null
wait_services 1
wpid=$(pid_of)
kill -KILL "${wpid}" 2>/dev/null
sleep 0.2
out=$(srv status)
assert_eq "status detects an orphaned process group" "0" "$?"
case "${out}" in
    *"process group"*) assert_ok "status reports the orphaned group" ;;
    *) assert_fail "status reports the orphaned group" "process group" "${out}" ;;
esac
srv stop >/dev/null
assert_eq "stop cleans up an orphaned process group" "0" "$?"
assert_eq "no service survives orphan cleanup" "0" "$(services)"

srv start -c "python3 test_server.py --ignore-term" >/dev/null
wait_services 1
srv stop --timeout 1 >/dev/null
assert_eq "stop --timeout escalates to SIGKILL" "0" "$?"
assert_eq "no service survives stop --timeout" "0" "$(services)"
srv start -c "python3 test_server.py" >/dev/null
wait_services 1
srv stop --force >/dev/null
assert_eq "stop --force succeeds" "0" "$?"
assert_eq "no service survives stop --force" "0" "$(services)"

# -----------------------------------------------------------------------------
echo "== install enable / disable =="
mkdir -p "${TMP}/bin" "${TMP}/unit"
cat > "${TMP}/bin/systemctl" <<'EOF'
#!/bin/sh
printf 'systemctl %s\n' "$*" >> "${SYSTEMCTL_LOG}"
exit 0
EOF
chmod +x "${TMP}/bin/systemctl"

out=$(inst --system --unit-dir "${TMP}/unit" enable)
assert_eq "install enable succeeds" "0" "$?"
assert_eq "unit file is installed" "1" "$([ -f "${TMP}/unit/server.service" ] && echo 1 || echo 0)"
if grep -qF "ExecStart=\"${TMP}/server\" start" "${TMP}/unit/server.service" 2>/dev/null; then
    assert_ok "unit ExecStart runs server start"
else
    assert_fail "unit ExecStart runs server start" "ExecStart=\"${TMP}/server\" start" "$(cat "${TMP}/unit/server.service" 2>/dev/null)"
fi
if grep -qF "PIDFile=${TMP}/server.pid" "${TMP}/unit/server.service" 2>/dev/null; then
    assert_ok "unit PIDFile matches the resolved PID file"
else
    assert_fail "unit PIDFile matches the resolved PID file" "PIDFile=${TMP}/server.pid" "missing"
fi
if grep -qF "systemctl enable server.service" "${TMP}/systemctl.log" 2>/dev/null; then
    assert_ok "enable calls systemctl enable"
else
    assert_fail "enable calls systemctl enable" "systemctl enable server.service" "$(cat "${TMP}/systemctl.log" 2>/dev/null)"
fi
if grep -qE '@[A-Z_]+@' "${TMP}/unit/server.service" 2>/dev/null; then
    assert_fail "all unit template placeholders are rendered" "no @NAME@ placeholders" "$(grep -E '@[A-Z_]+@' "${TMP}/unit/server.service")"
else
    assert_ok "all unit template placeholders are rendered"
fi
if grep -qE '^Timeout(Start|Stop)Sec=[0-9]+$' "${TMP}/unit/server.service" 2>/dev/null; then
    assert_ok "unit timeouts are rendered as numbers"
else
    assert_fail "unit timeouts are rendered as numbers" "numeric timeouts" "$(grep -E '^Timeout' "${TMP}/unit/server.service" 2>/dev/null)"
fi

out=$(inst --system --unit-dir "${TMP}/unit" disable)
assert_eq "install disable succeeds" "0" "$?"
assert_eq "unit file is removed" "0" "$([ -f "${TMP}/unit/server.service" ] && echo 1 || echo 0)"
if grep -qF "systemctl disable server.service" "${TMP}/systemctl.log" 2>/dev/null; then
    assert_ok "disable calls systemctl disable"
else
    assert_fail "disable calls systemctl disable" "systemctl disable server.service" "$(cat "${TMP}/systemctl.log" 2>/dev/null)"
fi
out=$(inst --system --unit-dir "${TMP}/unit" disable)
assert_eq "disable is idempotent" "0" "$?"

mkdir -p "${TMP}/unit2"
out=$(inst --system --unit-dir "${TMP}/unit2" --unit-name demo enable)
assert_eq "install --unit-name succeeds" "0" "$?"
assert_eq "custom unit file is installed" "1" "$([ -f "${TMP}/unit2/demo.service" ] && echo 1 || echo 0)"
inst --system --unit-dir "${TMP}/unit2" --unit-name demo disable >/dev/null
assert_eq "custom unit file is removed" "0" "$([ -f "${TMP}/unit2/demo.service" ] && echo 1 || echo 0)"
out=$(inst --version)
case "${out}" in
    *"installer"*) assert_ok "install --version prints a version" ;;
    *) assert_fail "install --version prints a version" "installer" "${out}" ;;
esac

# -----------------------------------------------------------------------------
echo
if [ "${FAIL}" -eq 0 ]; then
    echo "passed: ${PASS}, failed: 0"
    exit 0
fi
echo "passed: ${PASS}, failed: ${FAIL}"
exit 1
