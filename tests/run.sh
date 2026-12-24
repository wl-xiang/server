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
    (cd "${TMP}" && env -u LOG_DIR START_WAIT="${START_WAIT:-0}" ${SERVER_SHELL} ./server "$@" 2>&1)
}

inst() {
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

# -----------------------------------------------------------------------------
echo
if [ "${FAIL}" -eq 0 ]; then
    echo "passed: ${PASS}, failed: 0"
    exit 0
fi
echo "passed: ${PASS}, failed: ${FAIL}"
exit 1
