#!/usr/bin/env bash
# Sourced by build.sh and run_tests.sh. On a Mac that runs hq (the host scheduler), re-run the calling script as a
# job in the hq queue, so heavy builds from many agents start at most N at a time (hq decides N).
#
#   ibt_hq_queue <kind> <script> [args...]
#
# Returns (the caller goes on and runs directly) when:
#   - HQ_JOB is set: this process already runs inside a queued job, never queue twice; IBT_HQ_WRAPPED is set (by this function):
#     `hq run` found hostd dead and ran the script directly, which would otherwise queue itself again, forever;
#   - IOS_BUILD_TEST_NO_HQ=1: the caller opted out;
#   - no hq binary (HQ_BIN, ~/.local/share/hq-mcp/hq, or hq on PATH) or no hostd socket: Dev1, CI, hostd stopped.
# Otherwise it execs `hq run`: same output, same exit code (hq's own codes only when hq itself refuses: 70 killed, 75 queue
# timeout), Ctrl-C cancels the job. The script then starts again inside the job, after the queue wait, so everything it does
# (simulator lease, timers, the build) begins when the job really starts. hq prints one "JOB #n queued pos ..." line while it waits.
ibt_hq_queue() {
    local kind="$1" script="$2"
    shift 2
    [ -z "${HQ_JOB:-}" ] || return 0
    [ -z "${IBT_HQ_WRAPPED:-}" ] || return 0              # hq run fell back to running us directly (hostd died): do not queue again
    [ "${IOS_BUILD_TEST_NO_HQ:-0}" != 1 ] || return 0
    local bin="${HQ_BIN:-$HOME/.local/share/hq-mcp/hq}"
    [ -x "$bin" ] || bin=$(command -v hq 2>/dev/null || true)
    [ -n "$bin" ] && [ -x "$bin" ] || return 0
    [ -S "${HQ_HOME:-$HOME/.hq}/hostd.sock" ] || return 0
    # --wait: how long a job may sit in the queue before hq gives up; --timeout: how long it may run (counted from its start,
    # never including the wait). Both are generous: the point is the queue, not a new deadline.
    export IBT_HQ_WRAPPED=1
    exec "$bin" run --kind "$kind" --agent "${HQ_AGENT:-$(basename "$PWD")}" --wait "${IOS_BUILD_TEST_QUEUE_WAIT:-3h}" --timeout "${IOS_BUILD_TEST_TIMEOUT:-2h}" -- bash "$script" "$@"
}
