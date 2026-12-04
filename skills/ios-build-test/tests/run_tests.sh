#!/usr/bin/env bash
# Regression tests for the test gate: scripts/run_tests.sh runs for real against
# a stub xcodebuild that replays a log, so no Xcode or simulator is touched.
#
#   tests/run_tests.sh                      synthetic cases
#   tests/run_tests.sh replay <log> <exit>  run the gate on a saved log
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ibt-tests.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/project/App.xcodeproj"

cat >"$WORK/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "-list" ]; then
    printf '    Targets:\n        App\n        AppTests\n\n    Schemes:\n        App\n\n'
    exit 0
fi
cat "$STUB_LOG"
exit "$STUB_EXIT"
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

echo
if [ "$failures" -eq 0 ]; then echo "All gate tests passed"; else echo "$failures gate test(s) failed"; fi
exit $((failures > 0))
