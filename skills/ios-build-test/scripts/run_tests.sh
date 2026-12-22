#!/usr/bin/env bash

# Heavy: go through the hq queue when this Mac has one (no-op elsewhere; see hq_queue.sh).
_IBT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_IBT_DIR/hq_queue.sh" ]; then
    # shellcheck source=hq_queue.sh
    source "$_IBT_DIR/hq_queue.sh"
    ibt_hq_queue xcode "$_IBT_DIR/run_tests.sh" "$@"
fi

# When stdout is piped (e.g. `run_tests.sh | tail -30`), default block buffering
# hides all progress for minutes. Re-exec with line buffering when possible.
if [ -z "${IOS_BUILD_TEST_LINEBUFFER:-}" ] && [ ! -t 1 ]; then
    if command -v stdbuf >/dev/null 2>&1; then
        export IOS_BUILD_TEST_LINEBUFFER=1
        exec stdbuf -oL -eL bash "$0" "$@"
    fi
fi

set -euo pipefail

# Print progress; prefer /dev/tty when interactive so piped stdout still shows status.
progress() {
    if { echo "$@" >/dev/tty; } 2>/dev/null; then
        return 0
    fi
    echo "$@"
}

ROSETTA=false
ROSETTA_CLI=false
VERBOSE=false
SCHEME_FLAG=""
TEST_TYPE="all"
TEST_IDENTIFIER=""

while [[ $# -gt 0 ]]; do
    case $1 in
        --rosetta)
            ROSETTA_CLI=true
            shift
            ;;
        --verbose|-v)
            VERBOSE=true
            shift
            ;;
        --scheme)
            SCHEME_FLAG="$2"
            shift 2
            ;;
        unit|ui|all|single)
            TEST_TYPE="$1"
            shift
            if [ "$TEST_TYPE" = "single" ] && [ $# -gt 0 ]; then
                TEST_IDENTIFIER="$1"
                shift
            fi
            ;;
        *)
            echo "Unknown argument: $1"
            echo "Usage: $0 [--rosetta] [--verbose] [--scheme <name>] [unit|ui|all|single <target>]"
            exit 1
            ;;
    esac
done

if [ -f .env ]; then
    set -a
    # shellcheck source=/dev/null
    source .env
    set +a
fi

# Resolve Rosetta/x86_64 destination: CLI > .env > Podfile auto-detect.
# Prefer destination arch=x86_64 on a native (arm64) xcodebuild. Do NOT wrap
# xcodebuild in `arch -x86_64` — modern Xcode's CoreSimulator plugin is arm64-only
# and fails to load under Rosetta.
if [ "$ROSETTA_CLI" = true ]; then
    ROSETTA=true
else
    case "${ROSETTA:-false}" in
        true|TRUE|1|yes|YES) ROSETTA=true ;;
        *) ROSETTA=false ;;
    esac
    if [ "$ROSETTA" != true ] && [ -f Podfile ] \
        && grep -F "EXCLUDED_ARCHS[sdk=iphonesimulator*]" Podfile 2>/dev/null | grep -q "arm64"; then
        ROSETTA=true
    fi
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=resolve_simulator.sh
source "$SCRIPT_DIR/resolve_simulator.sh"
IOS_BUILD_TEST_SIM_POOL_ACQUIRED=0

WORKSPACE=$(find . -maxdepth 1 -name "*.xcworkspace" ! -name "Pods.xcworkspace" | head -n 1)
PROJECT=$(find . -maxdepth 1 -name "*.xcodeproj" ! -name "Pods.xcodeproj" | head -n 1)

if [ -n "$WORKSPACE" ]; then
    PROJECT_FILE="$WORKSPACE"
    PROJECT_FLAG="-workspace"
    PROJECT_NAME=$(basename "$WORKSPACE" .xcworkspace)
elif [ -n "$PROJECT" ]; then
    PROJECT_FILE="$PROJECT"
    PROJECT_FLAG="-project"
    PROJECT_NAME=$(basename "$PROJECT" .xcodeproj)
else
    echo "Error: No .xcworkspace or .xcodeproj found in current directory"
    exit 1
fi

if [ -n "$SCHEME_FLAG" ]; then
    SCHEME="$SCHEME_FLAG"
elif [ -n "${SCHEME:-}" ]; then
    : # Use SCHEME from .env
else
    ALL_SCHEMES=$(xcodebuild -list "$PROJECT_FLAG" "$PROJECT_FILE" 2>/dev/null | sed -n '/Schemes:/,/^$/p' | tail -n +2 | sed 's/^[[:space:]]*//' | grep -v '^$' || true)

    MATCHING_SCHEME=$(echo "$ALL_SCHEMES" | grep -i "^${PROJECT_NAME}$" || true)

    if [ -n "$MATCHING_SCHEME" ]; then
        SCHEME="$MATCHING_SCHEME"
    else
        FIRST_SCHEME=$(echo "$ALL_SCHEMES" | grep -v -i "pods" | head -n 1)
        if [ -n "$FIRST_SCHEME" ]; then
            SCHEME="$FIRST_SCHEME"
        else
            echo "Error: No scheme found. Please specify with --scheme or add SCHEME to .env"
            exit 1
        fi
    fi
fi

if ! ios_build_test_resolve_device_id; then
    exit 1
fi
ios_build_test_boot_simulator

DESTINATION="platform=iOS Simulator,id=$DEVICE_ID"

# Prefer destination arch=x86_64 on a native (arm64) xcodebuild. Do NOT wrap
# xcodebuild in `arch -x86_64` — modern Xcode's CoreSimulator plugin is arm64-only
# and fails to load under Rosetta.
if [ "$ROSETTA" = true ]; then
    DESTINATION="${DESTINATION},arch=x86_64"
fi

SIMULATOR_NAME=$(xcrun simctl list devices available -j 2>/dev/null | DEVICE_ID="$DEVICE_ID" python3 -c "
import json, os, sys
target = os.environ.get('DEVICE_ID', '')
for runtime, device_list in json.load(sys.stdin).get('devices', {}).items():
    for device in device_list:
        if device.get('udid') == target:
            print(device.get('name', 'unknown'))
            sys.exit(0)
print('unknown')
" || echo "unknown")

DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-.derivedData}"
mkdir -p "$DERIVED_DATA_PATH"

# Targets are only listed with -project, not -workspace
if [ -n "$PROJECT" ]; then
    ALL_TARGETS=$(xcodebuild -list -project "$PROJECT" 2>/dev/null | sed -n '/Targets:/,/^$/p' | tail -n +2 | sed 's/^[[:space:]]*//' | grep -v '^$' || true)
else
    ALL_TARGETS=$(xcodebuild -list "$PROJECT_FLAG" "$PROJECT_FILE" 2>/dev/null | sed -n '/Targets:/,/^$/p' | tail -n +2 | sed 's/^[[:space:]]*//' | grep -v '^$' || true)
fi

UNIT_TARGETS=$(echo "$ALL_TARGETS" | grep -E "Tests$" | grep -v "UITests" || true)
UI_TARGETS=$(echo "$ALL_TARGETS" | grep -E "UITests$" || true)

run_tests() {
    local target="$1"
    local name="$2"

    mkdir -p .test_logs
    log_file=".test_logs/${target////_}_$(date +%Y%m%d_%H%M%S).log"
    local start_epoch
    start_epoch=$(date +%s)

    progress ""
    progress "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    progress "iOS tests — xcodebuild (via ios-build-test run_tests.sh)"
    progress "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    progress "  Target:      $target ($name)"
    progress "  Project:     $PROJECT_FILE ($PROJECT_FLAG)"
    progress "  Scheme:      $SCHEME"
    progress "  Simulator:   ${SIMULATOR_NAME} (${DEVICE_ID})"
    progress "  Destination: $DESTINATION"
    progress "  DerivedData: $DERIVED_DATA_PATH"
    if [ "$ROSETTA" = true ]; then
        progress "  Mode:        x86_64 destination (native xcodebuild)"
    fi
    progress "  Log file:    $log_file"
    progress ""
    if [ "$VERBOSE" = true ]; then
        progress "Verbose mode: xcodebuild output streams below and is saved to the log."
    else
        progress "Quiet mode: xcodebuild output goes only to the log file."
        progress "            Pass --verbose to stream live output to the terminal."
    fi
    progress ""
    progress "⏳ Tests in progress — typically 1–3 minutes (first run may take longer)."
    progress "   Wait until this script exits and prints ✓ or ✗ for this target."
    progress "   Do not pipe to tail; it hides progress unless /dev/tty is available."
    progress "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    progress ""

    # xcodebuild has no flag to disable its built-in "Restarting after unexpected
    # exit, crash, or test timeout" relaunch loop. We handle that below by killing
    # xcodebuild's process group the moment a crash marker shows up in the log.
    # (Don't add -test-iterations 1 — xcodebuild rejects values < 2.)
    TEST_CMD=(xcodebuild test "$PROJECT_FLAG" "$PROJECT_FILE" -scheme "$SCHEME" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" -only-testing:"$target"
        -test-timeouts-enabled YES
        -default-test-execution-time-allowance "${TEST_TIMEOUT_SECS:-60}"
        -maximum-test-execution-time-allowance "${TEST_TIMEOUT_SECS:-60}")
    # A single hung test (e.g. StoreKitTest failing to start in the simulator) used to block the
    # run forever; the per-test allowance above turns it into a failure. Override: TEST_TIMEOUT_SECS=120.

    # Markers that mean "the test process died, stop waiting for xcodebuild to
    # finish on its own." Kept narrow on purpose: only signatures that
    # unambiguously indicate a crashed xctest process (not assertion failures,
    # which xcodebuild handles normally).
    # Keep in sync with CRASH_PATTERNS below for memory/signal crashes. Anything
    # that means "xctest is dead, xcodebuild is about to relaunch or hang" goes
    # here so the live watcher can SIGTERM the process group immediately rather
    # than waiting minutes for xcodebuild to give up.
    EARLY_KILL_PATTERNS='Restarting after unexpected exit, crash, or test timeout|__BUG_IN_CLIENT_OF_LIBMALLOC|malloc: \*\*\* error|pointer being freed was not allocated|Crashed Thread:|Exception Type:[[:space:]]+EXC_|EXC_BAD_ACCESS|EXC_CRASH|SIGABRT|SIGSEGV|SIGBUS|SIGILL|Message from debugger: killed|terminating with uncaught exception|NSInternalInconsistencyException'

    : > "$log_file"

    set +e
    # Launch xcodebuild in its own process group so we can signal the whole tree
    # (xcodebuild → xctest → testmanagerd helpers) at once. macOS bash has no
    # `setsid`, but `set -m` (job control) puts each backgrounded job in its own
    # process group with the job's pid as the pgid — exactly what we need.
    set -m
    "${TEST_CMD[@]}" >"$log_file" 2>&1 &
    local xcb_pid=$!
    set +m

    # Watch the log live. As soon as a crash marker shows up, kill the whole
    # xcodebuild process group so we don't sit through its automatic relaunch.
    local crash_detected=0
    (
        tail -n +1 -F "$log_file" 2>/dev/null | while IFS= read -r line; do
            if echo "$line" | grep -qE "$EARLY_KILL_PATTERNS"; then
                # Touch a sentinel the parent shell can see; the parent owns
                # the actual kill (subshell can't signal sibling cleanly).
                : > "${log_file}.crash"
                exit 0
            fi
            # Stop tailing once xcodebuild has exited and log is stable.
            if ! kill -0 "$xcb_pid" 2>/dev/null; then
                exit 0
            fi
        done
    ) >/dev/null 2>&1 &
    # The watcher must not inherit our stdout: its `tail -F` outlives the subshell
    # and, when this script is piped (`| tail`), keeps the pipe open so the reader
    # never sees EOF and the command hangs after the tests already finished.
    local tail_pid=$!

    # Poll: either xcodebuild finishes naturally, or the watcher drops a
    # sentinel signalling a crash. Cheap loop, no extra deps.
    #
    # After tests finish, xcodebuild may block up to 600s on `simctl diagnose`
    # collecting simulator logs (especially on failure). The test log already
    # has pass/fail details, so kill diagnose after a short grace period.
    local last_heartbeat=0
    local tests_done=0
    local tests_done_at=0
    while kill -0 "$xcb_pid" 2>/dev/null; do
        if [ "$tests_done" -eq 0 ] && grep -qE "Test Suite 'All tests' (passed|failed)|\*\* TEST (SUCCEEDED|FAILED) \*\*" "$log_file" 2>/dev/null; then
            tests_done=1
            tests_done_at=$(date +%s)
        fi
        if [ "$tests_done" -eq 1 ]; then
            local since_done=$(( $(date +%s) - tests_done_at ))
            if [ "$since_done" -ge 15 ]; then
                pkill -TERM -f "simctl diagnose.*${DEVICE_ID}" 2>/dev/null || true
            fi
            if [ "$since_done" -ge 30 ]; then
                pkill -KILL -f "simctl diagnose" 2>/dev/null || true
            fi
        fi
        if [ -e "${log_file}.crash" ]; then
            crash_detected=1
            # TERM the process group, then escalate.
            kill -TERM "-$xcb_pid" 2>/dev/null || kill -TERM "$xcb_pid" 2>/dev/null || true
            sleep 2
            kill -KILL "-$xcb_pid" 2>/dev/null || kill -KILL "$xcb_pid" 2>/dev/null || true
            # Belt-and-suspenders: stragglers that escaped the group.
            pkill -KILL -f "xctest|testmanagerd" 2>/dev/null || true
            break
        fi
        local now elapsed
        now=$(date +%s)
        elapsed=$((now - start_epoch))
        if [ $((now - last_heartbeat)) -ge 30 ]; then
            progress "⏳ Still running (${elapsed}s elapsed) — log: $log_file"
            last_heartbeat=$now
        fi
        sleep 1
    done

    wait "$xcb_pid" 2>/dev/null
    local exit_code=$?
    pkill -P "$tail_pid" 2>/dev/null || true # the watcher's `tail -F`
    kill "$tail_pid" 2>/dev/null || true
    wait "$tail_pid" 2>/dev/null || true
    rm -f "${log_file}.crash"

    if [ "$crash_detected" -eq 1 ] && [ "$exit_code" -eq 0 ]; then
        exit_code=1
    fi

    output=$(cat "$log_file")
    if [ "$VERBOSE" = true ]; then
        # Surface the captured output to the terminal, matching prior `tee` behavior.
        printf '%s\n' "$output"
    fi
    set -e

    local elapsed_total=$(( $(date +%s) - start_epoch ))
    local elapsed_min=$(( elapsed_total / 60 ))
    local elapsed_sec=$(( elapsed_total % 60 ))

    progress "Log saved to: $log_file (${elapsed_min}m ${elapsed_sec}s)"

    if echo "$output" | grep -q "BUILD FAILED\|fatal error:\|error:.*\.swift\|Build input file cannot be found\|Compilation failed"; then
        echo "💥 $name: Build failed"
        echo ""
        echo "🔥 Build Errors:"
        echo "$output" | grep -E "error:.*\.swift|fatal error:|Build input file cannot be found|.*\.swift:[0-9]+:[0-9]+: error:" | head -15 | sed 's/^/   /'
        echo ""
        echo "📋 Build Output (last 20 lines):"
        echo "$output" | tail -20 | sed 's/^/   /'
        return 1
    fi

    if echo "$output" | grep -q "Unable to find a destination\|does not contain a scheme"; then
        echo "💥 $name: Configuration error"
        echo ""
        echo "🔧 Configuration Issues:"
        echo "$output" | grep -E "Unable to find a destination|does not contain a scheme" | sed 's/^/   /'
        return 1
    fi

    # Crash detection: surface Swift runtime crashes (assertionFailure / fatalError /
    # preconditionFailure), memory corruption, signal crashes, and unexpected-exit
    # restarts. xcodebuild may keep going and report pass/fail counts that look fine,
    # or exit 0 entirely, so we scan the raw output for crash signatures and treat
    # any hit as a test failure regardless of xcodebuild's own exit code.
    #
    # Exclude host-app bootstrap noise: xcodebuild often logs "Test crashed with signal
    # kill before establishing connection" for the app host while the xctest bundle still
    # runs and ends with ** TEST SUCCEEDED **.
    CRASH_PATTERNS="Fatal error:|precondition failed:|Swift/[A-Za-z]+\.swift:[0-9]+: Fatal error|Restarting after unexpected exit, crash, or test timeout|Test crashed|test process .* (crashed|exited)|EXC_BAD_ACCESS|EXC_BAD_INSTRUCTION|EXC_CRASH|EXC_RESOURCE|SIGABRT|SIGKILL|SIGSEGV|SIGBUS|SIGILL|terminating with uncaught exception|NSInternalInconsistencyException|libsystem_kernel.*__pthread_kill|Thread [0-9]+ [Cc]rashed|Crashed Thread:|Exception Type:[[:space:]]+EXC_|received signal SIG[A-Z]+|caught signal SIG[A-Z]+|malloc:.*error|pointer being freed was not allocated|__BUG_IN_CLIENT_OF_LIBMALLOC|__deallocating_deinit|RESOLVER:.*not resolved|Message from debugger: killed"
    CRASH_IGNORE_PATTERNS="\[Crashlytics\]|non-Crashlytics handler|GADRegisterSignalHandlers|will interfere with reporting|before establishing connection|Early unexpected exit, operation never finished bootstrapping|operation never finished bootstrapping"

    crash_lines=$(echo "$output" | grep -nE "$CRASH_PATTERNS" \
        | grep -vE "$CRASH_IGNORE_PATTERNS" \
        || true)

    final_test_banner=$(echo "$output" | grep -E '\*\* TEST (SUCCEEDED|FAILED) \*\*' | tail -1 || true)
    if [ -n "$crash_lines" ] && echo "$final_test_banner" | grep -q "TEST SUCCEEDED"; then
        if echo "$output" | grep -qE '✔ Test run with [0-9]+ tests.*passed|Test Case .* passed'; then
            crash_lines=""
        fi
    fi

    if [ -n "$crash_lines" ]; then
        # ANSI red for visibility (gracefully ignored if terminal doesn't support color)
        RED=$'\033[1;31m'
        RESET=$'\033[0m'
        echo ""
        echo "${RED}========================================${RESET}"
        echo "${RED}=== TEST PROCESS CRASHED ===${RESET}"
        echo "${RED}========================================${RESET}"
        echo "💥 $name: Test process crashed (xcodebuild exit=$exit_code)"
        echo ""
        echo "🔥 Crash Signatures (first 15):"
        echo "$crash_lines" | head -15 | sed 's/^/   /'

        # Extract crashing test from "Restarting after unexpected exit, crash, or
        # test timeout in <TestClass>.<testMethod>()" — the most reliable signal.
        crashing_tests=$(echo "$output" \
            | grep -oE "Restarting after unexpected exit, crash, or test timeout in [^[:space:]]+(\.[^[:space:]]+)?" \
            | sed 's/Restarting after unexpected exit, crash, or test timeout in //' \
            | sort -u)
        # Also catch "<TestClass>.<testMethod>() ... crashed" style lines
        crashing_methods=$(echo "$output" \
            | grep -oE "[A-Za-z_][A-Za-z0-9_]*\.[A-Za-z_][A-Za-z0-9_]*\(\)[^[:space:]]* (crashed|failed to terminate)" \
            | sort -u)
        if [ -n "$crashing_tests" ] || [ -n "$crashing_methods" ]; then
            echo ""
            echo "💀 Crashing test(s):"
            [ -n "$crashing_tests" ]   && echo "$crashing_tests"   | sed 's/^/   - /'
            [ -n "$crashing_methods" ] && echo "$crashing_methods" | sed 's/^/   - /'
        fi

        fatal_msgs=$(echo "$output" | grep -E "Fatal error:|precondition failed:|NSInternalInconsistencyException|pointer being freed was not allocated|__BUG_IN_CLIENT_OF_LIBMALLOC|malloc:.*error|Exception Type:|Crashed Thread:" | head -8)
        if [ -n "$fatal_msgs" ]; then
            echo ""
            echo "📍 Fatal messages:"
            echo "$fatal_msgs" | sed 's/^/   /'
        fi

        # Show ~30 lines of context around the first crash marker — useful for
        # seeing the top of a backtrace when xcodebuild interleaves it inline.
        first_crash_line=$(echo "$crash_lines" | head -1 | cut -d: -f1)
        if [ -n "$first_crash_line" ] && [[ "$first_crash_line" =~ ^[0-9]+$ ]]; then
            start=$(( first_crash_line > 5 ? first_crash_line - 5 : 1 ))
            end=$(( first_crash_line + 25 ))
            echo ""
            echo "🧵 Context around first crash marker (lines ${start}-${end}):"
            echo "$output" | sed -n "${start},${end}p" | sed 's/^/   /'
        fi

        # Surface xcresult bundle (if xcodebuild emitted one) and the macOS
        # DiagnosticReports directory — the OS dumps a full .ips crash report
        # there for xctest process aborts (e.g. malloc bug) that xcodebuild
        # itself doesn't capture.
        xcresult_path=$(echo "$output" | grep -oE '/[^[:space:]]+\.xcresult' | tail -1)
        if [ -n "$xcresult_path" ]; then
            echo ""
            echo "📦 xcresult bundle: $xcresult_path"
        fi
        echo ""
        echo "🩺 Look for a recent xctest crash report in:"
        echo "   ~/Library/Logs/DiagnosticReports/"
        echo "   (hint: ls -t ~/Library/Logs/DiagnosticReports/ | head -5)"

        echo ""
        echo "📋 Full log: $log_file"
        echo "${RED}========================================${RESET}"
        # Force non-zero return even if xcodebuild itself returned 0
        return 1
    fi

    # Counts both frameworks and fails on any failure either one, or xcodebuild,
    # reports. See parse_results.py (tests: ../tests/run_tests.sh).
    python3 -I "$SCRIPT_DIR/parse_results.py" "$log_file" "$exit_code" "$name"
}

overall_failures=0

if [ "$TEST_TYPE" = "single" ]; then
    if [ -z "$TEST_IDENTIFIER" ]; then
        echo "Error: single test type requires a test target name"
        echo "Usage: $0 single <target>"
        exit 1
    fi

    run_tests "$TEST_IDENTIFIER" "Single Test Target" || overall_failures=1
elif [ "$TEST_TYPE" = "unit" ]; then
    if [ -z "$UNIT_TARGETS" ]; then
        echo "⚠️ No unit test targets found"
        echo "   Available targets: $(echo "$ALL_TARGETS" | tr '\n' ' ')"
        exit 1
    fi

    while IFS= read -r target; do
        if [ -n "$target" ]; then
            run_tests "$target" "Unit Tests" || overall_failures=1
        fi
    done <<< "$UNIT_TARGETS"
elif [ "$TEST_TYPE" = "ui" ]; then
    if [ -z "$UI_TARGETS" ]; then
        echo "⚠️ No UI test targets found"
        echo "   Available targets: $(echo "$ALL_TARGETS" | tr '\n' ' ')"
        exit 1
    fi

    while IFS= read -r target; do
        if [ -n "$target" ]; then
            run_tests "$target" "UI Tests" || overall_failures=1
        fi
    done <<< "$UI_TARGETS"
else
    if [ -n "$UNIT_TARGETS" ]; then
        while IFS= read -r target; do
            if [ -n "$target" ]; then
                run_tests "$target" "Unit Tests" || overall_failures=1
            fi
        done <<< "$UNIT_TARGETS"
    fi

    if [ -n "$UI_TARGETS" ]; then
        while IFS= read -r target; do
            if [ -n "$target" ]; then
                run_tests "$target" "UI Tests" || overall_failures=1
            fi
        done <<< "$UI_TARGETS"
    fi

    if [ -z "$UNIT_TARGETS" ] && [ -z "$UI_TARGETS" ]; then
        echo "⚠️ No test targets found"
        echo "   Available targets: $(echo "$ALL_TARGETS" | tr '\n' ' ')"
        exit 1
    fi
fi

echo ""
echo "=================="
if [ $overall_failures -eq 0 ]; then
    echo "🎉 All tests passed!"
else
    echo "💥 Some tests failed!"
fi
echo "=================="

exit $overall_failures
