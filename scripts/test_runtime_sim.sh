#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# =============================================================================
#  Boots the simulator build of DeepSeek Agent and checks the embedded iSH
#  Alpine runtime through its local bridge (127.0.0.1:8765).
#
#  Usage: bash scripts/test_runtime_sim.sh <path-to-simulator-.app>
#
#  It runs these commands in the guest shell:
#    uname -a
#    git --version
#    node -v && npm -v
#    python3 --version && pip --version
#    pip install six  (pure-Python test package)
# =============================================================================
set -euo pipefail

APP="${1:?usage: test_runtime_sim.sh <DeepSeekAgent.app>}"
BUNDLE_ID="${BUNDLE_ID:-com.deepseekagent.app}"
HEALTH_URL="http://127.0.0.1:8765/health"
RUN_URL="http://127.0.0.1:8765/run"

if [[ ! -d "$APP" ]]; then
    echo "error: app bundle not found: $APP" >&2
    exit 1
fi

UDID="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
data = json.load(sys.stdin)["devices"]
items = []
for runtime, devices in data.items():
    if "iOS" not in runtime:
        continue
    for dev in devices:
        if dev.get("isAvailable") and "iPhone" in dev.get("name", ""):
            items.append((runtime, dev))
if not items:
    raise SystemExit("no available iPhone simulator")
items.sort(key=lambda item: (item[1].get("state") == "Booted", item[0]), reverse=True)
print(items[0][1]["udid"])
')"
echo "Simulator UDID: $UDID"

xcrun simctl boot "$UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$UDID" -b
xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1 || true
xcrun simctl install "$UDID" "$APP"
echo "Launching $BUNDLE_ID on simulator…"
xcrun simctl launch "$UDID" "$BUNDLE_ID"

dump_logs() {
    echo "---- embedded Linux console lines ----"
    xcrun simctl spawn "$UDID" log show --last 15m --style compact \
        --predicate 'process == "DeepSeekAgent"' 2>/dev/null | grep -F '[linux]' | tail -n 100 || true
    echo "---- recent DeepSeekAgent simulator logs ----"
    xcrun simctl spawn "$UDID" log show --last 15m --style compact \
        --predicate 'process == "DeepSeekAgent"' 2>/dev/null | tail -n 40 || true
}

ready=0
for i in $(seq 1 240); do
    if curl -fsS --max-time 2 "$HEALTH_URL" -o /tmp/sim-health.json 2>/dev/null; then
        ready=1
        break
    fi
    if (( i % 30 == 0 )); then
        echo "Still waiting for the embedded Linux bridge… (${i} polls, $((i * 2)) s)"
        xcrun simctl spawn "$UDID" log show --last 20s --style compact \
            --predicate 'process == "DeepSeekAgent"' 2>/dev/null | grep -F '[linux]' | tail -n 5 || true
    fi
    sleep 2
done

if [[ "$ready" != "1" ]]; then
    echo "error: embedded Linux bridge did not answer at $HEALTH_URL" >&2
    dump_logs
    exit 1
fi

echo "Health response:"
cat /tmp/sim-health.json
echo

set +e
python3 - "$RUN_URL" <<'PY'
import json
import re
import sys
import urllib.error
import urllib.request

url = sys.argv[1]
checks = [
    ("uname -a", 30, ["Linux"]),
    ("git --version", 30, ["git version"]),
    ("node -v", 60, ["v"]),
    ("node -e \"const f = async (x) => { await x }; console.log('async-ok')\"", 15, ["async-ok"]),
    ("node -e \"console.log('A'); require('/usr/lib/node_modules/npm/lib/cli.js'); console.log('B')\" >/tmp/npmreq 2>&1", 12, ["x"]),
    ("echo ---npmreq; cat /tmp/npmreq; echo ---end", 10, ["---end"]),
    ("node -e \"console.log('C'); require('/usr/lib/node_modules/npm/lib/npm.js'); console.log('D')\" >/tmp/npmreq2 2>&1", 15, ["x"]),
    ("echo ---npmreq2; cat /tmp/npmreq2; echo ---end", 10, ["---end"]),
    ("env NODE_DEBUG=module NPM_CONFIG_UPDATE_NOTIFIER=false NPM_CONFIG_OFFLINE=true NPM_CONFIG_LOGLEVEL=silly npm --version >/tmp/npmdbg 2>&1", 15, ["x"]),
    ("echo ---npmdbg; wc -c /tmp/npmdbg; tail -60 /tmp/npmdbg; echo ---end", 10, ["---end"]),
    ("npm -v", 30, ["."]),
    ("python3 --version", 30, ["Python 3"]),
    ("pip --version", 60, ["pip "]),
    ("pip install --quiet --no-cache-dir six && python3 -c \"import six; print('six', six.__version__)\"", 180, ["six "]),
]
all_output = []
failed = False
for command, timeout_s, needles in checks:
    print(f"---- guest command: {command} (timeout {timeout_s}s) ----", flush=True)
    body = json.dumps({"cmd": "linux", "arg": command, "timeout": timeout_s}).encode("utf-8")
    request = urllib.request.Request(
        url, data=body,
        headers={"Content-Type": "application/json", "X-ZS-Agent": "1"},
    )
    try:
        output = urllib.request.urlopen(request, timeout=timeout_s + 20).read().decode("utf-8", "replace")
    except Exception as error:  # noqa: BLE001
        print(f"error: guest command request failed: {error}", flush=True)
        failed = True
        break
    print(output, flush=True)
    all_output.append(command + "\n" + output)
    match = re.search(r"\[EXIT_CODE\]\s*\n?(\d+)", output)
    if not match or match.group(1) != "0":
        print("error: guest command exit code is not 0", flush=True)
        failed = True
        continue
    for needle in needles:
        if needle not in output:
            print(f"error: output is missing {needle!r}", flush=True)
            failed = True
open("/tmp/sim-runtime-test.txt", "w", encoding="utf-8").write("\n".join(all_output))
if failed:
    sys.exit(1)
print("Embedded runtime checks passed.")
PY
status=$?
set -e

if [[ "$status" != "0" ]]; then
    dump_logs
    exit "$status"
fi
