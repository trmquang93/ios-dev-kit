---
name: sim-pool
description: >-
  Host-global iOS simulator lease manager for parallel agents. Acquire before
  simulator QA when multiple agents or worktrees share one Mac. Leases fixed
  pool devices; when busy, simslim-clones a slim ephemeral sim and deletes it
  on release. TTL and dead-pid recovery.
allowed-tools: Bash, Read, Write, Edit, Glob, Grep
---

# sim-pool — shared simulator lease manager

Use when **more than one agent** (or worktree, or project) may run simulator QA on the same Mac. `sim-pool` decides **which UDID you may use**; `agent-device` drives the UI on that UDID.

Install: symlink this skill to `~/.claude/skills/sim-pool/` only.

**Simulator boot/slim:** use [SimSlim](https://github.com/MobAI-App/simslim) (`brew install mobai-app/tap/simslim`) for boot, shutdown, slim profiles, and fleet status — not raw `simctl boot` / `shutdown`. Keep `simctl` for install, screenshots, and media. See Cursor rule `simulator-simslim.mdc`.

## Hard rules

1. **Acquire before simulator QA** — `sim-pool acquire` then use printed `UDID` for `ios-build-test` tests and `agent-device`. A plain compile (`ios-build-test` `build.sh`) needs no lease: it builds against the generic simulator destination. `run_tests.sh` and `build.sh --device` do lease.
2. **Clones only (default)** — `devices` in config are **templates** (slim source sims). They are **never leased** for QA. Every **`acquire`** uses a free existing clone or **`simslim clone`**s from `clone_udid` / the smallest template. **`release` drops the lease only** — clones stay in CoreSimulator until you remove them (`simslim delete <udid>` or Xcode). Set `delete_on_release: true` only if you want the pool to delete clones on release/TTL GC. Never run builds, tests, or sim-eyes on the template UDID. Disable clone-only with `clones_only: false` in config or `SIM_POOL_CLONES_ONLY=0`. Never `simctl create`.
3. **Named session** — pass `--session` to acquire; reuse on every `agent-device` command.
4. **Renew on long QA** — `sim-pool renew --lease <id>` every ~5 min (default TTL 15 min).
5. **Release politely** — `agent-device close` then `sim-pool release --lease <id>`. TTL and dead-pid GC recover if you forget. `release` also shuts a booted ephemeral clone down.
6. **On exit 2 (`SIM_POOL_BUSY`)** — pool and ephemeral limits exhausted, or simslim unavailable; report inconclusive.
7. **On `LEASE_GONE`** — stop using that UDID; re-acquire or mark QA inconclusive.

## Ephemeral simulators (default on)

Configured under `~/.agent-sim-pool/config.json` → `ephemeral`:

| Key | Default | Meaning |
|-----|---------|---------|
| `clones_only` | `true` | Never lease template sims; only ephemeral clones |
| `enabled` | `true` | Allow simslim clone on acquire |
| `clone_udid` | `""` | Slim template; empty = first entry in `devices` |
| `max_concurrent` | `8` | Max ephemeral leases at once |
| `max_devices` | `16` | Max ephemeral sims on disk |
| `delete_on_release` | `false` | `true` = `simslim delete` after `release` / TTL GC (more churn). `false` = keep clone for the next `acquire` (recommended for multi-agent). |

**Slim vs full:** the default clone is **slim** — `simslim` disables ~160 background services so many sims fit on one Mac. A slim sim is **not fully functional**. Observed on a slim clone: black wallpaper and blank Maps/Calendar widgets (the same sim, stock, showed wallpaper and live widgets). Only Photos is re-enabled; other features that rely on the disabled daemons (e.g. search, store; see `simslim profiles`) may also fail. If a task needs real system behavior, or a feature fails only on the sim, acquire a full sim: `$SP acquire --full …` prints `FULL=true`. A full clone is stock (0/168 services disabled), is **never** handed out for a slim acquire (and vice versa), and is heavier (1.2 GB on disk ~1 min after boot vs ~0.4 GB slim; it also runs every service, so expect more RAM/CPU). Use `--full` only when needed, `release` as soon as done, and `simslim delete` it when you no longer need it.

**Keep clones minimal:** a clone is a full copy of its template, so size follows the template. A never-booted template clones to ~0.26 GB (~0.4 GB once booted and slimmed); a template that was ever booted un-slimmed carries ~1.3 GB of Siri/speech assets (`MobileAsset/AssetsV2`) into every clone (~2.4 GB each). With `clone_udid` empty, `acquire` clones the smallest template in `devices`. Never boot or slim a template; to fix a bloated one, `simslim delete` it and `simslim clone` a fresh one from a never-booted device. `simslim disk-clean` cannot remove those assets (`required-siri-assets` is measured only). Check sizes with `simslim size <udid>`.

Fresh clones are re-slimmed with `simslim on <udid> --except photos` so `assetsd` runs; the slim template disables it and Photos.app / the photo picker abort without it. Clones made before this fix: run that command once on each.

Permanent pool devices: one-time `simslim on <udid>` (not deleted on release).

## CLI

```bash
SP="${CLAUDE_SKILL_DIR}/scripts/sim-pool"

$SP status
$SP init                    # discover iPhones into whitelist (no create)
$SP acquire --holder-pid $$ --owner "agent-$$" --project "$(basename "$PWD")" --worktree "$PWD" --session "qa-$$"
$SP acquire … --no-ephemeral   # fail with SIM_POOL_BUSY instead of cloning
$SP acquire … --full           # full-function (unslimmed) clone; slim is the default
$SP renew --lease <id>
$SP release --lease <id>
$SP gc
$SP doctor
$SP register --udid <udid>
$SP force-release --udid <udid> --reason "user approved"
```

Throwaway QA state: `AGENT_SIM_POOL_HOME=/tmp/sim-pool-qa-$$ $SP ...`

**Acquire output (parseable):**

```
LEASE_ID=...
UDID=...
SIMULATOR_NAME=...
EXPIRES_AT=...
EPHEMERAL=true|false
FULL=true|false
```

Exit codes: `0` ok, `2` SIM_POOL_BUSY, `1` error.

## Agent workflow

```bash
SP="${CLAUDE_SKILL_DIR}/scripts/sim-pool"
SESSION="qa-$(basename "$PWD")-$$"

eval "$($SP acquire --holder-pid $$ --owner "agent-$$" --project "$(basename "$PWD")" --worktree "$PWD" --session "$SESSION")"
export DEVICE_ID="$UDID"
simslim boot "$UDID"

# test with ios-build-test (reads DEVICE_ID from env; build.sh uses it too when exported)
# UI with agent-device on same UDID + session

$SP renew --lease "$LEASE_ID"   # repeat every ~5 min on long runs

ad close --session "$SESSION"
$SP release --lease "$LEASE_ID"   # drops the lease; the clone is kept unless delete_on_release=true
```

Use a `trap` so release runs on failure:

```bash
cleanup() {
  ad close --session "$SESSION" 2>/dev/null || true
  $SP release --lease "$LEASE_ID" 2>/dev/null || true
}
trap cleanup EXIT
```

## Idle power: freeze and shut down devices nobody uses

A simulator or emulator burns CPU and ~3-4 GB of RAM even when nobody drives it (an animating app keeps rendering). While a lease is idle, `sim-pool watch` (a background process started by `acquire`/`renew`; one per pool home; exits ~30 s after the last lease ends) freezes it, and wakes it again when a command reaches it. Nothing to do for the agent; the screenshot after a wake is current.

| State | How | Cost | Wake |
|---|---|---|---|
| `power=on` | – | normal | – |
| `power=paused` | iOS: SIGSTOP of the `launchd_sim` process tree. Android: `adb emu avd pause` | ~0 CPU, RAM kept | a command that names the device is seen within ~0.5 s; it waits that long, then runs (screenshot after wake ~1-2 s) |
| `power=off` | iOS: `simslim shutdown`. Android: emulator stopped. The lease stays | 0 CPU, RAM freed | best effort: the watcher boots it when it sees a command naming the device (iOS ~8 s, Android ~15 s). Such a command fails at once (`adb: device not found`), so the watcher can miss it between two polls (measured: Android boot started 22 s after the first failing `adb`). On `device not found` for a leased serial, or after any long idle, run `$SP resume --lease <id>` (boots and waits). `$SP renew` also boots an off device. Do not leave a lease idle past `shutdown_after_seconds` if the next command must run at once: pass `--no-auto-shutdown` |

**"In use"** = any host process whose command line names the device (UDID, adb serial, or the lease's agent-device `--session`), plus unaddressed device commands (`simctl … booted`, `adb` without `-s`, `gradlew connected*AndroidTest`). An `agent-device --session X` command counts for the device its claim file (`~/.agent-device/device-claims`) says session X drives; a session it cannot map wakes every device of that platform. So `xcodebuild test -destination id=<udid>`, installs, `simctl io … recordVideo`, `adb logcat`, a screen recording or a log stream keep the device awake for as long as they run. The idle agent-device XCTest runner (`AgentDeviceRunnerUITests`) names the UDID for the whole session and is **not** counted. A command that never names the device (a custom tool reading `DEVICE_ID`/`ANDROID_SERIAL` from the environment) is invisible to the watcher and will hang on a paused device (nothing names it, so nothing wakes it): pass `--no-idle` for such a lease.

```bash
$SP pause  --lease <id>        # or --udid <udid> / --serial emulator-5554; idempotent
$SP resume --lease <id>        # idempotent; also boots a device the watcher shut down and waits until it is up
$SP status                     # power=on|paused|off|booting per lease
$SP acquire … --no-idle              # never auto-pause or auto-shut-down this lease
$SP acquire … --no-auto-shutdown     # pausing is fine, but the device must keep running (app state must survive)
```

Config `~/.agent-sim-pool/config.json` → `idle`:

| Key | Default | Meaning |
|---|---|---|
| `enabled` | `true` | `false` (or env `SIM_POOL_IDLE=0`) turns every automatic freeze and shutdown off; explicit `pause`/`resume` still work |
| `pause_after_seconds` | `60` | idle time before a leased device is frozen; `0` = never |
| `shutdown_after_seconds` | `1800` | idle time before a leased device is powered off (lease kept); `0` = never |
| `poll_seconds` / `wake_poll_seconds` | `3` / `0.5` | how often the watcher looks for commands (slow while every device is awake, fast while one is paused or off). The watcher costs well under 0.01 core |

**Safety**

- `release`, `gc`, TTL expiry, dead-pid recovery, `force-release` and `unregister` resume a paused device before they stop or delete it. `<home>/paused/<id>.json` marks a paused device; if the watcher dies (even SIGKILL), a guardian shell resumes it within ~2 s, and `gc` resumes any frozen device that has no live watcher or no lease.
- `SIM_POOL_NO_WATCH=1` stops `acquire`/`renew` from starting the watcher (tests); `pause` then refuses with `WATCHER_UNAVAILABLE`, because nothing would wake the device.
- `<home>/watch.log` lists every PAUSE / WAKE / SHUTDOWN / BOOT with the command that caused it.

**Auto shutdown loses app state.** iOS keeps installed apps and data but not what runs; Android emulators start with `-read-only`, so an app installed since boot is gone after the reboot. Use `--no-auto-shutdown` (or `shutdown_after_seconds: 0`) when a lease must survive a long pause. A first command that arrives while the device is `power=off` can hit a half-booted device (a `simctl io … screenshot` returned the boot logo): after a long idle run `$SP resume --lease <id>` first.

## Android emulators

`--platform android` leases a headless Android emulator the same way (default platform is `ios`; iOS output and behavior are unchanged). Needs the SDK's `emulator` and `adb`.

```bash
$SP init --android                 # list AVD names (from ~/.android/avd/*.ini) into config.android.avds; never creates one
eval "$($SP acquire --platform android --holder-pid $$ --owner "agent-$$" --session "$SESSION" [--avd NAME] [--window])"
# UDID=emulator-<port>  SIMULATOR_NAME=<avd>  PLATFORM=android   (also LEASE_ID, EXPIRES_AT)
agent-device open <package> --platform android --serial "$UDID" --session "$SESSION"   # Android uses --serial, not --udid
$SP release --lease "$LEASE_ID"    # stops the emulator
```

Rules that differ from iOS:

- **One lease per AVD, clone when busy.** A second emulator of the same AVD stays `offline` in adb (measured). So when the AVD you want (or every AVD, without `--avd`) is leased, the pool copies one into a pool-made AVD `simpool-<avd>-<port>` (an APFS `cp -c` clone: instant, no extra disk until it diverges), boots that, and deletes it on release, TTL, GC, `force-release` and boot failure. The lease reports the clone's name as `SIMULATOR_NAME` and adds `CLONE_OF=<avd>`. Real AVDs are used first. `--no-clone` or `config.android.clone_on_busy: false` makes a busy AVD wait instead (exit 2 `SIM_POOL_BUSY`). Clones count toward `max_concurrent`, are never listed by `init --android` and cannot be requested by name. A clone that cannot be made exits 1 `AVD_CLONE_FAILED`.
- **Outside emulators are never leased.** One already running that the pool did not start (Android Studio, another tool) keeps its port. If it holds an AVD (started without `-read-only`), acquiring that AVD fails with `AVD_IN_USE` (exit 1); without `--avd` the pool picks another.
- Started with `-read-only -no-snapshot-save -no-audio -no-boot-anim -gpu swiftshader_indirect -vsync-rate 15 -cores 2 -no-window`; state is discarded on exit. 15 Hz on 2 cores cost 0.59 core scrolling Settings vs 0.99 at 60 Hz on 4 (measured). **`acquire --motion`** boots with `-vsync-rate 60 -cores 4` (`motion_vsync_rate`, `motion_cores`): use it only when the evidence is animation or scroll smoothness (a screen recording of motion, a jank check). Screenshots, taps and assertions need no more than the default. The emulator is launched with the `ANDROID_SDK_ROOT` of the SDK it lives in (a stale env value makes it exit with "Broken AVD system path").
- The lease exists before boot; the TTL restarts when boot finishes. Boot failure/timeout (`config.android.boot_timeout`, default 180 s): exit 1, lease dropped, emulator stopped.
- `release`, TTL and dead-pid GC stop the emulator. `force-release` also stops it.
- Config `config.android`: `avds`, `base_port` 5554, `max_port` 5584 (adb only scans 5554-5585), `max_concurrent` 4, `boot_timeout` 180, `headless` true, `gpu`, `vsync_rate` 15, `cores` 2, `motion_vsync_rate` 60, `motion_cores` 4. Logs: `~/.agent-sim-pool/android-logs/emulator-<port>.log`.
- Tests: `tests/run_android_tests.sh` (fake `emulator` and `adb` in `tests/fakes/`).

## Orphan recovery (no close signal)

| Layer | What happens |
|---|---|
| TTL | No renew within 15 min → lease expires → next acquire/gc frees UDID (clone deleted only if `delete_on_release=true`) |
| Dead pid | Acquire process gone → immediate reclaim on next acquire/gc |
| GC | Every acquire runs GC before picking a device |
| force-release | User-approved steal when status shows a stuck lease |

`release` speeds reuse; **TTL + dead-pid are the guarantees**.

## Multi-agent with agent-device

1. `sim-pool acquire` → get UDID
2. `ad open … --udid $UDID --session $SESSION`
3. Never open a UDID without a sim-pool lease in multi-agent setups
4. `doctor` warns when a UDID has an `agent-device` claim but no sim-pool lease

## Multi-agent with sim-eyes MCP

`sim-eyes` v1.1+ calls `sim-pool` itself: each MCP process leases a UDID and uses a unique `agent-device` session (`sim-eyes-<pid>-<hex>`). Prefer tools `acquire` → QA → `release`; `look`/`open` auto-acquire if needed. When the pool is saturated, ephemeral clone applies the same way. On `SIM_POOL_BUSY`, report QA inconclusive.

Do **not** set `SIM_EYES_DEVICE=iPhone 17` in shared MCP config (that forced every agent onto one sim). Optional prefer only: `SIM_EYES_PREFER_UDID` / `DEVICE_ID`.

See also: `ios-verify` (simulator check step 0), `agent-device` session-and-devices reference.

## Worktrees

Worktrees do **not** get a sticky `DEVICE_ID` in `.env` anymore. Set `DEVICE_ID` at QA time from `sim-pool acquire` output (or export before `ios-build-test`).
