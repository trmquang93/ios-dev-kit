#!/usr/bin/env bash
# Regression tests for the test gate: scripts/run_tests.sh runs for real against
# a stub xcodebuild that replays a log, so no Xcode or simulator is touched.
#
#   tests/run_tests.sh                      synthetic cases
#   tests/run_tests.sh replay <log> <exit>  run the gate on a saved log
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# A dev Mac may run hq: the cases below must not queue real jobs. The hq cases switch it back on with a stub hq.
export IOS_BUILD_TEST_NO_HQ=1
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ibt-tests.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/project/App.xcodeproj"

cat >"$WORK/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "-list" ]; then
    printf '    Targets:\n        App\n        AppTests\n\n    Schemes:\n        App\n\n'
    exit 0
fi
printf '%s\n' "$*" >>"${STUB_ARGS:-/dev/null}"
cat "$STUB_LOG"
exit "$STUB_EXIT"
STUB
# sim-pool and simslim only record that they were called: build.sh must not need them.
cat >"$WORK/bin/sim-pool" <<'STUB'
#!/usr/bin/env bash
echo "sim-pool $*" >>"$STUB_CALLS"
printf 'LEASE_ID=L1\nUDID=STUB\nEPHEMERAL=false\n'
STUB
cat >"$WORK/bin/simslim" <<'STUB'
#!/usr/bin/env bash
echo "simslim $*" >>"$STUB_CALLS"
STUB
cat >"$WORK/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
echo '{"devices":{"iOS":[{"udid":"STUB","name":"Stub","isAvailable":true}]}}'
STUB
# pkill is stubbed so a replayed log can never kill another session's test run.
printf '#!/usr/bin/env bash\nexit 0\n' >"$WORK/bin/pkill.stub"
cp "$WORK/bin/pkill.stub" "$WORK/bin/pkill"
chmod +x "$WORK/bin/"*

gate() { # <log> <xcodebuild exit>
    (cd "$WORK/project" && env PATH="$WORK/bin:$PATH" STUB_LOG="$1" STUB_EXIT="$2" \
        DEVICE_ID=STUB SIMSLIM_SKIP_BOOT=1 AGENT_SIM_POOL_HOME="$WORK/pool" \
        "$ROOT/scripts/run_tests.sh" --scheme App unit </dev/null 2>&1)
}

if [ "${1:-}" = "replay" ]; then
    log="$WORK/fixture.log"
    cp "$2" "$log"
    gate "$log" "$3"
    status=$?
    echo "EXIT=$status"
    exit "$status"
fi

failures=0
check() { # <name> <xcodebuild exit> <expected exit> <expected text>... ; log on stdin
    local name="$1" xc="$2" want="$3" out status text
    shift 3
    cat >"$WORK/case.log"
    out=$(gate "$WORK/case.log" "$xc")
    status=$?
    for text in "$@"; do
        if ! grep -qF -- "$text" <<<"$out"; then
            status="missing '$text'"
            break
        fi
    done
    if [ "$status" = "$want" ]; then
        echo "ok   $name"
    else
        echo "FAIL $name (want exit $want, got $status)"
        sed 's/^/     /' <<<"$out"
        failures=$((failures + 1))
    fi
}

check "XCTest failure with skipped tests is red" 65 1 \
    "5 tests - 3 passed, 1 failed, 1 skipped" "- -[AppTests.A testBad]" "boom (A.swift:7)" <<'LOG'
Test Suite 'All tests' started at 2026-01-01 00:00:00.000.
/p/A.swift:7: error: -[AppTests.A testBad] : boom
Test Case '-[AppTests.A testBad]' failed (0.1 seconds).
Test Suite 'B' passed at 2026-01-01 00:00:00.000.
	 Executed 4 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds
Test Suite 'All tests' failed at 2026-01-01 00:00:00.000.
	 Executed 5 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.1 (0.1) seconds

Failing tests:
	A.testBad()

** TEST FAILED **
LOG

check "XCTest failure beside passing Swift Testing is red" 65 1 \
    "14 tests - 13 passed, 1 failed" "XCTest: 10 tests - 9 passed, 1 failed" \
    "Swift Testing: 4 tests - 4 passed, 0 failed" "- -[AppTests.A testBad]" <<'LOG'
Test Case '-[AppTests.A testBad]' failed (0.1 seconds).
Test Suite 'All tests' failed at 2026-01-01 00:00:00.000.
	 Executed 10 tests, with 3 failures (0 unexpected) in 0.1 (0.1) seconds
✔ Test run with 4 tests in 1 suites passed after 0.001 seconds.
** TEST FAILED **
LOG

check "Swift Testing failure beside passing XCTest is red" 65 1 \
    "12 tests - 11 passed, 1 failed" '- "adds up"' "Expectation failed: (a → 1) == 2" <<'LOG'
Test Suite 'All tests' passed at 2026-01-01 00:00:00.000.
	 Executed 7 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds
✘ Test "adds up" recorded an issue at B.swift:3:5: Expectation failed: (a → 1) == 2
✘ Test "adds up" recorded an issue at B.swift:4:5: Expectation failed: false
✘ Test "adds up" failed after 0.001 seconds with 2 issues.
✘ Suite "Sums" failed after 0.001 seconds with 2 issues.
✘ Test run with 5 tests in 1 suites failed after 0.001 seconds with 2 issues.
** TEST FAILED **
LOG

check "both frameworks passing is green with a combined total" 0 0 \
    "11 tests - 10 passed, 0 failed, 1 skipped" "All tests passed!" <<'LOG'
Test Suite 'Selected tests' passed at 2026-01-01 00:00:00.000.
	 Executed 7 tests, with 1 test skipped and 0 failures (0 unexpected) in 0.1 (0.1) seconds
✔ Test run with 4 tests passed after 0.001 seconds with 1 known issue.
** TEST SUCCEEDED **
LOG

check "parallel testing output is counted and failures listed" 65 1 \
    "2 tests - 1 passed, 1 failed" "- A.testBad()" <<'LOG'
Test case 'A.testGood()' passed on 'Clone 1 of iPhone - App (1)' (0.001 seconds)
Test case 'A.testBad()' failed on 'Clone 1 of iPhone - App (1)' (0.001 seconds)
** TEST FAILED **
LOG

check "xcodebuild failing with no failed test is red" 65 1 \
    "No failed test identified (xcodebuild exit=65)" <<'LOG'
Test Suite 'All tests' passed at 2026-01-01 00:00:00.000.
	 Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.1) seconds
** TEST FAILED **
LOG

# build.sh: a plain compile uses the generic destination and never touches a simulator.
build() { # <xcodebuild exit> <extra env as NAME=value>... -- <build.sh args>... ; log on stdin
    local xc="$1"; shift
    local envs=()
    while [ "$1" != "--" ]; do envs+=("$1"); shift; done
    shift
    cat >"$WORK/build.log"
    rm -f "$WORK/calls.log" "$WORK/xcargs.log"
    : >"$WORK/calls.log"
    : >"$WORK/xcargs.log"
    BUILD_OUT=$(cd "$WORK/project" && rm -rf .build_logs && env PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/build.log" \
        STUB_EXIT="$xc" STUB_ARGS="$WORK/xcargs.log" STUB_CALLS="$WORK/calls.log" \
        SIM_POOL_CLI="$WORK/bin/sim-pool" AGENT_SIM_POOL_HOME="$WORK/pool" \
        ${envs[@]+"${envs[@]}"} "$ROOT/scripts/build.sh" --scheme App "$@" </dev/null 2>&1)
    BUILD_STATUS=$?
    BUILD_CALLS=$(cat "$WORK/calls.log")
    BUILD_XCARGS=$(cat "$WORK/xcargs.log")
    BUILD_SESSION_FILE=$(cd "$WORK/project" && ls .build_logs/.sim-pool-session.env 2>/dev/null)
}

expect() { # <name> <ok: 0 = pass> [detail]
    if [ "$2" = 0 ]; then
        echo "ok   $1"
    else
        echo "FAIL $1"
        [ -n "${3:-}" ] && sed 's/^/     /' <<<"$3"
        failures=$((failures + 1))
    fi
}
has() { grep -qF -- "$2" <<<"$1"; }

OK_LOG='** BUILD SUCCEEDED **'
ERR_LOG='/p/A.swift:3:5: error: cannot find x in scope
** BUILD FAILED **'

build 0 -- <<<"$OK_LOG"
expect "build.sh default: succeeds" "$BUILD_STATUS" "$BUILD_OUT"
expect "build.sh default: never calls sim-pool or simslim" "$([ -z "$BUILD_CALLS" ] && echo 0 || echo 1)" "$BUILD_CALLS"
expect "build.sh default: writes no session file" "$([ -z "$BUILD_SESSION_FILE" ] && echo 0 || echo 1)" "$BUILD_SESSION_FILE"
has "$BUILD_XCARGS" "-destination generic/platform=iOS Simulator"; expect "build.sh default: generic simulator destination" "$?" "$BUILD_XCARGS"
has "$BUILD_XCARGS" "ONLY_ACTIVE_ARCH=YES"; expect "build.sh default: pins one arch" "$?" "$BUILD_XCARGS"
has "$BUILD_XCARGS" "ARCHS=arm64" || has "$BUILD_XCARGS" "ARCHS=x86_64"; expect "build.sh default: ARCHS is the host arch" "$?" "$BUILD_XCARGS"

build 0 -- --rosetta <<<"$OK_LOG"
has "$BUILD_XCARGS" "ARCHS=x86_64"; expect "build.sh --rosetta: generic build pins x86_64" "$?" "$BUILD_XCARGS"
expect "build.sh --rosetta: still no sim-pool call" "$([ -z "$BUILD_CALLS" ] && echo 0 || echo 1)" "$BUILD_CALLS"

build 65 -- <<<"$ERR_LOG"
expect "build.sh default: compile error exits 1" "$([ "$BUILD_STATUS" = 1 ] && echo 0 || echo 1)" "$BUILD_OUT"
has "$BUILD_OUT" "/p/A.swift:3:5: error: cannot find x in scope"; expect "build.sh default: error line is printed" "$?" "$BUILD_OUT"
has "$BUILD_OUT" "Next steps:"; expect "build.sh default: Next steps block is printed" "$?" "$BUILD_OUT"

build 0 -- <<<'/p/A.swift:3:5: error: hidden
** BUILD SUCCEEDED **'
expect "build.sh default: error with exit 0 is still red" "$([ "$BUILD_STATUS" = 1 ] && echo 0 || echo 1)" "$BUILD_OUT"

build 0 -- --device <<<"$OK_LOG"
expect "build.sh --device: succeeds" "$BUILD_STATUS" "$BUILD_OUT"
has "$BUILD_CALLS" "sim-pool acquire"; expect "build.sh --device: leases through sim-pool" "$?" "$BUILD_CALLS"
has "$BUILD_CALLS" "simslim boot STUB"; expect "build.sh --device: boots the leased simulator" "$?" "$BUILD_CALLS"
has "$BUILD_XCARGS" "-destination platform=iOS Simulator,id=STUB"; expect "build.sh --device: concrete destination" "$?" "$BUILD_XCARGS"
has "$BUILD_XCARGS" "ARCHS=" ; expect "build.sh --device: no arch override" "$([ $? = 0 ] && echo 1 || echo 0)" "$BUILD_XCARGS"

build 0 DEVICE_ID=STUB SIMSLIM_SKIP_BOOT=1 -- <<<"$OK_LOG"
has "$BUILD_XCARGS" "-destination platform=iOS Simulator,id=STUB"; expect "build.sh with DEVICE_ID exported: concrete destination" "$?" "$BUILD_XCARGS"
expect "build.sh with DEVICE_ID exported: no new lease" "$([ -z "$BUILD_CALLS" ] && echo 0 || echo 1)" "$BUILD_CALLS"

# hq queue: on a Mac with hq the scripts re-run themselves through `hq run`; everywhere else they run directly.
mkdir -p "$WORK/hqbin" "$WORK/hqhome"
cat >"$WORK/hqbin/hq" <<'STUB'
#!/usr/bin/env bash
# stands in for hq: records the call, then runs the command like hostd does (HQ_JOB set) and returns its exit code
echo "hq $*" >>"$STUB_HQ_CALLS"
[ "$1" = run ] || exit 78
while [ "$1" != "--" ]; do shift; done
shift
HQ_JOB=1 exec "$@"
STUB
chmod +x "$WORK/hqbin/hq"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$WORK/hqhome/hostd.sock"
HQ_ON=(IOS_BUILD_TEST_NO_HQ=0 HQ_BIN="$WORK/hqbin/hq" HQ_HOME="$WORK/hqhome" STUB_HQ_CALLS="$WORK/hq.log")
hq_calls() { cat "$WORK/hq.log" 2>/dev/null; }

: >"$WORK/hq.log"
build 0 "${HQ_ON[@]}" -- <<<"$OK_LOG"
expect "hq: a passing build through the queue exits 0" "$BUILD_STATUS" "$BUILD_OUT"
has "$(hq_calls)" "hq run --kind xcode --agent project --wait 3h --timeout 2h -- bash $ROOT/scripts/build.sh --scheme App"; expect "hq: build.sh goes through hq run as an xcode job, with its own arguments" "$?" "$(hq_calls)"
has "$BUILD_OUT" "Build succeeded"; expect "hq: the build ran inside the job and printed its result" "$?" "$BUILD_OUT"
[ "$(hq_calls | wc -l | tr -d ' ')" = 1 ]; expect "hq: queued exactly once, no nested queueing" "$?" "$(hq_calls)"

: >"$WORK/hq.log"
build 65 "${HQ_ON[@]}" -- <<<"$ERR_LOG"
expect "hq: a failing build through the queue exits 1" "$([ "$BUILD_STATUS" = 1 ] && echo 0 || echo 1)" "$BUILD_OUT"
has "$BUILD_OUT" "/p/A.swift:3:5: error: cannot find x in scope"; expect "hq: the error summary still reaches the caller" "$?" "$BUILD_OUT"

: >"$WORK/hq.log"
build 0 "${HQ_ON[@]}" HQ_JOB=77 -- <<<"$OK_LOG"
expect "hq: inside a job (HQ_JOB set) it runs directly" "$BUILD_STATUS" "$BUILD_OUT"
[ -z "$(hq_calls)" ]; expect "hq: inside a job it never calls hq again" "$?" "$(hq_calls)"

: >"$WORK/hq.log"
build 0 "${HQ_ON[@]}" HQ_HOME="$WORK/no-hostd" -- <<<"$OK_LOG"
expect "hq: hostd down (no socket) runs directly and passes" "$BUILD_STATUS" "$BUILD_OUT"
[ -z "$(hq_calls)" ]; expect "hq: hostd down never calls hq" "$?" "$(hq_calls)"
! has "$BUILD_OUT" "hq:"; expect "hq: hostd down prints nothing about hq (Dev1 and CI have none)" "$?" "$BUILD_OUT"

: >"$WORK/hq.log"
build 0 "${HQ_ON[@]}" HQ_BIN="$WORK/missing/hq" PATH="$WORK/bin:/usr/bin:/bin" -- <<<"$OK_LOG"
expect "hq: no hq binary runs directly and passes" "$BUILD_STATUS" "$BUILD_OUT"
[ -z "$(hq_calls)" ]; expect "hq: no hq binary, nothing queued" "$?" "$(hq_calls)"

: >"$WORK/hq.log"
build 0 "${HQ_ON[@]}" IOS_BUILD_TEST_NO_HQ=1 -- <<<"$OK_LOG"
[ -z "$(hq_calls)" ]; expect "hq: IOS_BUILD_TEST_NO_HQ=1 opts out" "$?" "$(hq_calls)"

: >"$WORK/hq.log"
out=$(cd "$WORK/project" && env PATH="$WORK/bin:$PATH" STUB_LOG="$WORK/case.log" STUB_EXIT=0 DEVICE_ID=STUB SIMSLIM_SKIP_BOOT=1 \
    AGENT_SIM_POOL_HOME="$WORK/pool" "${HQ_ON[@]}" "$ROOT/scripts/run_tests.sh" --scheme App unit </dev/null 2>&1)
status=$?
has "$(hq_calls)" "hq run --kind xcode --agent project --wait 3h --timeout 2h -- bash $ROOT/scripts/run_tests.sh --scheme App unit"; expect "hq: run_tests.sh goes through hq run as an xcode job" "$?" "$(hq_calls)"
[ "$(hq_calls | wc -l | tr -d ' ')" = 1 ]; expect "hq: run_tests.sh queued exactly once (also after its stdbuf re-exec)" "$?" "$(hq_calls)"

# hostd died after the socket check: `hq run` runs the command directly, WITHOUT HQ_JOB. The script must not queue itself again (it did: endless loop).
mkdir -p "$WORK/hqdown"
cat >"$WORK/hqdown/hq" <<'STUB'
#!/usr/bin/env bash
echo "hq $*" >>"$STUB_HQ_CALLS"
[ "$(wc -l <"$STUB_HQ_CALLS")" -le 3 ] || { echo "hq stub: called again and again" >&2; exit 99; }
while [ "$1" != "--" ]; do shift; done
shift
exec "$@"
STUB
chmod +x "$WORK/hqdown/hq"
: >"$WORK/hq.log"
build 0 IOS_BUILD_TEST_NO_HQ=0 HQ_BIN="$WORK/hqdown/hq" HQ_HOME="$WORK/hqhome" STUB_HQ_CALLS="$WORK/hq.log" -- <<<"$OK_LOG"
expect "hq: hq run falling back to a direct run still builds and passes" "$BUILD_STATUS" "$BUILD_OUT"
[ "$(hq_calls | wc -l | tr -d ' ')" = 1 ]; expect "hq: a direct fallback does not queue itself again" "$?" "$(hq_calls)"

echo
if [ "$failures" -eq 0 ]; then echo "All gate tests passed"; else echo "$failures gate test(s) failed"; fi
exit $((failures > 0))
