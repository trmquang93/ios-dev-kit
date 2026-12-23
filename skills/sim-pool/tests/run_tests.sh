#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SIM_POOL="$SKILL_DIR/scripts/sim-pool"

export AGENT_SIM_POOL_HOME
# acquire starts an idle watcher by itself; tests that are not about it must not leave one behind.
export SIM_POOL_NO_WATCH=1
export SIM_POOL_IGNORE_UNADDRESSED=1
TESTS_PASSED=0
TESTS_FAILED=0

pass() {
    TESTS_PASSED=$((TESTS_PASSED + 1))
    echo "PASS: $1"
}

fail() {
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: $1" >&2
}

setup_pool() {
    AGENT_SIM_POOL_HOME="$(mktemp -d)"
    export AGENT_SIM_POOL_HOME
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from pathlib import Path
home = Path(sys.argv[1])
home.mkdir(parents=True, exist_ok=True)
(home / "leases").mkdir(exist_ok=True)
(home / "pool.lock").touch()
config = {
    "devices": ["AAAA1111-1111-1111-1111-111111111111", "BBBB2222-2222-2222-2222-222222222222"],
    "defaults": {"timeout_seconds": 600, "ttl_seconds": 900, "poll_seconds": 1, "prefer": "shutdown"},
    "ephemeral": {"enabled": False, "clones_only": False},
}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
}

teardown_pool() {
    if [ -n "${AGENT_SIM_POOL_HOME:-}" ] && [ -d "$AGENT_SIM_POOL_HOME" ]; then
        rm -rf "$AGENT_SIM_POOL_HOME"
    fi
}

test_acquire_and_release() {
    setup_pool
    out=$("$SIM_POOL" acquire --holder-pid $$ --owner test-a --session s1 2>&1) || { fail "acquire"; teardown_pool; return; }
    echo "$out" | grep -q "LEASE_ID=" || { fail "acquire missing LEASE_ID"; teardown_pool; return; }
    lease_id=$(echo "$out" | grep '^LEASE_ID=' | cut -d= -f2-)
    udid=$(echo "$out" | grep '^UDID=' | cut -d= -f2-)
    "$SIM_POOL" release --lease "$lease_id" >/dev/null
    out2=$("$SIM_POOL" acquire --holder-pid $$ --owner test-b --session s2 2>&1)
    udid2=$(echo "$out2" | grep '^UDID=' | cut -d= -f2-)
    if [ "$udid" = "$udid2" ]; then
        pass "acquire and release"
    else
        fail "acquire after release got different udid (ok if other device)"
        pass "acquire and release (partial)"
    fi
    teardown_pool
}

test_busy_timeout() {
    setup_pool
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from pathlib import Path
home = Path(sys.argv[1])
config = json.loads((home / "config.json").read_text())
config["devices"] = ["AAAA1111-1111-1111-1111-111111111111"]
config["defaults"]["poll_seconds"] = 1
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
    out1=$("$SIM_POOL" acquire --holder-pid $$ --owner hold1 --session h1 2>&1)
    lease1=$(echo "$out1" | grep '^LEASE_ID=' | cut -d= -f2-)
    if "$SIM_POOL" acquire --holder-pid $$ --owner wait --timeout 2 --no-ephemeral 2>/tmp/sim-pool-busy.err; then
        fail "third acquire should timeout"
    else
        code=$?
        if [ "$code" -eq 2 ] && grep -q SIM_POOL_BUSY /tmp/sim-pool-busy.err; then
            pass "busy timeout exit 2"
        else
            fail "busy timeout wrong exit ($code)"
        fi
    fi
    "$SIM_POOL" release --lease "$lease1" >/dev/null
    teardown_pool
}

test_dead_pid_gc() {
    setup_pool
    AGENT_SIM_POOL_HOME="$AGENT_SIM_POOL_HOME" python3 <<'PY'
import json, os, subprocess, time
from pathlib import Path
home = Path(os.environ["AGENT_SIM_POOL_HOME"])
udid = "AAAA1111-1111-1111-1111-111111111111"
lease = {
    "lease_id": "dead-lease",
    "udid": udid,
    "owner": "ghost",
    "pid": 999999999,
    "project": "t",
    "worktree": "/tmp",
    "session": "s",
    "purpose": "qa",
    "acquired_at": "2020-01-01T00:00:00+00:00",
    "expires_at": "2099-01-01T00:00:00+00:00",
}
(home / "leases" / f"{udid}.json").write_text(json.dumps(lease))
PY
    "$SIM_POOL" gc >/dev/null
    out=$("$SIM_POOL" acquire --holder-pid $$ --owner reclaim --session r1 2>&1)
    udid=$(echo "$out" | grep '^UDID=' | cut -d= -f2-)
    if [ "$udid" = "AAAA1111-1111-1111-1111-111111111111" ]; then
        pass "dead pid gc"
    else
        fail "dead pid gc did not reclaim AAAA"
    fi
    teardown_pool
}

test_ttl_reclaim() {
    setup_pool
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from datetime import datetime, timezone, timedelta
from pathlib import Path
home = Path(sys.argv[1])
udid = "AAAA1111-1111-1111-1111-111111111111"
past = (datetime.now(timezone.utc) - timedelta(seconds=10)).replace(microsecond=0).isoformat()
lease = {
    "lease_id": "ttl-lease",
    "udid": udid,
    "owner": "stale",
    "pid": 1,
    "project": "t",
    "worktree": "/tmp",
    "session": "s",
    "purpose": "qa",
    "acquired_at": past,
    "expires_at": past,
}
(home / "leases" / f"{udid}.json").write_text(json.dumps(lease))
PY
    "$SIM_POOL" gc >/dev/null
    out=$("$SIM_POOL" acquire --holder-pid $$ --owner new --session n1 2>&1)
    if echo "$out" | grep -q "UDID=AAAA"; then
        pass "ttl reclaim"
    else
        fail "ttl reclaim"
    fi
    lease_id=$(echo "$out" | grep '^LEASE_ID=' | cut -d= -f2-)
    if "$SIM_POOL" renew --lease ttl-lease 2>/dev/null; then
        fail "renew on gone lease should fail"
    else
        pass "LEASE_GONE on stale renew"
    fi
    "$SIM_POOL" release --lease "$lease_id" >/dev/null 2>&1 || true
    teardown_pool
}

test_long_ttl_lease_not_corrupt() {
    # Why: a lease made with --ttl above 2x the default (900s) was dropped as "corrupt" on the next gc,
    # so the holder lost its simulator. Judge a lease by its own ttl (stored, or acquired->expires for old leases).
    setup_pool
    local out
    out=$(python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, sys
from datetime import datetime, timezone, timedelta
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
now = datetime.now(timezone.utc)
iso = lambda d: d.replace(microsecond=0).isoformat()
def lease(ttl, stored):
    l = {"acquired_at": iso(now), "expires_at": iso(now + timedelta(seconds=ttl))}
    if stored:
        l["ttl_seconds"] = ttl
    return l
res = [
    mod.lease_corrupt(lease(7200, True), 900, now),    # new lease, long ttl: fine
    mod.lease_corrupt(lease(7200, False), 900, now),   # old lease, long ttl, no ttl_seconds: fine
    mod.lease_corrupt(lease(900, True), 900, now),     # normal: fine
    mod.lease_corrupt({"acquired_at": iso(now), "expires_at": iso(now + timedelta(seconds=9000)), "ttl_seconds": 900}, 900, now),  # expiry far beyond its own ttl: corrupt
    mod.lease_corrupt({"acquired_at": iso(now - timedelta(seconds=1000)), "expires_at": iso(now - timedelta(seconds=100)), "ttl_seconds": 900}, 900, now),  # merely expired: not corrupt
]
print(",".join(str(x) for x in res))
PY
)
    if [ "$out" = "False,False,False,True,False" ]; then
        pass "long --ttl lease is not corrupt (stored ttl and legacy lease)"
    else
        fail "long --ttl lease judged wrong (got=$out)"
    fi
    teardown_pool
}

test_pid_alive_counts_other_users_process() {
    # Why: os.kill(1, 0) raises EPERM for a process of another user; that is alive, not dead (a lease held by pid 1 was dropped as dead_pid).
    local out
    out=$(python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
print(mod.pid_alive(1), mod.pid_alive(0), mod.pid_alive(99999999))
PY
)
    if [ "$out" = "True False False" ]; then
        pass "pid_alive: another user's process is alive, pid 0 and a missing pid are not"
    else
        fail "pid_alive judged wrong (got=$out)"
    fi
}

test_parallel_acquire() {
    setup_pool
    SIM_POOL_TEST_HOLDER_PID=$$ python3 - "$AGENT_SIM_POOL_HOME" "$SIM_POOL" <<'PY'
import json, os, subprocess, sys, tempfile, time
from pathlib import Path

home = Path(sys.argv[1])
sim_pool = sys.argv[2]
config = json.loads((home / "config.json").read_text())
config["devices"] = ["AAAA1111-1111-1111-1111-111111111111"]
config["defaults"]["poll_seconds"] = 1
(home / "config.json").write_text(json.dumps(config))

env = os.environ.copy()
env["AGENT_SIM_POOL_HOME"] = str(home)

holder = int(os.environ.get("SIM_POOL_TEST_HOLDER_PID", str(os.getppid())))
p1 = subprocess.Popen(
    [sim_pool, "acquire", "--holder-pid", str(holder), "--owner", "p1", "--session", "s1", "--timeout", "30"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
)
time.sleep(0.5)
p2 = subprocess.Popen(
    [sim_pool, "acquire", "--holder-pid", str(holder), "--owner", "p2", "--session", "s2", "--timeout", "30"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env,
)
time.sleep(0.5)
if p2.poll() is not None:
    sys.exit("second acquire finished too fast")

out1, _ = p1.communicate(timeout=5)
lease1 = [l.split("=", 1)[1] for l in out1.splitlines() if l.startswith("LEASE_ID=")][0]
subprocess.run([sim_pool, "release", "--lease", lease1], env=env, check=True)
out2, err2 = p2.communicate(timeout=10)
if "UDID=" not in out2:
    sys.exit(f"p2 failed: {out2} {err2}")
print("ok")
PY
    if [ $? -eq 0 ]; then
        pass "parallel acquire wait then release"
    else
        fail "parallel acquire"
    fi
    teardown_pool
}

test_no_create_in_script() {
    if grep -q 'simctl.*create' "$SKILL_DIR/scripts/sim-pool"; then
        fail "sim-pool script calls simctl create"
    else
        pass "no simctl create in sim-pool"
    fi
}

test_ephemeral_when_busy() {
    setup_pool
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from pathlib import Path
home = Path(sys.argv[1])
config = json.loads((home / "config.json").read_text())
config["devices"] = ["AAAA1111-1111-1111-1111-111111111111"]
config["ephemeral"] = {"enabled": True, "clones_only": False, "max_devices": 4, "max_concurrent": 4, "delete_on_release": True}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
    out1=$("$SIM_POOL" acquire --holder-pid $$ --owner hold-ephemeral --session e1 2>&1)
    lease1=$(echo "$out1" | grep '^LEASE_ID=' | cut -d= -f2-)
    out2=$(SIM_POOL_TEST_PROVISION_UDID="CCCC3333-3333-3333-3333-333333333333" \
        "$SIM_POOL" acquire --holder-pid $$ --owner ephemeral --session e2 --timeout 10 2>&1)
    udid2=$(echo "$out2" | grep '^UDID=' | cut -d= -f2-)
    ephemeral=$(echo "$out2" | grep '^EPHEMERAL=' | cut -d= -f2-)
    if [ "$udid2" = "CCCC3333-3333-3333-3333-333333333333" ] && [ "$ephemeral" = "true" ]; then
        pass "ephemeral acquire when busy"
    else
        fail "ephemeral acquire when busy (udid=$udid2 ephemeral=$ephemeral)"
    fi
    lease2=$(echo "$out2" | grep '^LEASE_ID=' | cut -d= -f2-)
    "$SIM_POOL" release --lease "$lease2" >/dev/null
    if [ -f "$AGENT_SIM_POOL_HOME/config.json" ] && grep -q CCCC3333 "$AGENT_SIM_POOL_HOME/config.json"; then
        fail "ephemeral device still in config after release"
    else
        pass "ephemeral deleted on release"
    fi
    "$SIM_POOL" release --lease "$lease1" >/dev/null
    teardown_pool
}

test_missing_sim_gc() {
    setup_pool
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from pathlib import Path
home = Path(sys.argv[1])
config = json.loads((home / "config.json").read_text())
ghost = "DEAD0000-0000-0000-0000-000000000001"
config["ephemeral_devices"] = [{
    "udid": ghost,
    "name": "ghost-clone",
    "clone_source": "AAAA1111-1111-1111-1111-111111111111",
    "created_at": "2020-01-01T00:00:00+00:00",
}]
config["devices"] = ["AAAA1111-1111-1111-1111-111111111111"]
config["ephemeral"] = {"enabled": False, "clones_only": False}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
leases = home / "leases"
leases.mkdir(parents=True, exist_ok=True)
(leases / f"{ghost}.json").write_text(json.dumps({
    "lease_id": "lease-ghost",
    "udid": ghost,
    "owner": "gone",
    "pid": 99999999,
    "project": "t",
    "session": "s",
    "purpose": "qa",
    "acquired_at": "2026-10-02T10:00:00+00:00",
    "expires_at": "2026-10-02T10:15:00+00:00",
    "ephemeral": True,
}, indent=2) + "\n")
PY
    dropped=$("$SIM_POOL" gc 2>&1)
    if echo "$dropped" | grep -q "missing_sim"; then
        pass "gc drops lease when simulator missing from simctl"
    else
        fail "gc missing_sim (got: $dropped)"
    fi
    if [ -f "$AGENT_SIM_POOL_HOME/leases/DEAD0000-0000-0000-0000-000000000001.json" ]; then
        fail "ghost lease file still present"
    else
        pass "ghost lease file removed"
    fi
    teardown_pool
}

test_live_clone_survives_gc() {
    setup_pool
    fake_bin="$(mktemp -d)"
    clone="C10E0000-0000-0000-0000-000000000001"
    cat > "$fake_bin/xcrun" <<EOF
#!/bin/bash
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"$clone","name":"sim-pool-ephemeral-abcd1234","state":"Booted","isAvailable":true}]}}'
EOF
    chmod +x "$fake_bin/xcrun"
    python3 - "$AGENT_SIM_POOL_HOME" "$clone" "$$" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
home, clone, pid = Path(sys.argv[1]), sys.argv[2], int(sys.argv[3])
config = json.loads((home / "config.json").read_text())
now = datetime.now(timezone.utc).replace(microsecond=0)
config["ephemeral_devices"] = [{
    "udid": clone,
    "name": "sim-pool-ephemeral-abcd1234",
    "clone_source": "AAAA1111-1111-1111-1111-111111111111",
    "created_at": now.isoformat(),
}]
config["ephemeral"] = {"enabled": False, "clones_only": True}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
(home / "leases" / f"{clone}.json").write_text(json.dumps({
    "lease_id": "lease-clone",
    "udid": clone,
    "owner": "live",
    "pid": pid,
    "project": "t",
    "session": "s",
    "purpose": "qa",
    "acquired_at": now.isoformat(),
    "expires_at": (now + timedelta(minutes=10)).isoformat(),
    "ephemeral": True,
}, indent=2) + "\n")
PY
    PATH="$fake_bin:$PATH" "$SIM_POOL" gc >/dev/null 2>&1
    if [ -f "$AGENT_SIM_POOL_HOME/leases/$clone.json" ] && grep -q "$clone" "$AGENT_SIM_POOL_HOME/config.json"; then
        pass "live lease on sim-pool-ephemeral-* clone survives gc (clone is reused, not re-cloned)"
    else
        fail "gc dropped lease/registry for clone named sim-pool-ephemeral-* (missing_sim false positive)"
    fi
    rm -rf "$fake_bin"
    teardown_pool
}

# Slim templates ship with assetsd disabled and clones inherit it, so Photos.app aborts on
# launch. A fresh clone must be re-slimmed with the `photos` category kept enabled.
test_clone_enables_photos() {
    setup_pool
    fake_bin="$(mktemp -d)"
    src="AAAA1111-1111-1111-1111-111111111111"
    clone="C10E0000-0000-0000-0000-000000000002"
    log="$fake_bin/simslim.log"
    cat > "$fake_bin/xcrun" <<EOF
#!/bin/bash
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"$src","name":"iPhone 18 Pro Max","state":"Shutdown","isAvailable":true}]}}'
EOF
    cat > "$fake_bin/simslim" <<EOF
#!/bin/bash
echo "\$*" >> "$log"
if [ "\$1" = "clone" ]; then echo "Cloned \$2 as \$3 ($clone)."; fi
EOF
    chmod +x "$fake_bin/xcrun" "$fake_bin/simslim"
    python3 - "$AGENT_SIM_POOL_HOME" "$src" <<'PY'
import json, sys
from pathlib import Path
home, src = Path(sys.argv[1]), sys.argv[2]
config = json.loads((home / "config.json").read_text())
config["devices"] = [src]
config["ephemeral"] = {"enabled": True, "clones_only": True, "clone_udid": src}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
    out=$(PATH="$fake_bin:$PATH" "$SIM_POOL" acquire --holder-pid $$ --owner photos --session p1 --timeout 10 2>&1)
    if echo "$out" | grep -q "^UDID=$clone" && grep -qx "on $clone --except photos" "$log"; then
        pass "fresh clone re-slimmed with photos category enabled"
    else
        fail "clone not re-slimmed with --except photos (out=$out log=$(cat "$log" 2>/dev/null))"
    fi
    rm -rf "$fake_bin"
    teardown_pool
}

test_full_clone_not_slimmed() {
    # Why: --full exists for agents that need every iOS service; slimming it would defeat that.
    setup_pool
    fake_bin="$(mktemp -d)"
    src="AAAA1111-1111-1111-1111-111111111111"
    clone="C10E0000-0000-0000-0000-000000000003"
    log="$fake_bin/simslim.log"
    cat > "$fake_bin/xcrun" <<EOF
#!/bin/bash
echo '{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-27-0":[{"udid":"$src","name":"iPhone 18 Pro Max","state":"Shutdown","isAvailable":true}]}}'
EOF
    cat > "$fake_bin/simslim" <<EOF
#!/bin/bash
echo "\$*" >> "$log"
if [ "\$1" = "clone" ]; then echo "Cloned \$2 as \$3 ($clone)."; fi
EOF
    chmod +x "$fake_bin/xcrun" "$fake_bin/simslim"
    python3 - "$AGENT_SIM_POOL_HOME" "$src" <<'PY'
import json, sys
from pathlib import Path
home, src = Path(sys.argv[1]), sys.argv[2]
config = json.loads((home / "config.json").read_text())
config["devices"] = [src]
config["ephemeral"] = {"enabled": True, "clones_only": True, "clone_udid": src}
(home / "config.json").write_text(json.dumps(config, indent=2) + "\n")
PY
    out=$(PATH="$fake_bin:$PATH" "$SIM_POOL" acquire --full --holder-pid $$ --owner full --session f1 --timeout 10 2>&1)
    if echo "$out" | grep -q "^UDID=$clone" && echo "$out" | grep -qx "FULL=true" \
        && grep -q "^clone " "$log" && ! grep -q "^on " "$log"; then
        pass "acquire --full leases an unslimmed clone flagged FULL=true"
    else
        fail "full clone wrong (out=$out log=$(cat "$log" 2>/dev/null))"
    fi
    rm -rf "$fake_bin"
    teardown_pool
}

test_concurrent_clones_all_registered() {
    # Why: every acquirer loads config before its minutes-long clone; saving that stale copy
    # dropped other sessions' clones from the registry, leaving them orphaned on disk.
    setup_pool
    local out
    out=$(python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, os, sys
from pathlib import Path
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
home = Path(os.environ["AGENT_SIM_POOL_HOME"])
first, second = mod.load_config(home), mod.load_config(home)
mod.add_ephemeral_device(home, first, "CLONE-1", "one", "src")
mod.add_ephemeral_device(home, second, "CLONE-2", "two", "src")
print(",".join(sorted(e["udid"] for e in mod.load_config(home)["ephemeral_devices"])))
PY
)
    if [ "$out" = "CLONE-1,CLONE-2" ]; then
        pass "clones added by concurrent acquirers are all registered"
    else
        fail "concurrent clone registry lost an entry (got=$out)"
    fi
    teardown_pool
}

test_clone_source_prefers_smallest_template() {
    # Why: clones copy the whole template, so a booted 2 GB template makes every clone 2 GB.
    local out
    out=$(python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, sys
from unittest import mock
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
big, small = "AAAA", "BBBB"
sizes = {big: 2_300_000, small: 20_000}
info = {big: {"name": "iPhone 17"}, small: {"name": "iPhone Air"}}
with mock.patch.object(mod, "device_disk_kb", lambda u: sizes[u]):
    print(mod.resolve_clone_source_udid({"devices": [big, small], "ephemeral": {}}, info))
    print(mod.resolve_clone_source_udid({"devices": [big, small], "ephemeral": {"clone_udid": big}}, info))
PY
)
    if [ "$out" = "$(printf 'BBBB\nAAAA')" ]; then
        pass "clone source prefers the smallest template; explicit clone_udid still wins"
    else
        fail "clone source selection wrong (out=$out)"
    fi
}


# --- idle power (iOS): pause, resume, auto pause / shutdown / wake. A "simulator" is a fake launchd_sim process. ---

wait_for() { local n=$(( $2 * 10 )); for _ in $(seq 1 "$n"); do eval "$1" && return 0; sleep 0.1; done; return 1; }
IDLE_UDID="AAAA1111-1111-1111-1111-111111111111"

# setup_idle_pool [pause_after] [shutdown_after]: fake simslim and xcrun on PATH, a fake booted simulator, a fast watcher config.
setup_idle_pool() {
    set +e  # these tests judge exit codes themselves
    setup_pool
    IDLE_BIN="$(mktemp -d)"; FAKE_SIM_DIR="$(mktemp -d)"; IDLE_OLD_PATH="$PATH"
    export FAKE_SIM_DIR
    cp "$SCRIPT_DIR/fakes/fake-simslim" "$IDLE_BIN/simslim"; cp "$SCRIPT_DIR/fakes/fake-xcrun" "$IDLE_BIN/xcrun"
    export PATH="$IDLE_BIN:$PATH"
    echo "$IDLE_UDID" > "$FAKE_SIM_DIR/known"
    python3 - "$AGENT_SIM_POOL_HOME" "${1:-600}" "${2:-0}" ${IDLE_TWO:+two} <<'PY'
import json, sys
from pathlib import Path
h = Path(sys.argv[1]); c = json.loads((h / "config.json").read_text())
c["devices"] = ["AAAA1111-1111-1111-1111-111111111111"] + (["BBBB2222-2222-2222-2222-222222222222"] if len(sys.argv) > 4 else [])
c["idle"] = {"pause_after_seconds": int(sys.argv[2]), "shutdown_after_seconds": int(sys.argv[3]), "poll_seconds": 0.3, "wake_poll_seconds": 0.2}
(h / "config.json").write_text(json.dumps(c))
PY
    "$IDLE_BIN/simslim" boot "$IDLE_UDID"
}
start_watcher() { "$SIM_POOL" watch > "$AGENT_SIM_POOL_HOME/watch.out" 2>&1 & WATCH_PID=$!; wait_for '[ -s "$AGENT_SIM_POOL_HOME/watch.pid" ]' 5; }
stop_watcher() { if [ -n "${WATCH_PID:-}" ]; then kill "$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=; fi; return 0; }
teardown_idle_pool() {
    stop_watcher
    "$IDLE_BIN/simslim" shutdown "$IDLE_UDID" 2>/dev/null
    export PATH="$IDLE_OLD_PATH"
    rm -rf "$IDLE_BIN" "$FAKE_SIM_DIR"
    teardown_pool
}
sim_pid() { cat "$FAKE_SIM_DIR/$IDLE_UDID.pid" 2>/dev/null; }
# frozen: the fake launchd_sim and its child are both stopped (state T), as the real process tree would be.
sim_frozen() {
    local pid; pid=$(sim_pid); [ -n "$pid" ] || return 1
    [[ "$(ps -o stat= -p "$pid" 2>/dev/null)" == T* ]] || return 1
    local child; for child in $(pgrep -P "$pid"); do [[ "$(ps -o stat= -p "$child")" == T* ]] || return 1; done
    return 0
}
sim_running() { local pid; pid=$(sim_pid); [ -n "$pid" ] && [[ "$(ps -o stat= -p "$pid" 2>/dev/null)" != T* ]] && kill -0 "$pid" 2>/dev/null; }
use_cmd() { bash -c "sleep $2; true" "platform=iOS Simulator,id=$1" & USE_PID=$!; }
iosfield() { echo "$1" | grep "^$2=" | head -1 | cut -d= -f2-; }
ios_acquire() { "$SIM_POOL" acquire --holder-pid $$ --owner "$1" --session "$1" --timeout 5 "${@:2}"; }

test_classify_use() {
    # Why: the watcher freezes a device only when no command uses it, so what counts as "a command uses it" must be exact.
    local out
    out=$(python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
U = "AAAA1111-1111-1111-1111-111111111111"
ids = [U, "emulator-5554"]
sessions = {"qa-demo-1": U}
def c(cmd): 
    n, w = mod.classify_use(cmd, ids, sessions)
    return (sorted(n), sorted(w))
cases = [
    ("xcodebuild test -destination platform=iOS Simulator,id=" + U, ([U], [])),
    ("xcrun simctl io " + U + " screenshot /tmp/a.png", ([U], [])),
    ("node /x/agent-device/bin.js snapshot --session qa-demo-1", ([U], [])),
    ("/usr/bin/adb -s emulator-5554 shell input tap 1 1", (["emulator-5554"], [])),
    ("/Library/Frameworks/Python.framework/Versions/3.12/Resources/Python.app/Contents/MacOS/Python /x/skills/sim-pool/scripts/sim-pool resume --udid " + U, ([], [])),
    ("adb -s emulator-5554 emu avd resume", ([], [])),
    ("adb -s emulator-5554 emu avd pause", ([], [])),
    ("xcrun simctl io booted screenshot /tmp/a.png", ([], ["ios"])),
    ("node /opt/homebrew/bin/npx -y agent-device@0.22.7 snapshot -i --session unknown-sess", ([], ["android", "ios"])),
    ("node /opt/homebrew/bin/npx -y agent-device@0.22.7 snapshot -i --session unknown-sess --platform ios --udid 69F2B01E-D402-4C10-8E7A-000000000000", ([], [])),
    ("adb shell input tap 1 1", ([], ["android"])),
    ("adb -s emulator-9999 shell input tap 1 1", ([], [])),
    ("adb devices", ([], [])),
    ("sh ./gradlew connectedDebugAndroidTest", ([], ["android"])),
    ("/Applications/Xcode.app/usr/bin/xcodebuild test-without-building -only-testing AgentDeviceRunnerUITests/RunnerTests/testCommand -destination platform=iOS Simulator,id=" + U, ([], [])),
    ("launchd_sim /Users/q/Library/Developer/CoreSimulator/Devices/" + U + "/data/var/run/launchd_bootstrap.plist", ([], [])),
    ("/usr/bin/python3 /x/skills/sim-pool/scripts/sim-pool release --udid " + U, ([], [])),
    ("/bin/sh -c p=$1 sim-pool-guard /h/watch.pid /h/paused/" + U + ".json kill -CONT 1", ([], [])),
    ("node /x/agent-device/dist/daemon.js", ([], [])),
    ("/Users/q/.agent-device/snapshot-source/94940f/snapshot-bridge serve /tmp/agent-device-ax-1/snapshot.sock --idle-timeout 60", ([], [])),
    ("node /Users/q/.npm/_npx/0aec/node_modules/.bin/agent-device snapshot -i", ([], ["android", "ios"])),
    ("node /Users/q/.npm/_npx/0aec/node_modules/.bin/agent-device snapshot -i --session someone-else", ([], ["android", "ios"])),
    ("node /Users/q/.npm/_npx/0aec/node_modules/.bin/agent-device snapshot -i --session someone-else --platform android", ([], ["android"])),
    ("node /Users/q/.npm/_npx/0aec/node_modules/.bin/agent-device snapshot -i --udid 11111111-2222-3333-4444-555555555555 --session x1", ([], [])),
    ("node /Users/q/.npm/_npx/0aec/node_modules/.bin/agent-device devices", ([], [])),
    ("xcodebuild -list -project ./A.xcodeproj", ([], [])),
]
bad = [(cmd, c(cmd), want) for cmd, want in cases if c(cmd) != tuple(map(list, want))]
print("ok" if not bad else bad)
PY
) || out="python error: $out"
    if [ "$out" = ok ]; then pass "classify_use: only commands that name or address a leased device count as use"; else fail "classify_use wrong: $out"; fi
}

test_agent_device_claim_maps_session() {
    # Why: an agent-device session need not carry the lease's session name; its claim file says which device it drives.
    local dir out; dir="$(mktemp -d)"; mkdir -p "$dir/device-claims"
    printf '{"device":{"id":"%s"},"session":"proof-ios"}\n' "$IDLE_UDID" > "$dir/device-claims/a.json"
    out=$(SIM_POOL_AGENT_DEVICE_DIR="$dir" python3 - "$SIM_POOL" <<'PY'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("sim_pool", sys.argv[1])
spec = importlib.util.spec_from_loader("sim_pool", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
U = "AAAA1111-1111-1111-1111-111111111111"
s = mod.agent_device_sessions([U])
print(s, mod.classify_use("node /x/node_modules/.bin/agent-device snapshot --session proof-ios", [U], s))
PY
)
    rm -rf "$dir"
    if [ "$out" = "{'proof-ios': 'AAAA1111-1111-1111-1111-111111111111'} ({'AAAA1111-1111-1111-1111-111111111111'}, set())" ]; then
        pass "an agent-device session maps to its leased device through the claim file"
    else
        fail "claim mapping wrong: $out"
    fi
}

test_pause_resume_ios() {
    setup_idle_pool; start_watcher
    local out lease c1 c2
    out=$(ios_acquire pi1 2>&1); lease=$(iosfield "$out" LEASE_ID)
    "$SIM_POOL" pause --udid "$IDLE_UDID" > "$FAKE_SIM_DIR/p1" 2>&1; c1=$?
    "$SIM_POOL" pause --lease "$lease" > "$FAKE_SIM_DIR/p2" 2>&1; c2=$?
    if [ $c1 -eq 0 ] && [ $c2 -eq 0 ] && sim_frozen && "$SIM_POOL" status | grep -q "power=paused"; then
        pass "iOS pause twice: exit 0, the launchd_sim tree is stopped, status shows power=paused"
    else
        fail "iOS pause wrong ($c1 $c2 $(cat "$FAKE_SIM_DIR/p1" "$FAKE_SIM_DIR/p2"))"
    fi
    "$SIM_POOL" resume --udid "$IDLE_UDID" > "$FAKE_SIM_DIR/r1" 2>&1; c1=$?
    "$SIM_POOL" resume --udid "$IDLE_UDID" > "$FAKE_SIM_DIR/r2" 2>&1; c2=$?
    if [ $c1 -eq 0 ] && [ $c2 -eq 0 ] && sim_running && ! sim_frozen && grep -q RESUMED "$FAKE_SIM_DIR/r1" && grep -q RUNNING "$FAKE_SIM_DIR/r2"; then
        pass "iOS resume twice: first continues the tree, second is a no-op"
    else
        fail "iOS resume wrong ($(cat "$FAKE_SIM_DIR/r1" "$FAKE_SIM_DIR/r2"))"
    fi
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    teardown_idle_pool
}

test_release_gc_resume_paused_ios() {
    setup_idle_pool; start_watcher
    local out lease holder
    out=$(ios_acquire rg1 2>&1); lease=$(iosfield "$out" LEASE_ID)
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1
    sim_frozen || { fail "release test: not frozen"; teardown_idle_pool; return; }
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    if sim_running && ! sim_frozen && [ ! -f "$AGENT_SIM_POOL_HOME/paused/$IDLE_UDID.json" ]; then
        pass "release resumes a paused simulator (no stopped process tree is left behind)"
    else
        fail "release left the simulator frozen"
    fi
    sleep 0.2 & holder=$!
    "$SIM_POOL" acquire --holder-pid "$holder" --owner gc1 --session gc1 >/dev/null 2>&1
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1
    sim_frozen || { fail "gc test: not frozen"; teardown_idle_pool; return; }
    wait "$holder" 2>/dev/null
    "$SIM_POOL" gc >/dev/null 2>&1
    if sim_running && ! sim_frozen && [ ! -f "$AGENT_SIM_POOL_HOME/paused/$IDLE_UDID.json" ]; then
        pass "gc of a dead holder resumes a paused simulator"
    else
        fail "gc left the simulator frozen"
    fi
    # TTL expiry: an expired lease on a frozen simulator.
    ios_acquire ttl1 >/dev/null 2>&1
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1
    python3 - "$AGENT_SIM_POOL_HOME/leases/$IDLE_UDID.json" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
p = sys.argv[1]; l = json.load(open(p))
past = (datetime.now(timezone.utc) - timedelta(seconds=30)).replace(microsecond=0).isoformat()
l["expires_at"] = past
json.dump(l, open(p, "w"))
PY
    "$SIM_POOL" gc >/dev/null 2>&1
    if sim_running && ! sim_frozen; then pass "TTL expiry resumes a paused simulator"; else fail "TTL expiry left the simulator frozen"; fi
    teardown_idle_pool
}

test_ios_watcher_crash_recovers() {
    setup_idle_pool; start_watcher
    ios_acquire cr1 >/dev/null 2>&1
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1
    sim_frozen || { fail "crash test: not frozen"; teardown_idle_pool; return; }
    kill -9 "$WATCH_PID"; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=
    if wait_for '! sim_frozen' 8 && sim_running; then
        pass "iOS: watcher killed (SIGKILL) between pause and resume: the guardian continues the tree"
    else
        fail "simulator stayed frozen after the watcher was killed"
    fi
    teardown_idle_pool
}

test_ios_auto_pause_wake_and_no_idle() {
    setup_idle_pool 2; start_watcher
    ios_acquire ap1 >/dev/null 2>&1
    wait_for 'sim_frozen' 10 || { fail "iOS auto pause: idle simulator not frozen"; teardown_idle_pool; return; }
    pass "iOS auto pause: a simulator nobody used for pause_after_seconds is frozen"
    use_cmd "$IDLE_UDID" 5
    if wait_for '! sim_frozen' 3; then pass "iOS auto wake: an xcodebuild-style command naming the UDID continues the tree within 3 s"; else fail "iOS: command naming the UDID did not wake the simulator"; fi
    sleep 3.5
    if ! sim_frozen; then pass "iOS: never frozen while a command uses the simulator"; else fail "iOS: frozen while a command was running"; fi
    wait "$USE_PID" 2>/dev/null
    wait_for 'sim_frozen' 10 && pass "iOS: frozen again once the command ended" || fail "iOS: not frozen again"
    # The agent-device XCTest runner names the UDID for the whole session: it must not count as use.
    bash -c 'sleep 4; true' "xcodebuild test-without-building -only-testing AgentDeviceRunnerUITests/RunnerTests/testCommand -destination platform=iOS Simulator,id=$IDLE_UDID" & local runner=$!
    sleep 2.5
    if sim_frozen; then pass "iOS: the idle agent-device runner process does not keep a simulator awake"; else fail "iOS: runner process woke the simulator"; fi
    wait "$runner" 2>/dev/null
    teardown_idle_pool
    setup_idle_pool 1 2; start_watcher
    ios_acquire ni1 --no-idle >/dev/null 2>&1
    sleep 4
    if sim_running && ! sim_frozen; then pass "iOS --no-idle: never frozen, never shut down"; else fail "iOS --no-idle lease was frozen or shut down"; fi
    teardown_idle_pool
}

test_ios_auto_shutdown_and_boot_on_use() {
    setup_idle_pool 1 3; start_watcher
    local out lease_file
    out=$(ios_acquire sd1 2>&1); lease_file="$AGENT_SIM_POOL_HOME/leases/$IDLE_UDID.json"
    if wait_for '[ ! -f "$FAKE_SIM_DIR/$IDLE_UDID.pid" ]' 12 && grep -q '"auto_off": true' "$lease_file"; then
        grep -q "shutdown-while-stopped" "$FAKE_SIM_DIR/calls.log" && fail "iOS auto shutdown ran on a frozen tree (resume first)" || pass "iOS auto shutdown: idle past shutdown_after_seconds, the simulator is shut down (resumed first) and the lease kept"
    else
        fail "iOS auto shutdown did not happen (or dropped the lease)"; teardown_idle_pool; return
    fi
    use_cmd "$IDLE_UDID" 3
    if wait_for 'sim_running' 8 && wait_for '! grep -q "auto_off.: true" "$lease_file"' 8; then
        pass "iOS: a command naming the UDID boots the shut-down simulator again"
    else
        fail "iOS: shut-down simulator was not booted by a command naming it"
    fi
    wait "$USE_PID" 2>/dev/null
    teardown_idle_pool
    setup_idle_pool 1 2; start_watcher
    ios_acquire ks1 --no-auto-shutdown >/dev/null 2>&1
    sleep 4.5
    if sim_frozen; then pass "iOS --no-auto-shutdown: paused, never shut down"; else fail "iOS --no-auto-shutdown lease was shut down or not paused"; fi
    teardown_idle_pool
}

test_release_shuts_down_booted_clone() {
    # Why: a released ephemeral clone used to stay booted (9 GB of RAM) until the next gc.
    setup_idle_pool
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from datetime import datetime, timezone
from pathlib import Path
h = Path(sys.argv[1]); c = json.loads((h / "config.json").read_text())
u = "AAAA1111-1111-1111-1111-111111111111"
c["devices"] = []
c["ephemeral_devices"] = [{"udid": u, "name": "sim-pool-ephemeral-x", "clone_source": "t", "created_at": datetime.now(timezone.utc).replace(microsecond=0).isoformat()}]
c["ephemeral"] = {"enabled": False, "clones_only": True, "delete_on_release": False}
(h / "config.json").write_text(json.dumps(c))
PY
    local out lease
    out=$(ios_acquire rc1 2>&1); lease=$(iosfield "$out" LEASE_ID)
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    if [ ! -f "$FAKE_SIM_DIR/$IDLE_UDID.pid" ]; then pass "release shuts down the booted ephemeral clone"; else fail "released clone is still booted"; fi
    teardown_idle_pool
}


test_idle_clock_belongs_to_the_lease() {
    # Why: the idle clock was keyed by UDID, so the next agent to lease a device inherited the previous lease's idle time
    # and found its fresh simulator frozen (or shut down) at the first tick.
    setup_idle_pool 2; start_watcher
    local out lease
    out=$(ios_acquire cl1 2>&1); lease=$(iosfield "$out" LEASE_ID)
    wait_for 'sim_frozen' 10 || { fail "idle clock: first lease never frozen"; teardown_idle_pool; return; }
    "$SIM_POOL" release --lease "$lease" >/dev/null 2>&1
    ios_acquire cl2 >/dev/null 2>&1
    sleep 1.2
    if sim_running && ! sim_frozen; then pass "a new lease on a UDID starts its own idle clock (not frozen 1 s after acquire)"; else fail "new lease inherited the old idle time"; fi
    teardown_idle_pool
}

test_command_for_one_device_leaves_the_other_alone() {
    IDLE_TWO=1 setup_idle_pool 2; start_watcher
    local other="BBBB2222-2222-2222-2222-222222222222"
    echo "$other" >> "$FAKE_SIM_DIR/known"
    "$IDLE_BIN/simslim" boot "$other"
    ios_acquire d1 >/dev/null 2>&1; ios_acquire d2 >/dev/null 2>&1
    local pa pb
    pa=$(sim_pid); pb=$(cat "$FAKE_SIM_DIR/$other.pid")
    wait_for '[[ "$(ps -o stat= -p "$pa")" == T* && "$(ps -o stat= -p "$pb")" == T* ]]' 12 || { fail "two devices: not both frozen"; teardown_idle_pool; return; }
    use_cmd "$IDLE_UDID" 4
    wait_for '[[ "$(ps -o stat= -p "$pa")" != T* ]]' 3 || { fail "command naming A did not wake A"; teardown_idle_pool; return; }
    sleep 1.5
    if [[ "$(ps -o stat= -p "$pb")" == T* ]]; then pass "a command naming one device wakes only that device"; else fail "a command naming A woke B"; fi
    wait "$USE_PID" 2>/dev/null
    "$IDLE_BIN/simslim" shutdown "$other"
    teardown_idle_pool
}

test_unaddressed_command_wakes_frozen_but_never_boots_off() {
    # Why: "adb shell" / "simctl ... booted" name no device, so they wake every frozen device of the platform; they must not
    # boot every shut-down one (9 GB each).
    unset SIM_POOL_IGNORE_UNADDRESSED
    setup_idle_pool 1 5; start_watcher
    local other="BBBB2222-2222-2222-2222-222222222222"
    echo "$other" >> "$FAKE_SIM_DIR/known"
    ios_acquire uone >/dev/null 2>&1
    python3 - "$AGENT_SIM_POOL_HOME" <<'PY'
import json, sys
from pathlib import Path
h = Path(sys.argv[1]); c = json.loads((h / "config.json").read_text())
c["devices"].append("BBBB2222-2222-2222-2222-222222222222")
(h / "config.json").write_text(json.dumps(c))
PY
    wait_for '[ ! -f "$FAKE_SIM_DIR/$IDLE_UDID.pid" ]' 14 || { fail "unaddressed test: A was not shut down"; teardown_idle_pool; return; }
    "$IDLE_BIN/simslim" boot "$other"
    ios_acquire utwo >/dev/null 2>&1
    local pb; pb=$(cat "$FAKE_SIM_DIR/$other.pid")
    wait_for '[[ "$(ps -o stat= -p "$pb")" == T* ]]' 10 || { fail "unaddressed test: B not frozen"; teardown_idle_pool; return; }
    bash -c 'sleep 3; true' xcrun simctl io booted screenshot /tmp/x.png & local u=$!
    wait_for '[[ "$(ps -o stat= -p "$pb")" != T* ]]' 3 && local woke=1 || local woke=0
    sleep 1
    wait "$u" 2>/dev/null
    local boots; boots=$(grep -c "^boot $IDLE_UDID" "$FAKE_SIM_DIR/calls.log")
    if [ "$woke" = 1 ] && [ "$boots" = 1 ]; then pass "an unaddressed simctl command wakes a frozen simulator and boots no shut-down one"; else fail "unaddressed wake wrong (woke=$woke boots of A=$boots)"; fi
    "$IDLE_BIN/simslim" shutdown "$other"
    export SIM_POOL_IGNORE_UNADDRESSED=1
    teardown_idle_pool
}

test_force_release_unregister_renew_resume_paused() {
    setup_idle_pool; start_watcher
    local out lease
    out=$(ios_acquire fr1 2>&1)
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1; sim_frozen || { fail "force-release test: not frozen"; teardown_idle_pool; return; }
    "$SIM_POOL" force-release --udid "$IDLE_UDID" --reason test >/dev/null 2>&1
    if sim_running && ! sim_frozen; then pass "force-release resumes a paused simulator"; else fail "force-release left the simulator frozen"; fi
    out=$(ios_acquire fr2 2>&1)
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1; sim_frozen || { fail "unregister test: not frozen"; teardown_idle_pool; return; }
    "$SIM_POOL" unregister --udid "$IDLE_UDID" >/dev/null 2>&1
    if sim_running && ! sim_frozen; then pass "unregister resumes a paused simulator"; else fail "unregister left the simulator frozen"; fi
    "$SIM_POOL" register --udid "$IDLE_UDID" >/dev/null 2>&1
    out=$(ios_acquire fr3 2>&1); lease=$(iosfield "$out" LEASE_ID)
    "$SIM_POOL" pause --udid "$IDLE_UDID" >/dev/null 2>&1; sim_frozen || { fail "renew test: not frozen"; teardown_idle_pool; return; }
    python3 - "$AGENT_SIM_POOL_HOME/leases/$IDLE_UDID.json" <<'PY'
import json, sys
from datetime import datetime, timedelta, timezone
p = sys.argv[1]; l = json.load(open(p))
l["expires_at"] = (datetime.now(timezone.utc) - timedelta(seconds=30)).replace(microsecond=0).isoformat()
json.dump(l, open(p, "w"))
PY
    "$SIM_POOL" renew --lease "$lease" >/dev/null 2>&1
    if sim_running && ! sim_frozen && [ ! -f "$AGENT_SIM_POOL_HOME/leases/$IDLE_UDID.json" ]; then pass "renew of an expired lease drops it and resumes the frozen simulator"; else fail "renew of an expired lease left the simulator frozen"; fi
    teardown_idle_pool
}

test_acquire_and_release
test_concurrent_clones_all_registered
test_clone_enables_photos
test_clone_source_prefers_smallest_template
test_full_clone_not_slimmed
test_missing_sim_gc
test_live_clone_survives_gc
test_busy_timeout
test_dead_pid_gc
test_ttl_reclaim
test_long_ttl_lease_not_corrupt
test_pid_alive_counts_other_users_process
test_parallel_acquire
test_no_create_in_script
test_ephemeral_when_busy
test_classify_use
test_agent_device_claim_maps_session
test_pause_resume_ios
test_release_gc_resume_paused_ios
test_ios_watcher_crash_recovers
test_ios_auto_pause_wake_and_no_idle
test_ios_auto_shutdown_and_boot_on_use
test_release_shuts_down_booted_clone
test_idle_clock_belongs_to_the_lease
test_command_for_one_device_leaves_the_other_alone
test_unaddressed_command_wakes_frozen_but_never_boots_off
test_force_release_unregister_renew_resume_paused

echo ""
echo "Tests passed: $TESTS_PASSED"
echo "Tests failed: $TESTS_FAILED"
if [ "$TESTS_FAILED" -gt 0 ]; then
    exit 1
fi
