#!/bin/bash
# Android leasing tests: a fake `emulator` and `adb` stand in for the SDK (tests/fakes), so no emulator boots.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SIM_POOL="$(cd "$SCRIPT_DIR/.." && pwd)/scripts/sim-pool"
export SIM_POOL_NO_WATCH=1  # acquire starts an idle watcher by itself; tests that are not about it must not leave one behind
export SIM_POOL_IGNORE_UNADDRESSED=1

TESTS_PASSED=0
TESTS_FAILED=0
pass() { TESTS_PASSED=$((TESTS_PASSED + 1)); echo "PASS: $1"; }
fail() { TESTS_FAILED=$((TESTS_FAILED + 1)); echo "FAIL: $1" >&2; }

# setup_pool [max_concurrent] [boot_timeout]: empty iOS whitelist, two AVDs, fake SDK tools.
setup_pool() {
    AGENT_SIM_POOL_HOME="$(mktemp -d)"
    FAKE_ANDROID_DIR="$(mktemp -d)"
    ANDROID_AVD_HOME="$(mktemp -d)"
    export AGENT_SIM_POOL_HOME FAKE_ANDROID_DIR ANDROID_AVD_HOME
    export SIM_POOL_ADB="$SCRIPT_DIR/fakes/fake-adb"
    export SIM_POOL_EMULATOR="$SCRIPT_DIR/fakes/fake-emulator"
    unset FAKE_BOOT_DELAY FAKE_EXTERNAL FAKE_EXTERNAL_AVD
    mkdir -p "$AGENT_SIM_POOL_HOME/leases"
    : > "$AGENT_SIM_POOL_HOME/pool.lock"
    python3 - "$AGENT_SIM_POOL_HOME" "${1:-4}" "${2:-10}" <<'PY'
import json, sys
from pathlib import Path
home, max_concurrent, boot_timeout = Path(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3])
config = {
    "devices": [],
    "defaults": {"timeout_seconds": 6, "ttl_seconds": 900, "poll_seconds": 1, "prefer": "shutdown"},
    "ephemeral": {"enabled": False, "clones_only": False},
    "android": {
        "avds": ["avd_a", "avd_b"],
        "base_port": 15000,
        "max_port": 15040,
        "max_concurrent": max_concurrent,
        "boot_timeout": boot_timeout,
    },
}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
}

# make_avds: avd_a and avd_b as real AVD folders (ini + .avd with a disk image, a lock and a stale hardware-qemu.ini).
make_avds() {
    for a in avd_a avd_b; do
        mkdir -p "$ANDROID_AVD_HOME/$a.avd/snapshots"
        printf 'avd.ini.encoding=UTF-8\npath=%s\npath.rel=avd/%s.avd\ntarget=android-34\n' "$ANDROID_AVD_HOME/$a.avd" "$a" > "$ANDROID_AVD_HOME/$a.ini"
        printf 'AvdId=%s\navd.ini.displayname=%s\nhw.lcd.width=1080\n' "$a" "$a" > "$ANDROID_AVD_HOME/$a.avd/config.ini"
        echo "disk-of-$a" > "$ANDROID_AVD_HOME/$a.avd/userdata-qemu.img"
        echo stale > "$ANDROID_AVD_HOME/$a.avd/hardware-qemu.ini"
        echo 1 > "$ANDROID_AVD_HOME/$a.avd/multiinstance.lock"
    done
}
clone_names() { ls "$ANDROID_AVD_HOME" | grep '^simpool-' || true; }

teardown_pool() {
    stop_watcher 2>/dev/null
    # kill any fake emulators still up, then remove state
    for pidfile in "$FAKE_ANDROID_DIR"/*.pid; do
        [ -f "$pidfile" ] && kill "$(cat "$pidfile")" 2>/dev/null
    done
    rm -rf "$AGENT_SIM_POOL_HOME" "$FAKE_ANDROID_DIR" "$ANDROID_AVD_HOME"
}

acquire() { "$SIM_POOL" acquire --platform android --holder-pid $$ --owner "$1" --session "$1" "${@:2}"; }
field() { echo "$1" | grep "^$2=" | head -1 | cut -d= -f2-; }
serial_up() { [ -f "$FAKE_ANDROID_DIR/$1.up" ]; }
wait_gone() { for _ in $(seq 1 50); do serial_up "$1" || return 0; sleep 0.1; done; return 1; }

test_acquire_boots_and_leases() {
    setup_pool
    out=$(acquire t1 --avd avd_a 2>&1) || { fail "android acquire failed: $out"; teardown_pool; return; }
    serial=$(field "$out" UDID)
    args=$(cat "$FAKE_ANDROID_DIR/$serial.args" 2>/dev/null)
    if [ "$(field "$out" PLATFORM)" = android ] && [[ "$serial" =~ ^emulator-150[0-9][0-9]$ ]] \
        && [ "$(field "$out" SIMULATOR_NAME)" = avd_a ] && [ -n "$(field "$out" LEASE_ID)" ] \
        && [[ "$args" == *"-avd avd_a"* && "$args" == *"-read-only"* && "$args" == *"-port ${serial#emulator-}"* \
              && "$args" == *"-no-snapshot-save"* && "$args" == *"-no-window"* ]] \
        && [ -f "$AGENT_SIM_POOL_HOME/leases/$serial.json" ]; then
        pass "android acquire boots a read-only headless emulator and records the lease"
    else
        fail "android acquire output/args wrong: out=$out args=$args"
    fi
    teardown_pool
}

test_parallel_acquire_distinct() {
    setup_pool
    acquire p1 --avd avd_a > "$FAKE_ANDROID_DIR/o1" 2>&1 &
    acquire p2 --avd avd_b > "$FAKE_ANDROID_DIR/o2" 2>&1 &
    wait
    s1=$(field "$(cat "$FAKE_ANDROID_DIR/o1")" UDID)
    s2=$(field "$(cat "$FAKE_ANDROID_DIR/o2")" UDID)
    if [ -n "$s1" ] && [ -n "$s2" ] && [ "$s1" != "$s2" ] && serial_up "$s1" && serial_up "$s2"; then
        pass "two parallel android acquires (two AVDs) get two different booted emulators"
    else
        fail "parallel android acquire collided: s1=$s1 s2=$s2"
    fi
    teardown_pool
}

test_release_kills_emulator() {
    setup_pool
    out=$(acquire r1 --avd avd_a 2>&1); serial=$(field "$out" UDID); lease=$(field "$out" LEASE_ID)
    serial_up "$serial" || { fail "release: emulator was not up before release ($out)"; teardown_pool; return; }
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    if [ -n "$serial" ] && [ -n "$lease" ] && wait_gone "$serial" && [ ! -f "$AGENT_SIM_POOL_HOME/leases/$serial.json" ]; then
        pass "release stops the android emulator and drops the lease"
    else
        fail "release left emulator or lease behind ($serial)"
    fi
    teardown_pool
}

test_busy_exit_2() {
    setup_pool 1
    out=$(acquire b1 --avd avd_a 2>&1); lease=$(field "$out" LEASE_ID)
    acquire b2 --timeout 2 2>"$FAKE_ANDROID_DIR/busy.err" >/dev/null
    code=$?
    if [ "$code" -eq 2 ] && grep -q SIM_POOL_BUSY "$FAKE_ANDROID_DIR/busy.err" && [ "$(ls "$FAKE_ANDROID_DIR"/*.up | wc -l)" -eq 1 ]; then
        pass "android pool full: exit 2 SIM_POOL_BUSY, no extra emulator started"
    else
        fail "android busy handling wrong (exit $code)"
    fi
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    teardown_pool
}

test_dead_pid_gc_kills_emulator() {
    setup_pool
    sleep 0.2 & holder=$!
    out=$("$SIM_POOL" acquire --platform android --holder-pid "$holder" --owner d1 --session d1 --avd avd_a 2>&1)
    serial=$(field "$out" UDID)
    wait "$holder" 2>/dev/null
    serial_up "$serial" || { fail "gc: emulator was not up before gc ($out)"; teardown_pool; return; }
    "$SIM_POOL" gc >/dev/null 2>&1
    if wait_gone "$serial" && [ ! -f "$AGENT_SIM_POOL_HOME/leases/$serial.json" ]; then
        pass "gc reclaims a dead holder's android lease and stops its emulator"
    else
        fail "gc left a dead holder's emulator/lease ($serial)"
    fi
    teardown_pool
}

test_boot_timeout_cleans_up() {
    setup_pool 4 2
    export FAKE_BOOT_DELAY=60
    out=$(acquire to1 --avd avd_a 2>&1); code=$?
    if [ "$code" -eq 1 ] && [ -z "$(ls "$AGENT_SIM_POOL_HOME/leases")" ] && wait_gone emulator-15000; then
        pass "boot timeout: exit 1, lease dropped, emulator stopped, port free again"
    else
        fail "boot timeout left state behind (exit $code, out=$out, leases=$(ls "$AGENT_SIM_POOL_HOME/leases"))"
    fi
    teardown_pool
}

test_skips_ports_in_use() {
    setup_pool
    export FAKE_EXTERNAL=emulator-15000
    out=$(acquire e1 --avd avd_a 2>&1); serial=$(field "$out" UDID)
    if [ "$serial" = emulator-15002 ]; then
        pass "an emulator the pool did not start keeps its port and is never leased"
    else
        fail "picked $serial while emulator-15000 was already running ($out)"
    fi
    teardown_pool
}

test_emulator_gets_its_own_sdk_root() {
    setup_pool
    # a stale ANDROID_SDK_ROOT (e.g. a command-line-tools install without system images) must not win
    sdk="$(mktemp -d)"; mkdir -p "$sdk/emulator"; cp "$SCRIPT_DIR/fakes/fake-emulator" "$sdk/emulator/emulator"
    out=$(ANDROID_SDK_ROOT=/nonexistent/stale SIM_POOL_EMULATOR="$sdk/emulator/emulator" acquire sdk1 --avd avd_a 2>&1)
    serial=$(field "$out" UDID)
    seen=$(cat "$FAKE_ANDROID_DIR/$serial.env" 2>/dev/null)
    if [ -n "$serial" ] && [ "$seen" = "$sdk" ]; then
        pass "emulator is started with the SDK root it lives in, not a stale ANDROID_SDK_ROOT"
    else
        fail "emulator saw ANDROID_SDK_ROOT='$seen', expected '$sdk' ($out)"
    fi
    rm -rf "$sdk"; teardown_pool
}

test_avd_open_elsewhere_is_not_started() {
    setup_pool; make_avds
    # a writable emulator started outside the pool locks its AVD: a second instance only works if all are -read-only
    export FAKE_EXTERNAL=emulator-15000 FAKE_EXTERNAL_AVD=avd_a
    out=$(acquire w1 --avd avd_a 2>&1); code=$?
    started=$(ls "$FAKE_ANDROID_DIR"/*.up 2>/dev/null | wc -l | tr -d ' ')
    other=$(acquire w2 2>&1)
    if [ "$code" -eq 1 ] && [[ "$out" == *AVD_IN_USE* ]] && [ "$started" = 0 ] && [ "$(field "$other" SIMULATOR_NAME)" = avd_b ] \
        && [ -z "$(clone_names)" ]; then
        pass "an AVD held by an outside emulator is refused by name and skipped when choosing"
    else
        fail "AVD held outside the pool was not handled: code=$code out=$out other=$other"
    fi
    teardown_pool
}

test_one_lease_per_avd() {
    setup_pool
    # Measured on a real Mac: a second emulator of the same AVD stays `offline` in adb, so an AVD is leased once
    # (with --no-clone; by default a busy AVD is cloned, see the clone tests).
    out=$(acquire o1 --avd avd_a 2>&1); lease=$(field "$out" LEASE_ID)
    acquire o2 --avd avd_a --no-clone --timeout 2 2>"$FAKE_ANDROID_DIR/busy.err" >/dev/null
    code=$?
    if [ -n "$lease" ] && [ "$code" -eq 2 ] && grep -q SIM_POOL_BUSY "$FAKE_ANDROID_DIR/busy.err" \
        && [ "$(ls "$FAKE_ANDROID_DIR"/*.up | wc -l | tr -d ' ')" = 1 ]; then
        pass "an AVD already leased is busy: exit 2 and no second emulator of it is started"
    else
        fail "same AVD was started twice or exit wrong (exit $code)"
    fi
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    teardown_pool
}

test_busy_avd_is_cloned() {
    setup_pool; make_avds
    o1=$(acquire k1 --avd avd_a 2>&1); l1=$(field "$o1" LEASE_ID)
    o2=$(acquire k2 --avd avd_a 2>&1); s2=$(field "$o2" UDID); name=$(field "$o2" SIMULATOR_NAME)
    args=$(cat "$FAKE_ANDROID_DIR/$s2.args" 2>/dev/null); ini=$(cat "$FAKE_ANDROID_DIR/$s2.ini" 2>/dev/null)
    dir="$ANDROID_AVD_HOME/$name.avd"
    if [ -n "$l1" ] && [[ "$name" == simpool-avd_a-* ]] && [ "$s2" != "$(field "$o1" UDID)" ] \
        && [[ "$args" == *"-avd $name"* && "$args" == *"-read-only"* ]] \
        && [ "$(field "$o2" CLONE_OF)" = avd_a ] && [ -z "$(field "$o1" CLONE_OF)" ] \
        && [[ "$ini" == *"path=$dir"* && "$ini" != *"avd_a.avd"* ]] \
        && [ "$(cat "$dir/userdata-qemu.img")" = disk-of-avd_a ] \
        && grep -q "^AvdId=$name$" "$dir/config.ini" && grep -q "^avd.ini.displayname=$name$" "$dir/config.ini" \
        && [ ! -e "$dir/hardware-qemu.ini" ] && [ ! -e "$dir/multiinstance.lock" ] \
        && grep -q "^AvdId=avd_a$" "$ANDROID_AVD_HOME/avd_a.avd/config.ini" && [ -e "$ANDROID_AVD_HOME/avd_a.avd/multiinstance.lock" ]; then
        pass "a leased AVD is cloned on a second acquire: own name, own folder, locks dropped, source untouched"
    else
        fail "busy AVD was not cloned correctly: o2=$o2 args=$args ini=$ini"
    fi
    "$SIM_POOL" release --lease "$l1" >/dev/null 2>&1; "$SIM_POOL" release --lease "$(field "$o2" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_release_deletes_clone() {
    setup_pool; make_avds
    o1=$(acquire d1 --avd avd_a 2>&1); o2=$(acquire d2 --avd avd_a 2>&1)
    name=$(field "$o2" SIMULATOR_NAME); s2=$(field "$o2" UDID)
    [ -d "$ANDROID_AVD_HOME/$name.avd" ] || { fail "release-clone: no clone to delete ($o2)"; teardown_pool; return; }
    "$SIM_POOL" release --lease "$(field "$o2" LEASE_ID)" >/dev/null 2>&1
    if wait_gone "$s2" && [ ! -e "$ANDROID_AVD_HOME/$name.ini" ] && [ ! -e "$ANDROID_AVD_HOME/$name.avd" ] \
        && [ -d "$ANDROID_AVD_HOME/avd_a.avd" ] && [ -f "$ANDROID_AVD_HOME/avd_a.ini" ]; then
        pass "release stops a clone's emulator and deletes the clone, never the source AVD"
    else
        fail "clone or source wrong after release: $(ls "$ANDROID_AVD_HOME")"
    fi
    "$SIM_POOL" release --lease "$(field "$o1" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_gc_deletes_clone() {
    setup_pool; make_avds
    o1=$(acquire g1 --avd avd_a 2>&1)
    sleep 0.2 & holder=$!
    o2=$("$SIM_POOL" acquire --platform android --holder-pid "$holder" --owner g2 --session g2 --avd avd_a 2>&1)
    name=$(field "$o2" SIMULATOR_NAME); s2=$(field "$o2" UDID)
    wait "$holder" 2>/dev/null
    [ -d "$ANDROID_AVD_HOME/$name.avd" ] || { fail "gc-clone: no clone before gc ($o2)"; teardown_pool; return; }
    "$SIM_POOL" gc >/dev/null 2>&1
    if wait_gone "$s2" && [ -z "$(clone_names)" ] && [ -d "$ANDROID_AVD_HOME/avd_a.avd" ]; then
        pass "gc of a dead holder deletes its clone along with the emulator"
    else
        fail "gc left a clone behind: $(clone_names)"
    fi
    "$SIM_POOL" release --lease "$(field "$o1" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_boot_failure_deletes_clone() {
    setup_pool 4 2; make_avds
    o1=$(acquire f1 --avd avd_a 2>&1)
    export FAKE_BOOT_DELAY=60
    acquire f2 --avd avd_a >/dev/null 2>&1; code=$?
    unset FAKE_BOOT_DELAY
    if [ "$code" -eq 1 ] && [ -z "$(clone_names)" ] && [ "$(ls "$AGENT_SIM_POOL_HOME/leases" | wc -l | tr -d ' ')" = 1 ]; then
        pass "a clone whose emulator never boots is deleted with its lease"
    else
        fail "boot failure left clone/lease (exit $code): $(clone_names) $(ls "$AGENT_SIM_POOL_HOME/leases")"
    fi
    "$SIM_POOL" release --lease "$(field "$o1" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_clone_failure_is_reported() {
    setup_pool   # avd_a has no folder on disk, so there is nothing to copy
    o1=$(acquire x1 --avd avd_a 2>&1)
    out=$(acquire x2 --avd avd_a 2>&1); code=$?
    if [ -n "$(field "$o1" LEASE_ID)" ] && [ "$code" -eq 1 ] && [[ "$out" == *AVD_CLONE_FAILED* ]] \
        && [ -z "$(clone_names)" ] && [ "$(ls "$AGENT_SIM_POOL_HOME/leases" | wc -l | tr -d ' ')" = 1 ]; then
        pass "a failed clone exits 1 with AVD_CLONE_FAILED and leaves no lease or folder"
    else
        fail "clone failure handling wrong (exit $code): $out"
    fi
    "$SIM_POOL" release --lease "$(field "$o1" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_no_clone_flag_and_config() {
    setup_pool; make_avds
    o1=$(acquire n1 --avd avd_a 2>&1)
    e1=$(acquire n2 --avd avd_a --no-clone --timeout 2 2>&1 >/dev/null); flag=$?
    python3 - "$AGENT_SIM_POOL_HOME/config.json" <<'PY'
import json, sys
p = sys.argv[1]; c = json.load(open(p)); c["android"]["clone_on_busy"] = False; json.dump(c, open(p, "w"))
PY
    e2=$(acquire n3 --avd avd_a --timeout 2 2>&1 >/dev/null); cfg=$?
    if [ "$flag" -eq 2 ] && [ "$cfg" -eq 2 ] && [[ "$e1" == *SIM_POOL_BUSY* && "$e2" == *SIM_POOL_BUSY* ]] && [ -z "$(clone_names)" ]; then
        pass "--no-clone and android.clone_on_busy=false keep a busy AVD busy (exit 2, no clone)"
    else
        fail "clone opt-out ignored (flag=$flag cfg=$cfg clones=$(clone_names))"
    fi
    "$SIM_POOL" release --lease "$(field "$o1" LEASE_ID)" >/dev/null 2>&1
    teardown_pool
}

test_clone_when_all_avds_busy_without_avd() {
    setup_pool; make_avds
    o1=$(acquire w1 2>&1); o2=$(acquire w2 2>&1); o3=$(acquire w3 2>&1)
    if [ "$(field "$o1" SIMULATOR_NAME)" = avd_a ] && [ "$(field "$o2" SIMULATOR_NAME)" = avd_b ] \
        && [[ "$(field "$o3" SIMULATOR_NAME)" == simpool-avd_* ]]; then
        pass "without --avd, real AVDs are used first and a clone only when all are leased"
    else
        fail "avd/clone order wrong: $(field "$o1" SIMULATOR_NAME) $(field "$o2" SIMULATOR_NAME) $(field "$o3" SIMULATOR_NAME)"
    fi
    for o in "$o1" "$o2" "$o3"; do "$SIM_POOL" release --lease "$(field "$o" LEASE_ID)" >/dev/null 2>&1; done
    teardown_pool
}

test_parallel_clones_of_one_avd() {
    setup_pool; make_avds
    for i in 1 2 3; do acquire pc$i --avd avd_a > "$FAKE_ANDROID_DIR/o$i" 2>&1 & done
    wait
    s1=$(field "$(cat "$FAKE_ANDROID_DIR/o1")" UDID); s2=$(field "$(cat "$FAKE_ANDROID_DIR/o2")" UDID); s3=$(field "$(cat "$FAKE_ANDROID_DIR/o3")" UDID)
    n=$(for i in 1 2 3; do field "$(cat "$FAKE_ANDROID_DIR/o$i")" SIMULATOR_NAME; done | sort -u | wc -l | tr -d ' ')
    if [ -n "$s1" ] && [ -n "$s2" ] && [ -n "$s3" ] && [ "$(printf '%s\n' "$s1" "$s2" "$s3" | sort -u | wc -l | tr -d ' ')" = 3 ] \
        && [ "$n" = 3 ] && [ "$(clone_names | grep -c '\.avd$')" = 2 ]; then
        pass "three parallel acquires of one AVD: the real AVD plus two distinct clones, three emulators"
    else
        fail "parallel clones collided: $s1 $s2 $s3 names=$n clones=$(clone_names)"
    fi
    teardown_pool
}

test_clones_are_not_avds() {
    setup_pool; make_avds
    o1=$(acquire i1 --avd avd_a 2>&1); o2=$(acquire i2 --avd avd_a 2>&1)
    "$SIM_POOL" init --android --force >/dev/null 2>&1
    avds=$(python3 -c "import json;print(','.join(json.load(open('$AGENT_SIM_POOL_HOME/config.json'))['android']['avds']))")
    acquire i3 --avd "$(field "$o2" SIMULATOR_NAME)" --timeout 2 >/dev/null 2>&1; named=$?
    if [ -n "$(field "$o2" SIMULATOR_NAME)" ] && [ "$avds" = "avd_a,avd_b" ] && [ "$named" -eq 1 ]; then
        pass "pool clones are never listed as AVDs and cannot be requested by name"
    else
        fail "clone leaked into AVD list/choice: avds=$avds named=$named"
    fi
    for o in "$o1" "$o2"; do "$SIM_POOL" release --lease "$(field "$o" LEASE_ID)" >/dev/null 2>&1; done
    teardown_pool
}

test_avds_spread() {
    setup_pool
    o1=$(acquire s1 2>&1); o2=$(acquire s2 2>&1)
    if [ "$(field "$o1" SIMULATOR_NAME)" = avd_a ] && [ "$(field "$o2" SIMULATOR_NAME)" = avd_b ]; then
        pass "without --avd, leases spread across configured AVDs"
    else
        fail "avd choice wrong: $(field "$o1" SIMULATOR_NAME) $(field "$o2" SIMULATOR_NAME)"
    fi
    teardown_pool
}

test_init_android_reads_ini() {
    setup_pool
    : > "$ANDROID_AVD_HOME/medium_phone.ini"; : > "$ANDROID_AVD_HOME/qa_phone.ini"; mkdir "$ANDROID_AVD_HOME/qa_phone.avd"
    "$SIM_POOL" init --android --force >/dev/null 2>&1
    avds=$(python3 -c "import json,sys;c=json.load(open('$AGENT_SIM_POOL_HOME/config.json'));print(','.join(c['android']['avds']), len(c['devices']))")
    if [ "$avds" = "medium_phone,qa_phone 0" ]; then
        pass "init --android lists AVD names from their .ini files and leaves iOS devices alone"
    else
        fail "init --android wrong: $avds"
    fi
    teardown_pool
}

test_android_leases_do_not_count_as_ios_clones() {
    setup_pool
    out=$(acquire c1 --avd avd_a 2>&1); lease=$(field "$out" LEASE_ID)
    [ -n "$lease" ] || { fail "count: android acquire failed ($out)"; teardown_pool; return; }
    n=$(python3 - "$SIM_POOL" "$AGENT_SIM_POOL_HOME" <<'PY'
import importlib.machinery, importlib.util, sys
from pathlib import Path
loader = importlib.machinery.SourceFileLoader("sp", sys.argv[1])
mod = importlib.util.module_from_spec(importlib.util.spec_from_loader("sp", loader)); loader.exec_module(mod)
home = Path(sys.argv[2]); print(mod.count_ephemeral_leases(home, mod.load_config(home)))
PY
)
    if [ "$n" = 0 ]; then
        pass "android leases do not use up the iOS ephemeral-clone cap"
    else
        fail "android lease counted as iOS ephemeral ($n)"
    fi
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    teardown_pool
}

test_ios_acquire_output_unchanged() {
    AGENT_SIM_POOL_HOME="$(mktemp -d)"; export AGENT_SIM_POOL_HOME
    mkdir -p "$AGENT_SIM_POOL_HOME/leases"
    cat > "$AGENT_SIM_POOL_HOME/config.json" <<'JSON'
{"devices": ["AAAA1111-1111-1111-1111-111111111111"], "ephemeral": {"enabled": false, "clones_only": false}}
JSON
    out=$("$SIM_POOL" acquire --holder-pid $$ --owner ios --session ios 2>&1)
    if echo "$out" | grep -q '^UDID=AAAA1111' && ! echo "$out" | grep -q '^PLATFORM='; then
        pass "ios acquire output has no new keys"
    else
        fail "ios acquire output changed: $out"
    fi
    rm -rf "$AGENT_SIM_POOL_HOME"
}


# --- idle power: pause, resume, auto pause / shutdown / wake ---------------------------------------------------

wait_for() { local n=$(( $2 * 10 )); for _ in $(seq 1 "$n"); do eval "$1" && return 0; sleep 0.1; done; return 1; }
set_cfg() { # set_cfg '<python statement on config dict c>'
    python3 - "$AGENT_SIM_POOL_HOME" "$1" <<'PY'
import json, sys
from pathlib import Path
h = Path(sys.argv[1]); c = json.loads((h / "config.json").read_text()); exec(sys.argv[2])
(h / "config.json").write_text(json.dumps(c))
PY
}
fast_idle() { set_cfg "c['idle'] = {'pause_after_seconds': ${1:-2}, 'shutdown_after_seconds': ${2:-0}, 'poll_seconds': 0.3, 'wake_poll_seconds': 0.2}"; }
start_watcher() { "$SIM_POOL" watch > "$AGENT_SIM_POOL_HOME/watch.out" 2>&1 & WATCH_PID=$!; wait_for '[ -s "$AGENT_SIM_POOL_HOME/watch.pid" ]' 5; }
stop_watcher() { if [ -n "${WATCH_PID:-}" ]; then kill "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=; fi; return 0; }
is_paused() { [ -f "$FAKE_ANDROID_DIR/$1.paused" ]; }
flag_of() { echo "$AGENT_SIM_POOL_HOME/paused/$1.json"; }
# use_cmd <serial> <seconds>: a process that names the device on its command line, like adb -s <serial> shell ...
use_cmd() { bash -c "sleep $2; true" "adb -s $1 shell input tap" & USE_PID=$!; }

test_resume_failure_keeps_flag_and_gc_retries() {
    # Why: a failed "emu avd resume" (adb restarting, emulator not answering) used to delete the flag, so the frozen
    # emulator was forgotten for good.
    setup_pool; make_avds; fast_idle 600; start_watcher
    local out serial
    out=$(acquire rf1 --avd avd_a 2>&1); serial=$(field "$out" UDID)
    pout=$("$SIM_POOL" pause --serial "$serial" 2>&1); is_paused "$serial" || { fail "resume-failure test: not paused: $pout"; stop_watcher; teardown_pool; return; }
    FAKE_RESUME_FAIL=1 "$SIM_POOL" resume --serial "$serial" >/dev/null 2>&1
    if is_paused "$serial" && [ -f "$(flag_of "$serial")" ]; then pass "a failed resume keeps the paused flag"; else fail "failed resume forgot the paused emulator"; fi
    "$SIM_POOL" resume --serial "$serial" >/dev/null 2>&1
    if ! is_paused "$serial" && [ ! -f "$(flag_of "$serial")" ]; then pass "the next resume unfreezes it"; else fail "retry did not unfreeze the emulator"; fi
    stop_watcher; teardown_pool
}

test_paused_emulator_hidden_from_adb_is_not_dropped() {
    # Why: gc drops an Android lease whose emulator vanished from adb; a frozen emulator may stop answering adb.
    setup_pool; make_avds; fast_idle 600; start_watcher
    local out serial lease
    out=$(acquire hp1 --avd avd_a 2>&1); serial=$(field "$out" UDID); lease=$(field "$out" LEASE_ID)
    "$SIM_POOL" pause --serial "$serial" >/dev/null 2>&1
    set_cfg 'c["android"]["boot_timeout"] = 1'
    sleep 1
    python3 - "$AGENT_SIM_POOL_HOME/leases/$serial.json" <<'PY'
import json, sys
p = sys.argv[1]; l = json.load(open(p)); l["acquired_at"] = "2020-01-01T00:00:00+00:00"; json.dump(l, open(p, "w"))
PY
    FAKE_HIDE_PAUSED=1 "$SIM_POOL" gc >/dev/null 2>&1
    if [ -f "$AGENT_SIM_POOL_HOME/leases/$serial.json" ]; then pass "gc keeps the lease of a paused emulator that adb stops listing"; else fail "gc dropped a paused emulator's lease"; fi
    stop_watcher; teardown_pool
}

test_stop_never_kills_a_foreign_emulator() {
    # Why: while a lease is auto-shut-down its serial can be taken by an emulator the pool did not start (Android Studio).
    setup_pool; make_avds
    local out serial lease
    out=$(acquire fe1 --avd avd_a 2>&1); serial=$(field "$out" UDID); lease=$(field "$out" LEASE_ID)
    python3 - "$AGENT_SIM_POOL_HOME/leases/$serial.json" <<'PY'
import json, sys
p = sys.argv[1]; l = json.load(open(p)); l["emulator_pid"] = 0; l["avd"] = "some_other_avd"; json.dump(l, open(p, "w"))
PY
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    if [ ! -s "$FAKE_ANDROID_DIR/kill.log" ]; then pass "release does not emu-kill an emulator that is neither ours by pid nor by AVD name"; else fail "release killed a foreign emulator"; fi
    teardown_pool
}

test_emulator_flags_exact() {
    setup_pool; make_avds
    local out serial args want
    out=$(acquire f1 --avd avd_a 2>&1); serial=$(field "$out" UDID); args=$(cat "$FAKE_ANDROID_DIR/$serial.args" 2>/dev/null)
    want="-avd avd_a -read-only -port ${serial#emulator-} -no-audio -no-boot-anim -no-snapshot-save -gpu swiftshader_indirect -vsync-rate 15 -cores 2 -no-window"
    [ "$args" = "$want" ] && pass "default emulator flags: 15 Hz, 2 cores" || fail "default emulator flags wrong: got [$args] want [$want]"
    out=$(acquire f2 --avd avd_b --motion 2>&1); serial=$(field "$out" UDID); args=$(cat "$FAKE_ANDROID_DIR/$serial.args" 2>/dev/null)
    want="-avd avd_b -read-only -port ${serial#emulator-} -no-audio -no-boot-anim -no-snapshot-save -gpu swiftshader_indirect -vsync-rate 60 -cores 4 -no-window"
    [ "$args" = "$want" ] && pass "acquire --motion: 60 Hz, 4 cores" || fail "motion emulator flags wrong: got [$args] want [$want]"
    set_cfg 'c["android"].update(vsync_rate=30, cores=3, gpu="host", motion_vsync_rate=90, motion_cores=6)'
    out=$(acquire f4 2>&1); serial=$(field "$out" UDID); args=$(cat "$FAKE_ANDROID_DIR/$serial.args" 2>/dev/null)
    [[ "$args" == *"-gpu host -vsync-rate 30 -cores 3 -no-window" ]] && pass "config vsync_rate, cores and gpu reach the emulator" || fail "config flags not applied: [$args]"
    teardown_pool
}

test_pause_resume_idempotent() {
    setup_pool; make_avds; fast_idle 600; start_watcher
    local out serial lease
    out=$(acquire pr1 --avd avd_a 2>&1); serial=$(field "$out" UDID); lease=$(field "$out" LEASE_ID)
    "$SIM_POOL" pause --serial "$serial" > "$FAKE_ANDROID_DIR/p1" 2>&1; local c1=$?
    "$SIM_POOL" pause --lease "$lease" > "$FAKE_ANDROID_DIR/p2" 2>&1; local c2=$?
    if [ $c1 -eq 0 ] && [ $c2 -eq 0 ] && is_paused "$serial" && [ -f "$(flag_of "$serial")" ] && "$SIM_POOL" status | grep -q "power=paused"; then
        pass "pause twice: exit 0 both times, emulator paused, status shows power=paused"
    else
        fail "pause not idempotent or not visible ($c1 $c2: $(cat "$FAKE_ANDROID_DIR/p1" "$FAKE_ANDROID_DIR/p2"))"
    fi
    "$SIM_POOL" resume --serial "$serial" > "$FAKE_ANDROID_DIR/r1" 2>&1; local r1=$?
    "$SIM_POOL" resume --serial "$serial" > "$FAKE_ANDROID_DIR/r2" 2>&1; local r2=$?
    if [ $r1 -eq 0 ] && [ $r2 -eq 0 ] && ! is_paused "$serial" && [ ! -f "$(flag_of "$serial")" ] && grep -q RESUMED "$FAKE_ANDROID_DIR/r1" && grep -q RUNNING "$FAKE_ANDROID_DIR/r2"; then
        pass "resume twice: first resumes, second is a no-op"
    else
        fail "resume not idempotent ($(cat "$FAKE_ANDROID_DIR/r1" "$FAKE_ANDROID_DIR/r2"))"
    fi
    stop_watcher; teardown_pool
}

test_release_and_gc_resume_before_stop() {
    setup_pool; make_avds; fast_idle 600; start_watcher
    local out serial lease holder
    out=$(acquire rl1 --avd avd_a 2>&1); serial=$(field "$out" UDID); lease=$(field "$out" LEASE_ID)
    "$SIM_POOL" pause --serial "$serial" >/dev/null 2>&1
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    if wait_gone "$serial" && [ ! -f "$FAKE_ANDROID_DIR/$serial.kill_while_paused" ] && ! is_paused "$serial" && [ ! -f "$(flag_of "$serial")" ]; then
        pass "release resumes a paused emulator before stopping it"
    else
        fail "release stopped a frozen emulator or left it paused"
    fi
    sleep 0.2 & holder=$!
    out=$("$SIM_POOL" acquire --platform android --holder-pid "$holder" --owner gc1 --session gc1 --avd avd_a 2>&1); serial=$(field "$out" UDID)
    "$SIM_POOL" pause --serial "$serial" >/dev/null 2>&1
    wait "$holder" 2>/dev/null
    "$SIM_POOL" gc >/dev/null 2>&1
    if wait_gone "$serial" && [ ! -f "$FAKE_ANDROID_DIR/$serial.kill_while_paused" ] && [ ! -f "$(flag_of "$serial")" ]; then
        pass "gc of a dead holder resumes a paused emulator before stopping it"
    else
        fail "gc stopped a frozen emulator or left the flag"
    fi
    stop_watcher; teardown_pool
}

test_watcher_crash_recovers() {
    setup_pool; make_avds; fast_idle 600; start_watcher
    local out serial
    out=$(acquire cr1 --avd avd_a 2>&1); serial=$(field "$out" UDID)
    "$SIM_POOL" pause --serial "$serial" >/dev/null 2>&1
    is_paused "$serial" || { fail "crash test: not paused"; stop_watcher; teardown_pool; return; }
    kill -9 "$WATCH_PID"; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=
    if wait_for '! is_paused "$serial"' 8; then
        pass "watcher killed (SIGKILL) while a device is paused: the guardian resumes it by itself"
    else
        fail "device stayed paused after the watcher was killed"
    fi
    sleep 1  # let the guardian finish removing its flag
    # Guardian gone too: the next sim-pool command that runs gc resumes a flag nobody watches.
    printf '{"kind":"android","serial":"%s"}\n' "$serial" > "$(flag_of "$serial")"; echo 1 > "$FAKE_ANDROID_DIR/$serial.paused"
    "$SIM_POOL" gc >/dev/null 2>&1
    if ! is_paused "$serial" && [ ! -f "$(flag_of "$serial")" ]; then
        pass "paused flag with no live watcher: gc resumes the device"
    else
        fail "gc left a device paused with no watcher"
    fi
    teardown_pool
}

test_auto_pause_and_wake() {
    setup_pool; make_avds; fast_idle 2; start_watcher
    local out serial
    out=$(acquire ap1 --avd avd_a 2>&1); serial=$(field "$out" UDID)
    wait_for 'is_paused "$serial"' 10 || { fail "auto pause: an idle emulator was not paused"; stop_watcher; teardown_pool; return; }
    pass "auto pause: an emulator nobody used for pause_after_seconds is paused"
    use_cmd "$serial" 5
    if wait_for '! is_paused "$serial"' 3; then
        pass "auto wake: a command naming the serial wakes the paused emulator within 3 s"
    else
        fail "command naming the serial did not wake the emulator"
    fi
    sleep 3.5
    if ! is_paused "$serial"; then pass "never paused while a command uses the device (3.5 s into a 5 s command)"; else fail "paused while a command was running"; fi
    wait "$USE_PID" 2>/dev/null
    wait_for 'is_paused "$serial"' 10 && pass "paused again after the command ended and the device went idle" || fail "not paused again after the command"
    stop_watcher; teardown_pool
}

test_no_idle_flag() {
    setup_pool; make_avds; fast_idle 1 2; start_watcher
    local out serial out2 serial2
    out=$(acquire ni1 --avd avd_a --no-idle 2>&1); serial=$(field "$out" UDID)
    out2=$(acquire ni2 --avd avd_b --no-auto-shutdown 2>&1); serial2=$(field "$out2" UDID)
    sleep 4.5
    if ! is_paused "$serial" && serial_up "$serial"; then pass "--no-idle: never paused, never shut down"; else fail "--no-idle lease was paused or shut down"; fi
    if serial_up "$serial2" && is_paused "$serial2"; then pass "--no-auto-shutdown: paused when idle, never shut down"; else fail "--no-auto-shutdown lease was not paused or was shut down"; fi
    stop_watcher; teardown_pool
}

test_auto_shutdown_and_boot_on_use() {
    setup_pool 4 10; make_avds; fast_idle 1 3; start_watcher
    local out serial lease_file args
    out=$(acquire sd1 --avd avd_a --motion 2>&1); serial=$(field "$out" UDID); lease_file="$AGENT_SIM_POOL_HOME/leases/$serial.json"
    if wait_for '! serial_up "$serial" && grep -q "auto_off.: true" "$lease_file"' 40; then
        pass "auto shutdown: an emulator idle for shutdown_after_seconds is stopped, its lease kept"
    else
        fail "auto shutdown did not stop the emulator or dropped the lease"; stop_watcher; teardown_pool; return
    fi
    python3 - "$lease_file" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
p = sys.argv[1]; l = json.load(open(p))
l["acquired_at"] = (datetime.now(timezone.utc) - timedelta(hours=1)).replace(microsecond=0).isoformat()
json.dump(l, open(p, "w"))
PY
    if "$SIM_POOL" gc 2>&1 | grep -q "DROPPED"; then fail "gc dropped an auto-shutdown lease"; else pass "gc keeps the lease of an auto-shutdown emulator long after its boot window"; fi
    "$SIM_POOL" status | grep -q "power=off" && pass "status shows power=off" || fail "status does not show power=off"
    use_cmd "$serial" 3
    if wait_for 'serial_up "$serial"' 8 && wait_for '! grep -q "auto_off.: true" "$lease_file"' 8; then
        args=$(cat "$FAKE_ANDROID_DIR/$serial.args")
        [[ "$args" == *"-port ${serial#emulator-}"*"-vsync-rate 60 -cores 4"* ]] \
            && pass "a command naming the serial boots the emulator again: same port, same motion flags" \
            || fail "reboot used other flags: $args"
    else
        fail "emulator was not booted again by a command naming it"
    fi
    wait "$USE_PID" 2>/dev/null
    # renew boots an auto-shutdown emulator too: the adb call of an agent working on an off device fails at once and the watcher can miss it
    wait_for '! serial_up "$serial" && grep -q "auto_off.: true" "$lease_file"' 40 || { fail "renew test: emulator not shut down again"; stop_watcher; teardown_pool; return; }
    "$SIM_POOL" renew --lease "$(field "$out" LEASE_ID)" >/dev/null 2>&1
    if wait_for 'serial_up "$serial"' 8; then pass "renew on an auto-shutdown lease boots the emulator again"; else fail "renew did not boot the auto-shutdown emulator"; fi
    stop_watcher; teardown_pool
}

test_acquire_boots_and_leases
test_parallel_acquire_distinct
test_release_kills_emulator
test_busy_exit_2
test_dead_pid_gc_kills_emulator
test_boot_timeout_cleans_up
test_skips_ports_in_use
test_emulator_gets_its_own_sdk_root
test_avd_open_elsewhere_is_not_started
test_one_lease_per_avd
test_busy_avd_is_cloned
test_release_deletes_clone
test_gc_deletes_clone
test_boot_failure_deletes_clone
test_clone_failure_is_reported
test_no_clone_flag_and_config
test_clone_when_all_avds_busy_without_avd
test_parallel_clones_of_one_avd
test_clones_are_not_avds
test_avds_spread
test_init_android_reads_ini
test_android_leases_do_not_count_as_ios_clones
test_ios_acquire_output_unchanged
test_emulator_flags_exact
test_pause_resume_idempotent
test_release_and_gc_resume_before_stop
test_watcher_crash_recovers
test_auto_pause_and_wake
test_no_idle_flag
test_auto_shutdown_and_boot_on_use
test_resume_failure_keeps_flag_and_gc_retries
test_paused_emulator_hidden_from_adb_is_not_dropped
test_stop_never_kills_a_foreign_emulator

echo ""
echo "Android tests passed: $TESTS_PASSED"
echo "Android tests failed: $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
