#!/usr/bin/env bash
set -euo pipefail

# Heavy: go through the hq queue when this Mac has one (no-op elsewhere; see hq_queue.sh).
_IBT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "$_IBT_DIR/hq_queue.sh" ]; then
    # shellcheck source=hq_queue.sh
    source "$_IBT_DIR/hq_queue.sh"
    ibt_hq_queue xcode "$_IBT_DIR/build.sh" "$@"
fi

ROSETTA=false
ROSETTA_CLI=false
DEVICE_MODE=false
VERBOSE=false
SCHEME_FLAG=""
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
    case $1 in
        --rosetta)
            ROSETTA_CLI=true
            shift
            ;;
        --device)
            DEVICE_MODE=true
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
        *)
            EXTRA_ARGS+=("$1")
            shift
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

# Default: compile against the generic simulator destination. That needs no
# simulator, so no sim-pool lease and no simslim boot. A concrete simulator is
# used only with --device, or when the caller already exported DEVICE_ID (their
# lease; products then match the destination run_tests.sh uses).
if [ -n "${DEVICE_ID:-}" ]; then
    DEVICE_MODE=true
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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
    echo "Run this script from the directory that contains the app workspace/project (not Pods.xcworkspace)."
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

if [ "$DEVICE_MODE" = true ]; then
    # shellcheck source=resolve_simulator.sh
    source "$SCRIPT_DIR/resolve_simulator.sh"
    IOS_BUILD_TEST_SIM_POOL_ACQUIRED=0
    if ! ios_build_test_resolve_device_id; then
        exit 1
    fi
    ios_build_test_boot_simulator

    DESTINATION="platform=iOS Simulator,id=$DEVICE_ID"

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
    ARCH_ARGS=()
else
    DESTINATION="generic/platform=iOS Simulator"
    SIMULATOR_NAME="none (generic destination: no lease, no boot)"
    # A generic destination has no "active" arch, so Xcode would compile every
    # simulator arch (arm64 + x86_64, about 1.7x the time) and the next
    # run_tests.sh, whose concrete destination builds one arch, would recompile
    # the whole app. Pin one arch (the host's, or x86_64 with --rosetta) so the
    # products are the same ones a concrete destination builds and are reused.
    if [ "$ROSETTA" = true ]; then
        GENERIC_ARCH=x86_64
    elif [ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = "1" ]; then
        GENERIC_ARCH=arm64
    else
        GENERIC_ARCH=x86_64
    fi
    ARCH_ARGS=(ARCHS="$GENERIC_ARCH" ONLY_ACTIVE_ARCH=YES)
fi

DERIVED_DATA_PATH="${DERIVED_DATA_PATH:-.derivedData}"
mkdir -p "$DERIVED_DATA_PATH" .build_logs
LOG_FILE=".build_logs/build_$(date +%Y%m%d_%H%M%S).log"
START_EPOCH=$(date +%s)

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "iOS build — xcodebuild (via ios-build-test build.sh)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "  Project:     $PROJECT_FILE ($PROJECT_FLAG)"
echo "  Scheme:      $SCHEME"
if [ "$DEVICE_MODE" = true ]; then
    echo "  Simulator:   ${SIMULATOR_NAME} (${DEVICE_ID})"
else
    echo "  Simulator:   ${SIMULATOR_NAME}"
fi
echo "  Destination: $DESTINATION"
echo "  DerivedData: $DERIVED_DATA_PATH"
if [ "$DEVICE_MODE" != true ]; then
    echo "  Arch:        ${GENERIC_ARCH} only (ONLY_ACTIVE_ARCH=YES)"
fi
if [ "$ROSETTA" = true ]; then
    echo "  Mode:        x86_64 destination (native xcodebuild)"
fi
if [ ${#EXTRA_ARGS[@]} -gt 0 ]; then
    echo "  Extra args:  ${EXTRA_ARGS[*]}"
fi
echo "  Log file:    $LOG_FILE"
echo ""
if [ "$VERBOSE" = true ]; then
    echo "Verbose mode: xcodebuild output streams below and is saved to the log."
else
    echo "Quiet mode: xcodebuild output goes only to the log file."
    echo "            Pass --verbose to stream live output to the terminal."
fi
echo ""
echo "⏳ Build in progress — typically 1–5 minutes (large projects may take longer)."
echo "   Wait until this script exits and prints ✓ Build succeeded or ✗ Build failed."
echo "   Do not treat partial output as success; read the final status line."
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

BUILD_CMD=(xcodebuild "$PROJECT_FLAG" "$PROJECT_FILE" -scheme "$SCHEME" -destination "$DESTINATION" -derivedDataPath "$DERIVED_DATA_PATH" build)
# ARCH_ARGS first so an explicit ARCHS=... in EXTRA_ARGS still wins.
if [ ${#ARCH_ARGS[@]} -gt 0 ]; then
    BUILD_CMD+=("${ARCH_ARGS[@]}")
fi
if [ ${#EXTRA_ARGS[@]} -gt 0 ]; then
    BUILD_CMD+=("${EXTRA_ARGS[@]}")
fi

# set -e would exit here on a failing xcodebuild and skip the error summary below.
set +e
if [ "$VERBOSE" = true ]; then
    "${BUILD_CMD[@]}" 2>&1 | tee "$LOG_FILE"
    BUILD_STATUS=${PIPESTATUS[0]}
else
    "${BUILD_CMD[@]}" > "$LOG_FILE" 2>&1
    BUILD_STATUS=$?
fi
set -e

ELAPSED=$(( $(date +%s) - START_EPOCH ))
ELAPSED_MIN=$(( ELAPSED / 60 ))
ELAPSED_SEC=$(( ELAPSED % 60 ))

# Always scan the log for compile errors, regardless of xcodebuild's exit code.
# xcodebuild can occasionally report success (exit 0) while individual targets
# in the build graph emitted compile errors — particularly with incremental
# builds, filesystem-synchronized groups, and locally-resolved SPM packages.
# We canonicalize on the swiftc/clang error pattern: "path/to/file.ext:LINE:COL: error: ..."
# and on the fatal banners "** BUILD FAILED **" / "BUILD INTERRUPTED".
COMPILE_ERRORS=$(grep -E "^/.+:[0-9]+:[0-9]+: error: " "$LOG_FILE" || true)
FATAL_BANNER=$(grep -E "\*\* BUILD FAILED \*\*|BUILD INTERRUPTED" "$LOG_FILE" || true)

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

if [ -n "$COMPILE_ERRORS" ] || [ -n "$FATAL_BANNER" ] || [ $BUILD_STATUS -ne 0 ]; then
    echo "✗ Build failed (${ELAPSED_MIN}m ${ELAPSED_SEC}s, xcodebuild exit ${BUILD_STATUS})"
    echo "  Log: $LOG_FILE"
    echo ""
    if [ -n "$COMPILE_ERRORS" ] && [ $BUILD_STATUS -eq 0 ]; then
        echo "WARNING: xcodebuild exited 0 but the log contains compile errors. Treating as failure."
        echo ""
    fi
    echo "Errors (summary):"
    if [ -n "$COMPILE_ERRORS" ]; then
        echo "$COMPILE_ERRORS"
    else
        grep -E "error:" "$LOG_FILE" | grep -v "LLVM Profile Error" | tail -20 || echo "(no error lines matched — see log file)"
    fi
    echo ""
    echo "Next steps:"
    echo "  1. Read the full log:"
    echo "       less \"$LOG_FILE\""
    echo "  2. Grep compile errors:"
    echo "       grep -E '^/.+:[0-9]+:[0-9]+: error: ' \"$LOG_FILE\" | tail -30"
    echo "  3. Re-run with live output:"
    echo "       $0 --verbose --scheme \"$SCHEME\""
    if [ "$ROSETTA" = true ]; then
        echo "     (keep --rosetta if you used it above)"
    fi
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    exit 1
fi

echo "✓ Build succeeded (${ELAPSED_MIN}m ${ELAPSED_SEC}s)"
echo "  Log: $LOG_FILE"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
exit 0
