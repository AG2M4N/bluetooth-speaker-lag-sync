#!/usr/bin/env bash
# End-to-end test of the Linux version on a real (headless) PipeWire server.
#
# There's no hardware in CI, so we build a tiny virtual "room":
#   spk_fast, spk_slow  - two virtual speakers
#   room                - what a microphone in the room would hear
# spk_slow reaches the room 180 ms later than spk_fast (a pretend Bluetooth lag).
# Auto-match must discover that and delay spk_fast by ~180 ms, after which a
# chirp must arrive from both speakers at the same moment.
#
# Run inside a D-Bus session:  dbus-run-session -- linux/tests/integration_test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
APP=(python3 "$HERE/../bluetooth_lag_sync.py")
WORK=$(mktemp -d)
export XDG_RUNTIME_DIR="$WORK/run"
export XDG_CONFIG_HOME="$WORK/config"
mkdir -p "$XDG_RUNTIME_DIR" && chmod 700 "$XDG_RUNTIME_DIR"
CFG="$WORK/config.json"
LAG_S=0.180

cleanup() {
    local rc=$?
    jobs -p | xargs -r kill 2>/dev/null || true
    if [ $rc -ne 0 ]; then
        echo "---- logs ----"
        tail -n 40 "$WORK"/*.log 2>/dev/null || true
    fi
}
trap cleanup EXIT

step() { echo; echo "==> $*"; }

step "Starting PipeWire"
pipewire        > "$WORK/pipewire.log" 2>&1 &
sleep 1
wireplumber     > "$WORK/wireplumber.log" 2>&1 &
sleep 1
pipewire-pulse  > "$WORK/pipewire-pulse.log" 2>&1 &
for _ in $(seq 40); do pactl info > /dev/null 2>&1 && break; sleep 0.25; done
pactl info | grep -E "Server (Name|Version)"

step "Building the virtual room"
for s in spk_fast spk_slow room; do
    pactl load-module module-null-sink "sink_name=$s" "sink_properties=device.description=$s" > /dev/null
done
pactl set-default-sink spk_fast
PROPS_C='{ stream.capture.sink=true node.dont-reconnect=true }'
PROPS_P='{ node.dont-reconnect=true }'
pw-loopback -n room-fast -C spk_fast --capture-props "$PROPS_C" -P room --playback-props "$PROPS_P" \
    > "$WORK/room-fast.log" 2>&1 &
pw-loopback -n room-slow -C spk_slow --capture-props "$PROPS_C" -P room --playback-props "$PROPS_P" -d "$LAG_S" \
    > "$WORK/room-slow.log" 2>&1 &
sleep 2
"${APP[@]}" --list

step "Without sync: the two speakers should be ~180 ms apart"
"${APP[@]}" --config "$CFG" --headless --speakers spk_fast,spk_slow --delay spk_fast=0 --delay spk_slow=0 \
    > "$WORK/headless0.log" 2>&1 &
HL=$!
sleep 2.5
BEFORE=$("${APP[@]}" --measure --mic room.monitor)
kill -INT $HL; wait $HL || true
echo "measured: $BEFORE"
python3 - "$BEFORE" <<'EOF'
import json, sys
r = json.loads(sys.argv[1])
assert r["heard"], "chirp not heard at all"
assert r["gap_ms"] is not None and abs(r["gap_ms"] - 180) <= 15, f"expected ~180 ms apart, got {r['gap_ms']}"
EOF

step "Auto-match"
rm -f "$CFG"
"${APP[@]}" --config "$CFG" --match --speakers spk_fast,spk_slow --mic room.monitor
python3 - "$CFG" <<'EOF'
import json, sys
s = json.load(open(sys.argv[1]))["speakers"]
fast, slow = s["spk_fast"]["delay_ms"], s["spk_slow"]["delay_ms"]
print(f"delays: spk_fast={fast} ms, spk_slow={slow} ms")
assert abs(fast - 180) <= 15 and slow == 0, "auto-match picked the wrong delays"
EOF

step "Cleanup after auto-match"
if pactl list short sinks | grep -q bt_lag_sync; then echo "virtual sink left behind"; exit 1; fi
[ "$(pactl get-default-sink)" = spk_fast ] || { echo "default speaker not restored"; exit 1; }

step "With sync: both speakers should now arrive together"
"${APP[@]}" --config "$CFG" --headless > "$WORK/headless1.log" 2>&1 &
HL=$!
sleep 2.5
[ "$(pactl get-default-sink)" = bt_lag_sync ] || { echo "virtual sink is not the default output"; exit 1; }
AFTER=$("${APP[@]}" --measure --mic room.monitor)
kill -INT $HL; wait $HL || true
echo "measured: $AFTER"
python3 - "$AFTER" <<'EOF'
import json, sys
r = json.loads(sys.argv[1])
assert r["heard"], "chirp not heard at all"
assert r["gap_ms"] is None, f"speakers still {r['gap_ms']} ms apart"
EOF

step "Cleanup after headless run"
if pactl list short sinks | grep -q bt_lag_sync; then echo "virtual sink left behind"; exit 1; fi
if pgrep -f "bluetooth-lag-sync-" > /dev/null; then echo "loopbacks left running"; exit 1; fi
[ "$(pactl get-default-sink)" = spk_fast ] || { echo "default speaker not restored"; exit 1; }

echo
echo "INTEGRATION TEST PASSED"
