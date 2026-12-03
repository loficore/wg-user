#!/bin/sh
# test/shell/watchdog_test.sh — common/watchdog.sh: the self-healing supervisor.
#
# Builds a throwaway module root with a stub `wg-user`, runs the watchdog in
# the background at a 1s interval and asserts on the subcommands it invoked.
# The stub answers `healthcheck` from a file (healthy|stopped|dead|stale) with
# the real exit convention, and records every other subcommand in run/calls.
#
# R8 makes the grace wall-clock and 10s wide. Most cases shrink it with
# WGU_UNHEALTHY_GRACE (the same kind of knob as WGU_RELOAD_INTERVAL) so the
# suite stays fast; case h runs with the shipped default and proves the 10s.
#
# No Go toolchain, no real binary, no network, nothing outside $TMPDIR.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/wg-user-watchdog.XXXXXX")
MOD="$TMP/module"
WATCHER="$MOD/wg-user-reload"

cleanup() {
    # The watchdog is backgrounded; it must not outlive the suite.
    if [ -n "${wpid:-}" ]; then
        kill -TERM "$wpid" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}
pass() { printf 'ok: %s\n' "$*"; }

# ---------- fake module root ----------

printf '== building fake module root\n'
mkdir -p "$MOD/common" "$MOD/run" "$MOD/etc" "$MOD/log"
cp "$ROOT/common/util.sh" "$MOD/common/"
cp "$ROOT/common/watchdog.sh" "$WATCHER"
chmod 0755 "$WATCHER"

cat > "$MOD/wg-user" <<'STUB'
#!/bin/sh
# Stand-in for the CLI. `healthcheck` answers from run/fake-health with the
# real exit convention (0 for healthy|stopped, 1 otherwise); every other
# subcommand is appended to run/calls so the test can see what the watchdog
# asked for. run/fake-fail makes those calls fail, so the backoff path can be
# exercised.
#
# The stop sentinel wins over the fake health, exactly as cmd_healthcheck
# does: run/stopped means the user asked for the daemon to be down, and the
# watchdog must see that word.
MOD="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
case "${1:-}" in
    healthcheck)
        if [ -f "$MOD/run/stopped" ]; then
            printf 'stopped\n'
            exit 0
        fi
        # run/fake-alternate makes the answer alternate dead/stale on every
        # call, so the word-flapping case cannot depend on tick/loop alignment.
        if [ -f "$MOD/run/fake-alternate" ]; then
            _n=$(cat "$MOD/run/hc-count" 2>/dev/null) || _n=0
            case "$_n" in
                ''|*[!0-9]*) _n=0 ;;
            esac
            _n=$((_n + 1))
            printf '%s\n' "$_n" > "$MOD/run/hc-count"
            if [ "$((_n % 2))" -eq 1 ]; then
                printf 'dead\n'
            else
                printf 'stale\n'
            fi
            exit 1
        fi
        _h=$(cat "$MOD/run/fake-health" 2>/dev/null) || _h=""
        printf '%s\n' "$_h"
        case "$_h" in
            healthy|stopped) exit 0 ;;
            *) exit 1 ;;
        esac
        ;;
esac
# Record which supervisor marker this invocation saw. The heal action must
# carry WGU_SUPERVISED=1; the config reload must not (reload has its own
# run/stopped guard). healthcheck returns above, so this only covers actions.
printf '%s supervised=%s\n' "${1:-}" "${WGU_SUPERVISED:-unset}" >> "$MOD/run/env"
printf '%s\n' "$*" >> "$MOD/run/calls"
# run/fake-slow <seconds>: the action stays in flight for that long, so a TERM
# can be timed against it. `exec` keeps the pid the watchdog recorded.
if [ -f "$MOD/run/fake-slow" ]; then
    _n=$(cat "$MOD/run/fake-slow" 2>/dev/null) || _n=1
    printf '%s\n' "$$" > "$MOD/run/child.pid"
    exec sleep "$_n"
fi
if [ -f "$MOD/run/fake-fail" ]; then
    exit 1
fi
exit 0
STUB
chmod 0755 "$MOD/wg-user"

# reset_case <health> — a clean run state for one case: the health the stub
# reports, no recorded calls, no sentinel, the original config.
reset_case() {
    rm -rf "$MOD/run"
    mkdir -p "$MOD/run"
    printf '%s\n' "$1" > "$MOD/run/fake-health"
    printf '[Interface]\nAddress = 10.0.0.2/32\n' > "$MOD/etc/wireproxy.conf"
    : > "$MOD/log/watcher.log"
}

# watchdog_start [backoff_max] [grace] — start the watchdog in the background.
# The grace defaults to 1s here (the shipped default is 10, case h checks it)
# so the healing cases do not each wait out R8's full window. `sh "$WATCHER"`,
# not "$WATCHER": the shipped shebang is /system/bin/sh, which exists on the
# device and not on the build host. $0 is still the absolute path, so the
# script resolves its own ROOT.
watchdog_start() {
    WGU_RELOAD_INTERVAL=1 WGU_BACKOFF_MAX="${1:-2}" WGU_UNHEALTHY_GRACE="${2:-1}" \
        sh "$WATCHER" >> "$MOD/log/watcher.log" 2>&1 &
    wpid=$!
}

# watchdog_stop — TERM the watchdog and check it left cleanly.
watchdog_stop() {
    kill -TERM "$wpid" 2>/dev/null || true
    _rc=0
    wait "$wpid" 2>/dev/null || _rc=$?
    wpid=
    [ "$_rc" -eq 0 ] || fail "watchdog exited $_rc on SIGTERM, want 0:
$(cat "$MOD/log/watcher.log")"
}

# calls <subcommand> — how often the watchdog asked for <subcommand>.
calls() {
    if [ ! -f "$MOD/run/calls" ]; then
        printf '0\n'
        return 0
    fi
    # grep -c prints 0 *and* exits 1 on no match; keep the printed 0.
    _n=$(grep -c -x -- "$1" "$MOD/run/calls" 2>/dev/null) || _n=0
    printf '%s\n' "${_n:-0}"
}

# wait_until <max-seconds> <command...> — poll up to max-seconds (in 0.1s
# steps) for the command to succeed. Cases that must observe the watchdog
# reaching a phase use this instead of guessing a fixed sleep.
wait_until() {
    _wu_max=$1
    shift
    _wu_i=0
    _wu_lim=$((_wu_max * 10))
    while [ "$_wu_i" -lt "$_wu_lim" ]; do
        "$@" && return 0
        sleep 0.1
        _wu_i=$((_wu_i + 1))
    done
    return 1
}

# ---------- a. healthy: the watchdog touches nothing ----------

printf '== a. healthy daemon is left alone\n'
reset_case healthy
watchdog_start
sleep 2.5
watchdog_stop
[ ! -f "$MOD/run/calls" ] || fail "healthy daemon: the watchdog called something:
$(cat "$MOD/run/calls")"
pass "healthy is left alone"

# ---------- b. dead: the watchdog starts the daemon ----------

printf '== b. dead daemon is started\n'
reset_case dead
watchdog_start
sleep 2.5
watchdog_stop
[ "$(calls start)" -ge 1 ] || fail "dead daemon: no start in run/calls:
$(cat "$MOD/run/calls" 2>/dev/null)"
pass "dead is started"

# ---------- c. stale: the watchdog restarts the daemon ----------

printf '== c. stale daemon is restarted\n'
reset_case stale
watchdog_start
sleep 2.5
watchdog_stop
[ "$(calls restart)" -ge 1 ] || fail "stale daemon: no restart in run/calls:
$(cat "$MOD/run/calls" 2>/dev/null)"
pass "stale is restarted"

# ---------- d. stopped: neither healing nor a config edit ----------

# The user asked for the daemon to be down. The sentinel must block both the
# self-healing and the config-change reload, or the watchdog would undo a
# deliberate stop.
printf '== d. a stopped daemon is neither healed nor reloaded\n'
reset_case dead
: > "$MOD/run/stopped"
watchdog_start
sleep 2
printf '\n# edited while stopped\n' >> "$MOD/etc/wireproxy.conf"
# Long enough for the config-change debounce plus several more ticks: if the
# sentinel were ignored, a healing attempt would happen within this window.
sleep 4.5
watchdog_stop
[ ! -f "$MOD/run/calls" ] || fail "stopped daemon: the watchdog called something:
$(cat "$MOD/run/calls")"
grep -F 'while stopped' "$MOD/log/watcher.log" >/dev/null \
    || fail "stopped daemon: no log line about the suppressed reload:
$(cat "$MOD/log/watcher.log")"
pass "stopped is left alone"

# ---------- e. a config edit is applied ----------

printf '== e. a config edit is reloaded\n'
reset_case healthy
watchdog_start
sleep 2
printf '\n# edited\n' >> "$MOD/etc/wireproxy.conf"
sleep 2.5
watchdog_stop
[ "$(calls reload)" -ge 1 ] || fail "config edit: no reload in run/calls:
$(cat "$MOD/run/calls" 2>/dev/null)"
pass "config edit is reloaded"

# ---------- f. alternating words never act ----------

# R8's clock belongs to the *word*: `dead` then `stale` then `dead` restarts it
# every tick, so a daemon that flaps between two unhealthy answers is never
# touched. A counter that only remembers "unhealthy" (or a parity bug) would
# act here. The stub alternates its answer on every call so the test cannot
# depend on the tick and toggle periods lining up.
printf '== f. alternating dead/stale never acts\n'
reset_case dead
: > "$MOD/run/fake-alternate"
watchdog_start
sleep 4.5
watchdog_stop
[ ! -f "$MOD/run/calls" ] || fail "alternating dead/stale: the watchdog acted:
$(cat "$MOD/run/calls")"
pass "alternating unhealthy words never act"

# ---------- f2. consecutive failures back off ----------

# When the start itself fails, the next attempt is delayed by
# INTERVAL * 2^n (capped). Without the backoff the watchdog would hammer a
# broken install every grace period forever.
printf '== f2. consecutive failures back off\n'
reset_case dead
: > "$MOD/run/fake-fail"
watchdog_start 4
sleep 8.5
watchdog_stop
n=$(calls start)
[ "$n" -le 3 ] || fail "failing start: $n starts in 8 ticks, want <= 3 (the backoff must delay the retries):
$(cat "$MOD/log/watcher.log")"
grep -F 'next attempt in 2s' "$MOD/log/watcher.log" >/dev/null \
    || fail "failing start: no growing backoff in the log:
$(cat "$MOD/log/watcher.log")"
pass "failures back off"

# ---------- f3. a healthy sample resets the backoff ----------

# Design §4.5: healthy|stopped clears the failure count. Without the reset a
# manual recovery leaves the count where it was, so the next failure resumes
# mid-progression (e.g. at 2s) instead of restarting at INTERVAL (1s) — the
# documented 5 -> 10 -> 20 -> 40 -> 60 only holds from a clean count.
printf '== f3. a healthy sample resets the backoff\n'
reset_case dead
: > "$MOD/run/fake-fail"
watchdog_start 4
wait_until 8 grep -F -q 'next attempt in' "$MOD/log/watcher.log" \
    || fail "backoff reset: no failed start before the heal:
$(cat "$MOD/log/watcher.log")"
printf 'healthy\n' > "$MOD/run/fake-health"
wait_until 5 grep -F -q 'health: healthy' "$MOD/log/watcher.log" \
    || fail "backoff reset: the watchdog never saw the healthy sample:
$(cat "$MOD/log/watcher.log")"
# Everything after this marker is post-recovery: the next failure must log the
# first step (1s). A surviving failure count would log 2s instead.
printf '@@ after healthy @@\n' >> "$MOD/log/watcher.log"
before=$(grep -c 'next attempt in' "$MOD/log/watcher.log" 2>/dev/null) || before=0
printf 'dead\n' > "$MOD/run/fake-health"
_i=0
while [ "$_i" -lt 80 ]; do
    after=$(grep -c 'next attempt in' "$MOD/log/watcher.log" 2>/dev/null) || after=0
    [ "$after" -gt "$before" ] && break
    sleep 0.1
    _i=$((_i + 1))
done
watchdog_stop
[ "$after" -gt "$before" ] || fail "backoff reset: no failed start after the heal:
$(cat "$MOD/log/watcher.log")"
tail=$(sed -n '/@@ after healthy @@/,$p' "$MOD/log/watcher.log")
printf '%s\n' "$tail" | grep -F 'next attempt in 1s' >/dev/null \
    || fail "backoff reset: the post-heal failure did not restart at 1s:
$tail"
if printf '%s\n' "$tail" | grep -F 'next attempt in 2s' >/dev/null; then
    fail "backoff reset: the failure count survived a healthy sample:
$tail"
fi
pass "a healthy sample resets the backoff"

# ---------- g. a sustained word acts once, not on every tick ----------

# Once the grace expires and the action has run, the clock starts again: three
# or four reports of the same word must produce exactly one start. Forgetting
# to reset the timestamp after acting (elapsed stays past the grace) would act
# on every following tick.
printf '== g. a sustained unhealthy word acts once, not on every tick\n'
reset_case dead
watchdog_start 2 2
sleep 4.2
watchdog_stop
n=$(calls start)
[ "$n" -eq 1 ] || fail "sustained dead: $n starts in 4 ticks, want exactly 1:
$(cat "$MOD/log/watcher.log")"
pass "a sustained word acts once"

# ---------- h. the shipped grace is 10 wall-clock seconds ----------

# R8.3: at WGU_RELOAD_INTERVAL=1 the old tick-count code acted after ~2s. This
# case uses the default grace (no WGU_UNHEALTHY_GRACE) and checks both halves:
# nothing by 9.5s, something by 12.5s.
printf '== h. the default grace is 10s, not two ticks\n'
reset_case dead
WGU_RELOAD_INTERVAL=1 WGU_BACKOFF_MAX=2 sh "$WATCHER" >> "$MOD/log/watcher.log" 2>&1 &
wpid=$!
sleep 9.5
[ ! -f "$MOD/run/calls" ] || fail "default grace: the watchdog acted before 10s:
$(cat "$MOD/run/calls")"
sleep 3
watchdog_stop
n=$(calls start)
[ "$n" -ge 1 ] || fail "default grace: no start after 12.5s:
$(cat "$MOD/log/watcher.log")"
pass "the default grace is 10s"

# ---------- i. TERM ends the watcher during an in-flight action ----------

# uninstall.sh TERMs the watcher and then stops the daemon; if the watcher
# waited out a long action it could start the daemon again afterwards. The
# watcher runs the action in the background and its trap kills it, so the
# watcher is gone well before the child's own duration.
printf '== i. TERM during an in-flight action exits at once\n'
reset_case dead
printf '6\n' > "$MOD/run/fake-slow"
watchdog_start
_i=0
while [ "$_i" -lt 50 ] && [ ! -f "$MOD/run/child.pid" ]; do
    sleep 0.1
    _i=$((_i + 1))
done
[ -f "$MOD/run/child.pid" ] \
    || fail "in-flight action: the watcher never started one:
$(cat "$MOD/log/watcher.log")"
child=$(cat "$MOD/run/child.pid")
kill -0 "$child" 2>/dev/null || fail "in-flight action: child $child is not alive"
_t0=$(date +%s)
watchdog_stop
_t1=$(date +%s)
[ "$((_t1 - _t0))" -le 2 ] \
    || fail "in-flight action: the watcher took $((_t1 - _t0))s to exit on TERM, want <= 2 (child runs 6s)"
if kill -0 "$child" 2>/dev/null; then
    fail "the action child (pid $child) outlived the watcher"
fi
pass "TERM kills the in-flight action"

# ---------- j. TERM ends the watcher during its idle sleep ----------
# The watcher spends nearly all its time in the interval sleep. A foreground
# sleep makes the shell defer the trap until the sleep returns, so the watcher
# stays alive for up to one interval (5 s) — exactly the window uninstall.sh
# waits before it gives up on the watcher. The sleep runs in the background and
# is waited for, so the trap fires at once.
#
# The shipped default interval is used on purpose (no WGU_RELOAD_INTERVAL):
# case i covers a TERM during an action, this one covers the 5 s idle sleep.

printf '== j. TERM during the idle sleep exits at once\n'
reset_case healthy
sh "$WATCHER" >> "$MOD/log/watcher.log" 2>&1 &
wpid=$!
# Let it reach the sleep.
sleep 1
_t0=$(date +%s)
kill -TERM "$wpid" 2>/dev/null || true
_rc=0
wait "$wpid" 2>/dev/null || _rc=$?
_t1=$(date +%s)
wpid=
[ "$_rc" -eq 0 ] || fail "idle sleep: the watcher exited $_rc on TERM, want 0:
$(cat "$MOD/log/watcher.log")"
[ "$((_t1 - _t0))" -le 2 ] \
    || fail "idle sleep: the watcher took $((_t1 - _t0))s to exit on TERM, want <= 2 (the default interval is 5s)"
pass "TERM interrupts the idle sleep"

# ---------- k. a healed action is marked supervised ----------

# G1. The watcher's own start/restart runs with WGU_SUPERVISED=1, which is how
# cmd_start/cmd_restart tell it from a human: under the marker they refuse to
# clear run/stopped. The stub records the marker it saw.
printf '== k. a healed action carries WGU_SUPERVISED=1\n'
reset_case dead
watchdog_start
sleep 2.5
watchdog_stop
grep -F 'start supervised=1' "$MOD/run/env" >/dev/null \
    || fail "healed start was not marked supervised:
$(cat "$MOD/run/env" 2>/dev/null)"
pass "a healed action is marked supervised"

# ---------- k2. a config reload is not marked supervised ----------

# `reload` already checks run/stopped itself (cli_test case h3), so the watcher
# does not mark that call. This pins the choice: if a future edit starts
# marking the reload too, this case says so and the F7 guard can be revisited.
printf '== k2. a config reload is not marked supervised\n'
reset_case healthy
watchdog_start
sleep 2
printf '\n# edited\n' >> "$MOD/etc/wireproxy.conf"
sleep 2.5
watchdog_stop
grep -F 'reload supervised=unset' "$MOD/run/env" >/dev/null \
    || fail "config reload carried WGU_SUPERVISED:
$(cat "$MOD/run/env" 2>/dev/null)"
pass "a config reload is not marked supervised"

# ---------- l. an empty answer warns exactly once ----------

# G3. `last` starts at a word no healthcheck can return, so an answer that is
# empty from the first tick warns once. Starting `last` at "" would make the
# first empty answer look unchanged and warn never, leaving the log with only
# the banner. No action may be taken for an unusable word.
printf '== l. an empty healthcheck warns exactly once\n'
reset_case ''
watchdog_start
sleep 4
watchdog_stop
n=$(grep -c 'no usable answer' "$MOD/log/watcher.log" 2>/dev/null) || n=0
[ "$n" -eq 1 ] || fail "empty healthcheck: $n 'no usable answer' warnings, want exactly 1:
$(cat "$MOD/log/watcher.log")"
[ ! -f "$MOD/run/calls" ] || fail "empty healthcheck: the watchdog acted:
$(cat "$MOD/run/calls")"
pass "an empty answer warns once and is not acted on"

printf 'PASS: watchdog_test.sh\n'
