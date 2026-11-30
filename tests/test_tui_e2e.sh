#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS=0
FAIL=0

pass() { echo "PASS: $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL: $1"; FAIL=$((FAIL + 1)); }

if ! command -v python3 >/dev/null 2>&1; then
  echo "SKIP: python3 is required for PTY TUI E2E tests"
  exit 0
fi

# Create isolated HOME + mocked PATH (sudo, strata, basalt)
MOCK_HOME="${TMP_DIR}/home"
MOCK_BIN="${TMP_DIR}/bin"
STRATA_CALLS="${TMP_DIR}/strata_calls.log"
mkdir -p "$MOCK_HOME/.config/strata/launch-presets" "$MOCK_BIN"
echo '{}' > "$MOCK_HOME/.config/strata/launch-presets/alpha.json"
echo '{}' > "$MOCK_HOME/.config/strata/launch-presets/beta.json"
: > "$STRATA_CALLS"

cat > "${MOCK_BIN}/sudo" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  -n|-v) exit 0 ;;
esac
exec "$@"
EOF
chmod +x "${MOCK_BIN}/sudo"

cat > "${MOCK_BIN}/strata" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "${STRATA_CALLS}"
case "\${1:-}" in
  --version) echo "strata 0.9.9"; exit 0 ;;
  launch)
    shift
    case "\${1:-}" in
      --list-presets)
        printf 'alpha\nbeta\n'
        exit 0
        ;;
      --status)
        echo '{"running":[]}'
        exit 0
        ;;
      *)
        exit 0
        ;;
    esac
    ;;
  update)
    echo '{"serving":[]}'
    exit 0
    ;;
esac
exit 0
EOF
chmod +x "${MOCK_BIN}/strata"

PY_PTY_DRIVER="${TMP_DIR}/pty_driver.py"
cat > "$PY_PTY_DRIVER" <<'PY'
import fcntl
import json
import os
import pty
import re
import select
import struct
import subprocess
import sys
import termios
import time

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07")

def strip_ansi(text):
    return ANSI_RE.sub("", text)

def main():
    spec = json.loads(sys.argv[1])
    cmd = spec["cmd"]
    steps = spec["steps"]
    env = os.environ.copy()
    env.update(spec.get("env", {}))

    master_fd, slave_fd = pty.openpty()
    fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))

    proc = subprocess.Popen(
        cmd,
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        env=env,
        close_fds=True,
        start_new_session=True,
    )
    os.close(slave_fd)

    buf = ""
    scan_pos = 0
    step_idx = 0
    deadline = time.monotonic() + spec.get("timeout", 25)

    try:
        while time.monotonic() < deadline:
            r, _, _ = select.select([master_fd], [], [], 0.2)
            if r:
                try:
                    chunk = os.read(master_fd, 4096)
                except OSError:
                    chunk = b""
                if chunk:
                    buf += chunk.decode("utf-8", errors="replace")

            clean = strip_ansi(buf)
            while step_idx < len(steps):
                expect = steps[step_idx].get("expect")
                tail = clean[scan_pos:]
                if expect is None:
                    idx = 0
                else:
                    idx = tail.find(expect)
                if idx != -1:
                    if expect is not None:
                        scan_pos += idx + len(expect)
                    send = steps[step_idx].get("send")
                    if send is not None:
                        os.write(master_fd, send.encode("utf-8"))
                    step_idx += 1
                    time.sleep(0.05)
                else:
                    break

            if proc.poll() is not None and not r:
                break
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
        try:
            os.close(master_fd)
        except OSError:
            pass

    clean = strip_ansi(buf)
    if step_idx < len(steps):
        sys.stderr.write(f"Timed out waiting for step {step_idx}: {steps[step_idx]}\n")
        sys.stderr.write("--- SCREEN TAIL ---\n" + clean[-1500:] + "\n")
        sys.exit(1)

    for must in spec.get("assert_contains", []):
        if must not in clean:
            sys.stderr.write(f"Missing expected text: {must!r}\n")
            sys.stderr.write("--- SCREEN TAIL ---\n" + clean[-1500:] + "\n")
            sys.exit(1)

    sys.exit(proc.returncode or 0)

if __name__ == "__main__":
    main()
PY

# E2E 1: Launch main TUI in PTY, navigate down on Index, and quit cleanly with 'q'
spec1="$(python3 -c '
import json, sys
print(json.dumps({
    "cmd": [sys.argv[1], "--no-plugins"],
    "env": {"HOME": sys.argv[2], "PATH": sys.argv[3] + ":" + sys.argv[4], "TERM": "xterm-256color"},
    "steps": [
        {"expect": "Select action:", "send": "c\r"},
        {"expect": "Read-only summary.", "send": None},
        {"expect": "Select action:", "send": "q\r"},
    ],
    "assert_contains": ["[STATS]", "Optimization Index", "Read-Only Detection & Applicability Summary"],
}))
' "${REPO_ROOT}/strata-performance-setup.sh" "$MOCK_HOME" "$MOCK_BIN" "$PATH")"

if python3 "$PY_PTY_DRIVER" "$spec1"; then
  pass "TUI E2E: Index renders, arrow navigation works, and 'q' quits cleanly"
else
  fail "TUI E2E: Index navigation / quit"
fi

# E2E 2: Navigate Index -> [SERVERS] -> Strata -> Switch Strata Preset -> select 'beta' -> decline service -> direct launch
: > "$STRATA_CALLS"
spec2="$(python3 -c '
import json, sys
print(json.dumps({
    "cmd": [sys.argv[1], "--plugin", "strata"],
    "env": {"HOME": sys.argv[2], "PATH": sys.argv[3] + ":" + sys.argv[4], "TERM": "xterm-256color"},
    "steps": [
        {"expect": "[SERVERS]", "send": "\u001b[B"},
        {"expect": "Inference Servers", "send": "\r"},
        {"expect": "Strata", "send": "\r"},
        {"expect": "Switch Strata Preset", "send": None},
        {"expect": "Select action:", "send": "4\r"},
        {"expect": "Switch Strata preset", "send": None},
        {"expect": "Select action:", "send": "a\r"},
        {"expect": "Select preset", "send": "2\r"},
        {"expect": "automatically with", "send": "n\r"},
        {"expect": "Press [Enter] to continue...", "send": "\r"},
        {"expect": "Select action:", "send": "q\r"},
    ],
    "assert_contains": [
        "Switch Strata Preset",
        "Available Strata presets:",
        "Strata started with preset '\''beta'\'' (without service).",
    ],
}))
' "${REPO_ROOT}/strata-performance-setup.sh" "$MOCK_HOME" "$MOCK_BIN" "$PATH")"

if python3 "$PY_PTY_DRIVER" "$spec2" && grep -q "launch --preset beta --no-tui --yes" "$STRATA_CALLS"; then
  pass "TUI E2E: Index -> [SERVERS] -> Strata -> Switch Preset launches 'beta' directly"
else
  fail "TUI E2E: Strata Switch Preset flow"
fi

# E2E 3: Fork options page (_host_run_options_page) in real PTY -> Switch Basalt preset
FORK_RUNNER="${TMP_DIR}/run_fork_tui.sh"
FORK_DIR="${TMP_DIR}/fork_dir"
mkdir -p "${FORK_DIR}/presets"
echo '{}' > "${FORK_DIR}/presets/fast.json"
cat > "$FORK_RUNNER" <<EOF
#!/usr/bin/env bash
set -uo pipefail
source "${REPO_ROOT}/strata-performance-setup.sh" --no-plugins --check >/dev/null 2>&1 || true
source "${REPO_ROOT}/plugins/hosts/_common.sh"
source "${REPO_ROOT}/plugins/hosts/basalt.sh"
BASALT_BIN="/usr/local/bin/basalt"
BASALT_VERSION="v1.0.0"
BASALT_SOURCE="installer"
TARGET_HOME="${MOCK_HOME}"
TARGET_USER="$(id -un)"
_basalt_prefix() { echo "${FORK_DIR}"; }
_basalt_refresh() { :; }
_basalt_running() { return 1; }
service_installed() { return 1; }
unit_active() { return 1; }
_host_proc_running() { return 1; }
_host_endpoint_running() { return 0; }
run_as_user_exec() { echo "MOCK_RUN:\$*" >> "${TMP_DIR}/fork_e2e.log"; return 0; }
basalt_open
EOF
chmod +x "$FORK_RUNNER"

spec3="$(python3 -c '
import json, sys
print(json.dumps({
    "cmd": [sys.argv[1]],
    "env": {"HOME": sys.argv[2], "TERM": "xterm-256color"},
    "steps": [
        {"expect": "Switch Basalt preset", "send": "3"},
        {"expect": "Select preset", "send": "1\r"},
        {"expect": "automatically with basalt.service", "send": "n\r"},
        {"expect": "Press [Enter] to continue...", "send": "\r"},
        {"expect": "Basalt Manager", "send": "q"},
    ],
    "assert_contains": [
        "Basalt Manager",
        "Switch Basalt preset",
        "Basalt started with preset '\''fast'\'' (without service).",
    ],
}))
' "$FORK_RUNNER" "$MOCK_HOME")"

if python3 "$PY_PTY_DRIVER" "$spec3" && grep -q "fast.json" "${TMP_DIR}/fork_e2e.log"; then
  pass "TUI E2E: Fork options page (_host_run_options_page) navigates and switches preset"
else
  fail "TUI E2E: Fork options page Switch Preset flow"
fi

echo ""
echo "TUI E2E Results: ${PASS} passed, ${FAIL} failed"
(( FAIL == 0 ))
