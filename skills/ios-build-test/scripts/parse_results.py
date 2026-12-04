#!/usr/bin/env python3
"""Report the result of one `xcodebuild test` log (XCTest and Swift Testing).

Usage: parse_results.py <log file> <xcodebuild exit code> [name]
Exits 0 only when neither framework nor xcodebuild reports a failure.
"""
import re
import sys

# XCTest, serial:   Test Case '-[Mod.Class method]' failed (0.1 seconds).
# XCTest, parallel: Test case 'Class.method()' failed on 'Clone 1 of ...' (0.1 seconds)
XC_CASE = re.compile(r"Test [Cc]ase '(.+?)' (passed|failed|skipped) (?:\(|on ')")
XC_TOP = re.compile(r"Test Suite '(?:All tests|Selected tests)' (?:passed|failed) at ")
XC_SUMMARY = re.compile(
    r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?"
)
XC_ERROR = re.compile(r"^(.+?):(\d+): error: (-\[[^\]]+\]) : (.*)$")

# Swift Testing prefixes each line with a symbol (text or SF Symbols private use).
SYMBOL = "[✔✘✗➜\U00100000-\U0010fffd]"
ST_RUN = re.compile(
    r"Test run with (\d+) tests?(?: in \d+ suites?)? (passed|failed) after"
)
ST_FAILED = re.compile(
    SYMBOL + r"\s+Test (?!run )(.+?)(?: with \d+ test cases?)? failed after [\d.]+ seconds"
)
ST_SKIPPED = re.compile(SYMBOL + r"\s+Test (?!run )(.+?) skipped(?:\.|:|$)")
ST_ISSUE = re.compile(SYMBOL + r"\s+Test (?!run )(.+?) recorded an issue(.*)$")

MAX_DETAILS = 3


def method_name(test):
    """`-[M.C testX]`, `C.testX()` and `testX()` all name the method `testX`."""
    return re.split(r"[ ./]", test.split("(")[0].rstrip("]"))[-1]


def parse(lines):
    xc_cases = {}  # name -> set of outcomes
    xc_top = [0, 0, 0]  # total, skipped, failures
    xc_any_failures = 0
    st_total = 0
    st_run_failed = []
    st_failed, st_skipped = [], []
    details = {}
    listed = []  # xcodebuild's own "Failing tests:" block
    after_top = in_listed = False
    banner = None

    for i, line in enumerate(lines):
        if in_listed:
            if line.strip() and line[0] in " \t":
                listed.append(line.strip())
                continue
            in_listed = False
        if line.startswith("Failing tests:"):
            in_listed = True
            continue

        if "** TEST SUCCEEDED **" in line:
            banner = "succeeded"
        elif "** TEST FAILED **" in line:
            banner = "failed"

        m = XC_SUMMARY.search(line)
        if m:
            total, skipped, failures = (int(g or 0) for g in m.groups())
            xc_any_failures = max(xc_any_failures, failures)
            if after_top:
                xc_top = [a + b for a, b in zip(xc_top, (total, skipped, failures))]
        after_top = bool(XC_TOP.search(line))

        m = XC_CASE.search(line)
        if m:
            xc_cases.setdefault(m.group(1), set()).add(m.group(2))

        m = XC_ERROR.match(line)
        if m:
            path, number, name, message = m.groups()
            details.setdefault(name, []).append(
                f"{message} ({path.rsplit('/', 1)[-1]}:{number})"
            )

        m = ST_RUN.search(line)
        if m:
            st_total += int(m.group(1))
            if m.group(2) == "failed":
                st_run_failed.append(line.strip())

        m = ST_ISSUE.search(line)
        if m:
            message = m.group(2).strip().lstrip(":").strip()
            if message.startswith("at "):
                message = message[3:]
            # A `↳` line right after carries the developer's comment.
            follow = lines[i + 1].strip() if i + 1 < len(lines) else ""
            if follow.startswith("↳"):
                message += " " + follow
            details.setdefault(m.group(1), []).append(message)

        m = ST_FAILED.search(line)
        if m:
            st_failed.append(m.group(1))
        m = ST_SKIPPED.search(line)
        if m:
            st_skipped.append(m.group(1))

    xc_failed = [n for n, o in xc_cases.items() if "failed" in o]
    xc_total, xc_skipped, xc_failures = xc_top
    if xc_total == 0:  # parallel testing or a cut-off log: count the cases
        xc_total = len(xc_cases)
        xc_skipped = sum(1 for o in xc_cases.values() if o == {"skipped"})
    # "failures" in a summary counts assertions, so count failed cases first.
    xc_bad = len(xc_failed) or max(xc_failures, xc_any_failures)

    st_bad = len(st_failed) or (1 if st_run_failed else 0)

    def counts(total, failed, skipped):
        total = max(total, failed + skipped)
        return {
            "total": total,
            "passed": total - failed - skipped,
            "failed": failed,
            "skipped": skipped,
        }

    failed_names = xc_failed + st_failed
    # Show anything xcodebuild lists that the per-line parsing missed. It repeats
    # a name once per issue and spells it `Class.method()`.
    listed = list(dict.fromkeys(listed))
    if len(listed) > len(failed_names):
        known = {method_name(n) for n in failed_names}
        failed_names += [n for n in listed if method_name(n) not in known]

    return {
        "xctest": counts(xc_total, xc_bad, xc_skipped),
        "swift": counts(st_total, st_bad, len(st_skipped)),
        "failed_names": failed_names,
        "details": details,
        "run_failed": st_run_failed,
        "banner": banner,
        "listed": listed,
    }


def describe(c):
    text = f"{c['total']} tests - {c['passed']} passed, {c['failed']} failed"
    return text + (f", {c['skipped']} skipped" if c["skipped"] else "")


def report(lines, exit_code, name):
    r = parse(lines)
    both = {k: r["xctest"][k] + r["swift"][k] for k in r["xctest"]}
    frameworks = [
        (label, r[key])
        for label, key in (("XCTest", "xctest"), ("Swift Testing", "swift"))
        if r[key]["total"]
    ]
    has_failure = bool(
        both["failed"]
        or r["listed"]
        or r["run_failed"]
        or r["banner"] == "failed"
        or exit_code != 0
    )

    if not has_failure and both["total"] == 0:
        if r["banner"] == "succeeded":
            print(f"✅ {name}: Tests passed (0 test cases counted — xcodebuild reported success)")
            return 0
        print(f"⚠️ {name}: No tests found or build failed")
        return 1

    mark = "❌" if has_failure else "✅"
    print(f"{mark} {name}: {describe(both)}")
    if len(frameworks) > 1:
        for label, c in frameworks:
            print(f"   {label}: {describe(c)}")
    if not has_failure:
        return 0

    print()
    if r["failed_names"]:
        print("   Failed tests:")
        for test in r["failed_names"]:
            print(f"   - {test}")
        detailed = [t for t in dict.fromkeys(r["failed_names"]) if t in r["details"]]
        if detailed:
            print()
            print("   Detailed Failures:")
            for test in detailed:
                print(f"   📍 {test}:")
                for message in r["details"][test][:MAX_DETAILS]:
                    print(f"      ❌ {message}")
    else:
        print(f"   No failed test identified (xcodebuild exit={exit_code}).")
        errors = [l for l in lines if re.search(r"error:|Testing failed|recorded an issue", l)]
        for line in r["run_failed"] + errors[:10] + ["…last log lines:"] + lines[-15:]:
            print(f"   {line}")
    return 1


def main(argv):
    if len(argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[1], encoding="utf-8", errors="replace") as handle:
        lines = handle.read().split("\n")
    return report(lines, int(argv[2]), argv[3] if len(argv) > 3 else "Tests")


if __name__ == "__main__":
    sys.exit(main(sys.argv))
