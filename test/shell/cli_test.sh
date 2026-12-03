#!/bin/sh
# test/shell/cli_test.sh — the shell CLI is a single-process supervisor:
# start / stop / restart / reload / status / log / save-config / version, with
# no "tunnel" namespace and no second process.
#
# The test builds a throwaway module root under $TMPDIR and stubs bin/wg-user,
# so it needs no Go toolchain, no real binary and no network, and never touches
# /data/adb. Every CLI call runs with the fake root as the working directory and
# a relative $0, exactly how service.sh and the WebUI invoke it.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/wg-user-cli.XXXXXX")
MOD="$TMP/module"

cleanup() {
    # The stub daemon and the decoy both outlive the scripts that started them.
    # Kill them by the pids this script recorded, never via run/wg-user.pid:
    # that file deliberately holds a foreign pid in the stale-pidfile case.
    for p in ${daemon_pid:-} ${decoy:-} ${stranger:-} ${boot_holder:-} ${argv_holder:-} ${start_holder:-} ${_ticker:-}; do
        kill -KILL "$p" 2>/dev/null || true
        # Reap it: a killed background job is otherwise announced by the shell
        # ("Killed ...") after the test has already printed PASS.
        wait "$p" 2>/dev/null || true
    done
    # A case that fails before it recorded the pid still leaves a stub daemon
    # running; sweep whatever was started out of this run's throwaway root.
    for p in $(pgrep -f "$TMP/module/bin/wg-user" 2>/dev/null || true); do
        kill -KILL "$p" 2>/dev/null || true
    done
    rm -rf "$TMP"
}
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

# must_contain <needle> <haystack>
must_contain() {
    printf '%s\n' "$2" | grep -F -- "$1" >/dev/null || fail "missing '$1' in output:
$2"
}

# must_not_contain <needle> <haystack>
must_not_contain() {
    if printf '%s\n' "$2" | grep -F -- "$1" >/dev/null; then
        fail "unexpected '$1' in output:
$2"
    fi
}

# cli <args...> — run wg-user from the fake module root. Prints combined
# stdout+stderr; the caller checks the exit status.
cli() {
    ( cd "$MOD" && sh wg-user "$@" 2>&1 )
}

# cli_supervised <args...> — cli with WGU_SUPERVISED=1, the internal marker
# common/watchdog.sh puts on its heal calls. A supervised start/restart must
# not undo a deliberate stop.
cli_supervised() {
    ( cd "$MOD" && WGU_SUPERVISED=1 sh wg-user "$@" 2>&1 )
}

# cli_out <args...> — run wg-user and capture stdout only. healthcheck's
# stdout is a single word a watchdog parses, so a case that merged the stderr
# log lines into it could not assert the word at all.
cli_out() {
    ( cd "$MOD" && sh wg-user "$@" 2>/dev/null )
}

# cli_out_tmo <seconds> <args...> — cli_out with WGU_HEARTBEAT_TIMEOUT set.
cli_out_tmo() {
    _tmo=$1
    shift
    ( cd "$MOD" && WGU_HEARTBEAT_TIMEOUT="$_tmo" sh wg-user "$@" 2>/dev/null )
}

# big_log <marker> — write a >1 MiB log/wg-user.log whose first line is
# <marker>, so the rotation cases can prove the old bytes survived instead of
# being truncated away.
big_log() {
    { printf '%s\n' "$1"; dd if=/dev/zero bs=1024 count=2048 2>/dev/null | tr '\0' 'x'; } \
        > "$MOD/log/wg-user.log"
}

# start_of <pid> — field 22 (starttime) of /proc/<pid>/stat, the generation a
# lock records. awk only here: wg-user parses the same line in shell, and the
# test must not share that parser or a bug in it would hide itself.
start_of() {
    awk '{ sub(/^.*\) /, ""); print $20 }' "/proc/$1/stat" 2>/dev/null
}

# ---------- fake module root ----------

printf '== building fake module root\n'
mkdir -p "$MOD/bin" "$MOD/common" "$MOD/etc" "$MOD/run" "$MOD/log"
cp "$ROOT/wg-user" "$MOD/wg-user"
cp "$ROOT/common/util.sh" "$ROOT/common/abi.sh" "$MOD/common/"
printf 'id=wg-user\nname=wg-user\nversion=0.9.9\nversionCode=1\n' > "$MOD/module.prop"
printf '[Interface]\nAddress = 10.0.0.2/32\n' > "$MOD/etc/wireproxy.conf"

cat > "$MOD/bin/wg-user" <<'STUB'
#!/bin/sh
# Stand-in for the Go daemon. `run` writes a fixed log, then stays up: that is
# all the CLI's start/stop/status/log paths care about. Every invocation is
# appended to run/stub-calls so the tests can assert which subcommands ran (and
# how often) without timing races.
calls="$(dirname -- "$0")/../run/stub-calls"
case "${1:-run}" in
    run)
        printf '%s\n' "$*" >> "$calls"
        i=0
        while [ "$i" -lt 10 ]; do
            printf 'stub log line %s\n' "$i"
            i=$((i + 1))
        done
        while :; do sleep 1; done
        ;;
    configtest)
        printf '%s\n' "$*" >> "$calls"
        # The staged file is named by -c; a config containing INVALID stands in
        # for the Go parser rejecting it.
        staged=""
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "-c" ]; then shift; staged="${1:-}"; fi
            shift
        done
        if [ -n "$staged" ] && grep -q INVALID "$staged" 2>/dev/null; then
            printf 'configtest: %s: unknown section\n' "$staged" >&2
            exit 2
        fi
        printf 'Config OK\n'
        ;;
    version)
        printf '%s\n' "$*" >> "$calls"
        printf 'wg-user 0.9.9\n'
        ;;
    *)
        printf 'wg-user: unknown subcommand\n' >&2
        exit 2
        ;;
esac
STUB
chmod 0755 "$MOD/bin/wg-user"

# ---------- status when stopped ----------

printf '== status (stopped)\n'
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 1 ] || fail "status (stopped): exit $rc, want 1
$out"
must_contain 'wg-user: stopped' "$out"
must_not_contain 'tunnel:' "$out"

# ---------- the tunnel namespace is gone ----------

printf '== tunnel status is an unknown subcommand\n'
rc=0
out=$(cli tunnel status) || rc=$?
[ "$rc" -eq 2 ] || fail "tunnel status: exit $rc, want 2
$out"
must_contain 'unknown subcommand' "$out"

# ---------- start ----------

printf '== start\n'
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start: exit $rc, want 0
$out"
[ -f "$MOD/run/wg-user.pid" ] || fail "start: no run/wg-user.pid"
pid=$(cat "$MOD/run/wg-user.pid")
daemon_pid=$pid
kill -0 "$pid" 2>/dev/null || fail "start: pid $pid is not alive"
[ -f "$MOD/log/wg-user.log" ] || fail "start: no log/wg-user.log"

# ---------- status while running, before the daemon wrote run/state ----------

printf '== status (running, no state file)\n'
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (running): exit $rc, want 0
$out"
must_contain "wg-user: running (pid $pid)" "$out"
must_contain 'transport: unknown' "$out"

# ---------- status reads run/state ----------

printf '== status (running, state file written)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\nupdated=1763000000\n' \
    "$pid" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (with state): exit $rc, want 0
$out"
must_contain "wg-user: running (pid $pid)" "$out"
must_contain 'transport: wss://example.com:443 (connected)' "$out"
# A state file without transport_error or heartbeat (0.3.2 wrote only the five
# older keys) must not grow either new line: an old daemon is not a sick one.
must_not_contain 'last error:' "$out"
must_not_contain 'heartbeat:' "$out"

# ---------- status says why: last transport error + heartbeat age ----------
# The state file's transport_error answers "why is it not connected" and its
# heartbeat answers "is the daemon still alive", so status can report both
# without parsing the log.

# 10a. a fresh heartbeat and a recorded error: both lines, no warning.
printf '== status (fresh heartbeat, last error)\n'
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=reconnecting\ntransport_detail=wss://example.com:443\ntransport_error=wstunnel: dial: i/o timeout\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$now" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (fresh heartbeat): exit $rc, want 0
$out"
must_contain 'transport: wss://example.com:443 (reconnecting)' "$out"
must_contain 'last error: wstunnel: dial: i/o timeout' "$out"
must_contain 'heartbeat: ' "$out"
must_not_contain 'WARN' "$out"

# 10b. a heartbeat 600s old is wedged, not slow: the offset keeps the test
# from racing its own runtime (a 46s offset would flip at the boundary).
printf '== status (stale heartbeat)\n'
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\ntransport_error=\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$((now - 600))" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (stale heartbeat): exit $rc, want 0
$out"
must_contain 'heartbeat is 6' "$out"
must_contain 'daemon heartbeat is ' "$out"
must_contain 'WARN' "$out"
# An empty transport_error is healthy, not an error: no line for it.
must_not_contain 'last error:' "$out"

# 10c. an old state file has no heartbeat key: silence, not a scary warning.
printf '== status (old state file, no heartbeat key)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\nupdated=1763000000\n' \
    "$pid" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (no heartbeat key): exit $rc, want 0
$out"
must_contain 'transport: wss://example.com:443 (connected)' "$out"
must_not_contain 'heartbeat:' "$out"
must_not_contain 'heartbeat is' "$out"

# 10d. a heartbeat in the future means the clock moved backwards: clamp the age
# to 0 instead of printing a negative number of seconds.
printf '== status (heartbeat in the future)\n'
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\ntransport_error=\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$((now + 600))" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (future heartbeat): exit $rc, want 0
$out"
must_contain 'heartbeat: 0s ago' "$out"
must_not_contain 'heartbeat: -' "$out"

# 10e. a heartbeat written with a leading zero must not abort status: mksh (and
# bash's $(( ))) reads "009" as an invalid octal and kills the whole command
# under `set -e`, which is the one thing a status command may never do. The
# daemon writes the heartbeat with %d, so a leading zero is corruption, not the
# number it resembles: heartbeat_age reports it as unknown and status prints no
# age at all. Reading 009 as the decimal 9 would print "heartbeat: 9s ago" (or
# a 1970-era age) as if it were real, which is what "no bogus number" rules out.
printf '== status (heartbeat with a leading zero)\n'
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\ntransport_error=\nupdated=%s\nheartbeat=009\n' \
    "$pid" "$now" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (leading-zero heartbeat): exit $rc, want 0
$out"
must_contain "wg-user: running (pid $pid)" "$out"
# No age line at all: 009 is unknown, not a number of seconds. A parsing bug
# that read it as 9 would print "heartbeat: 9s ago"; the decimal() normalise
# would print a 1970-era age. Both are the bogus number this case forbids.
must_not_contain 'heartbeat:' "$out"
must_not_contain '9s ago' "$out"

# ---------- log ----------

printf '== log 5\n'
rc=0
out=$(cli log 5) || rc=$?
[ "$rc" -eq 0 ] || fail "log 5: exit $rc, want 0
$out"
lines=$(printf '%s\n' "$out" | wc -l | tr -d ' ')
[ "$lines" -eq 5 ] || fail "log 5: printed $lines lines, want 5
$out"
first=$(printf '%s\n' "$out" | head -n 1)
last=$(printf '%s\n' "$out" | tail -n 1)
[ "$first" = 'stub log line 5' ] || fail "log 5: first line '$first', want 'stub log line 5'"
[ "$last" = 'stub log line 9' ] || fail "log 5: last line '$last', want 'stub log line 9'"

# ---------- stop ----------

printf '== stop\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop: exit $rc, want 0
$out"
[ ! -f "$MOD/run/wg-user.pid" ] || fail "stop: run/wg-user.pid still present"
! kill -0 "$pid" 2>/dev/null || fail "stop: pid $pid still alive"

# ---------- status ignores a stale state file once the process is gone ----------

printf '== status (stopped, stale state file)\n'
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 1 ] || fail "status (stopped again): exit $rc, want 1
$out"
must_contain 'wg-user: stopped' "$out"
must_not_contain 'transport:' "$out"
must_not_contain 'tunnel:' "$out"

# ---------- a stale pidfile must not name an unrelated live process ----------
# pidfiles in /data/adb outlive crashes and unclean reboots; after PID reuse the
# pid can belong to anything. Trusting it would report "already running" (so the
# module never comes up) or SIGTERM a stranger as root.

printf '== stale pidfile (pid reused by another process)\n'
# The decoy is deliberately the weakest case: a live stranger that even carries
# our binary's path in its argv (at argv[3], not argv[0]). A substring match
# adopts it; only an argv-position check rejects it. Launched through a
# subshell so this shell does not track it as a job (a "Killed" notice would
# pollute the output).
( sh -c 'while :; do sleep 1; done' "$MOD/bin/wg-user" & printf '%s\n' "$!" > "$TMP/decoy.pid" )
decoy=$(cat "$TMP/decoy.pid")

# (a) status must not claim the stranger is our daemon.
printf '%s\n' "$decoy" > "$MOD/run/wg-user.pid"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 1 ] || fail "status (stale pidfile): exit $rc, want 1
$out"
must_contain 'wg-user: stopped' "$out"
must_not_contain 'transport:' "$out"

# (b) stop must not signal it. The pidfile still names the stranger here, so
# this is the assertion that bites when cmd_stop trusts the file blindly.
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (stale pidfile): exit $rc, want 0
$out"
[ ! -f "$MOD/run/wg-user.pid" ] || fail "stop (stale pidfile): run/wg-user.pid still present"
kill -0 "$decoy" 2>/dev/null \
    || fail "stop signalled an unrelated process (pid $decoy is gone)"

# (c) start must not believe "already running": put the stale pid back and
# require a fresh daemon under a different, live pid.
printf '%s\n' "$decoy" > "$MOD/run/wg-user.pid"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (stale pidfile): exit $rc, want 0
$out"
must_not_contain 'already running' "$out"
[ -f "$MOD/run/wg-user.pid" ] || fail "start (stale pidfile): no run/wg-user.pid"
pid=$(cat "$MOD/run/wg-user.pid")
daemon_pid=$pid
[ "$pid" != "$decoy" ] || fail "start (stale pidfile): pidfile still names the decoy pid $decoy"
kill -0 "$pid" 2>/dev/null || fail "start (stale pidfile): pid $pid is not alive"

# ---------- run/state's pid must match the pidfile's ----------
# The state file carries a pid for exactly this reason: another daemon's
# transport must never be reported as ours.

printf '== status (state pid does not match the pidfile)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://other.example:443\nupdated=1763000000\n' \
    "$decoy" > "$MOD/run/state"
rc=0
out=$(cli status) || rc=$?
[ "$rc" -eq 0 ] || fail "status (state pid mismatch): exit $rc, want 0
$out"
must_contain "wg-user: running (pid $pid)" "$out"
must_contain 'transport: unknown' "$out"
must_not_contain 'wss://other.example:443' "$out"

rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after stale pidfile): exit $rc, want 0
$out"
kill -0 "$decoy" 2>/dev/null \
    || fail "stop signalled the unrelated process (pid $decoy is gone)"
must_not_contain 'wg-user not running' "$out"

# ---------- save-config validates + copies; the watcher owns the restart ----------
# service.sh's watcher restarts the daemon whenever etc/wireproxy.conf's mtime
# changes. save-config must not also stop+start: that is two restarts per WebUI
# save (and two concurrent restarts can leave a dead pid in run/wg-user.pid).

printf '== save-config\n'
calls="$MOD/run/stub-calls"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (before save-config): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
runs_before=$(grep -c '^run' "$calls" 2>/dev/null || true)

printf '[Interface]\nAddress = 10.0.0.9/32\n' > "$TMP/new.conf"
rc=0
out=$(cli save-config "$TMP/new.conf") || rc=$?
[ "$rc" -eq 0 ] || fail "save-config: exit $rc, want 0
$out"
cmp -s "$TMP/new.conf" "$MOD/etc/wireproxy.conf" \
    || fail "save-config: etc/wireproxy.conf was not replaced"
# (a) the staged file itself was validated, not the live config.
grep -F -x -- "configtest -c $TMP/new.conf" "$calls" >/dev/null \
    || fail "save-config did not configtest the staged file:
$(cat "$calls")"
# (b) no restart from save-config: same daemon, same pid, no new `run`.
[ -f "$MOD/run/wg-user.pid" ] || fail "save-config: daemon pidfile disappeared"
[ "$(cat "$MOD/run/wg-user.pid")" = "$daemon_pid" ] \
    || fail "save-config restarted the daemon (pid ${daemon_pid} -> $(cat "$MOD/run/wg-user.pid"))"
runs_after=$(grep -c '^run' "$calls" 2>/dev/null || true)
[ "$runs_after" = "$runs_before" ] \
    || fail "save-config started the daemon $((runs_after - runs_before)) time(s); the watcher owns that restart"
must_contain 'within ~5s' "$out"

# (c) a config that fails configtest is rejected before it lands on disk.
printf '== save-config rejects an invalid config\n'
cp -f "$MOD/etc/wireproxy.conf" "$TMP/before-bad.conf"
printf '[Interface]\nINVALID\n' > "$TMP/bad.conf"
rc=0
out=$(cli save-config "$TMP/bad.conf") || rc=$?
[ "$rc" -ne 0 ] || fail "save-config accepted a config that failed configtest
$out"
cmp -s "$TMP/before-bad.conf" "$MOD/etc/wireproxy.conf" \
    || fail "save-config replaced the live config with an invalid file"
must_contain 'configtest FAILED' "$out"
[ "$(cat "$MOD/run/wg-user.pid")" = "$daemon_pid" ] \
    || fail "save-config restarted the daemon after a failed configtest"

rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after save-config): exit $rc, want 0
$out"

# ---------- healthcheck: the one word a watchdog parses ----------
# A watchdog polls `wg-user healthcheck` every 5s and acts on the answer.
# Its stdout is the whole interface: exactly one of healthy|stopped|dead|stale
# and nothing else, with exit 0 for healthy|stopped and 1 for dead|stale.

printf '== healthcheck (healthy)\n'
# 11a. a running daemon with a fresh heartbeat.
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (before healthcheck): exit $rc, want 0
$out"
pid=$(cat "$MOD/run/wg-user.pid")
daemon_pid=$pid
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\ntransport_detail=wss://example.com:443\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$now" > "$MOD/run/state"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 0 ] || fail "healthcheck (healthy): exit $rc, want 0
$out"
[ "$out" = healthy ] || fail "healthcheck (healthy): stdout '$out', want 'healthy'"
lines=$(cli_out healthcheck | wc -l | tr -d ' ')
[ "$lines" -eq 1 ] || fail "healthcheck (healthy): $lines stdout lines, want 1"

# 11c. a heartbeat 120s old is stale: the daemon is up but not ticking.
printf '== healthcheck (stale heartbeat)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$((now - 120))" > "$MOD/run/state"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (stale): exit $rc, want 1
$out"
[ "$out" = stale ] || fail "healthcheck (stale): stdout '$out', want 'stale'"

# 11e. WGU_HEARTBEAT_TIMEOUT overrides the 45s default: a heartbeat 10s old is
# healthy under the default and stale under a 5s timeout. Both halves are
# asserted, so the case proves the override is read.
printf '== healthcheck (WGU_HEARTBEAT_TIMEOUT overrides the default)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\nupdated=%s\nheartbeat=%s\n' \
    "$pid" "$now" "$((now - 10))" > "$MOD/run/state"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 0 ] || fail "healthcheck (10s heartbeat, default timeout): exit $rc, want 0
$out"
[ "$out" = healthy ] || fail "healthcheck (10s heartbeat, default timeout): stdout '$out', want 'healthy'"
rc=0
out=$(cli_out_tmo 5 healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (WGU_HEARTBEAT_TIMEOUT=5): exit $rc, want 1
$out"
[ "$out" = stale ] || fail "healthcheck (WGU_HEARTBEAT_TIMEOUT=5): stdout '$out', want 'stale'"

# 11f. a heartbeat written with a leading zero must not crash the script: mksh
# reads "09" as an invalid octal and aborts under `set -e`, which would leave
# the watchdog with no answer at all. The daemon writes %d, so 09 is corruption,
# not the number 9: heartbeat_age reports it as unknown and the daemon as stale.
printf '== healthcheck (heartbeat with a leading zero)\n'
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\nupdated=%s\nheartbeat=09\n' \
    "$pid" "$now" > "$MOD/run/state"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (leading zero): exit $rc, want 1
$out"
[ "$out" = stale ] || fail "healthcheck (leading zero): stdout '$out', want 'stale'"

# 11b. no pidfile, or a pidfile naming a stranger: the daemon is dead.
printf '== healthcheck (dead)\n'
rm -f "$MOD/run/wg-user.pid"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (no pidfile): exit $rc, want 1
$out"
[ "$out" = dead ] || fail "healthcheck (no pidfile): stdout '$out', want 'dead'"
# The decoy is alive but is not our daemon: a stranger's pid is not a daemon.
printf '%s\n' "$decoy" > "$MOD/run/wg-user.pid"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (foreign pid): exit $rc, want 1
$out"
[ "$out" = dead ] || fail "healthcheck (foreign pid): stdout '$out', want 'dead'"

# A pidfile that names a pid which has already exited: the daemon is dead even
# though run/state still looks fresh (a crashed daemon leaves both behind).
# The dead branch is the one the watchdog acts on, so it must answer `dead`.
printf '== healthcheck (pidfile naming an exited pid)\n'
sh -c 'exit 0' &
_dead=$!
wait "$_dead" 2>/dev/null || true
now=$(date +%s)
printf 'pid=%s\ntransport=wstunnel\ntransport_state=connected\nupdated=%s\nheartbeat=%s\n' \
    "$_dead" "$now" "$now" > "$MOD/run/state"
printf '%s\n' "$_dead" > "$MOD/run/wg-user.pid"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 1 ] || fail "healthcheck (exited pid): exit $rc, want 1
$out"
[ "$out" = dead ] || fail "healthcheck (exited pid): stdout '$out', want 'dead'"

# 11d. run/stopped wins over everything: the user asked for the daemon to be
# down, so a missing pidfile is not "dead" and an old heartbeat is not
# "stale" — the watchdog must not resurrect it.
printf '== healthcheck (stopped)\n'
: > "$MOD/run/stopped"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 0 ] || fail "healthcheck (stopped): exit $rc, want 0
$out"
[ "$out" = stopped ] || fail "healthcheck (stopped): stdout '$out', want 'stopped'"
rm -f "$MOD/run/wg-user.pid"
rc=0
out=$(cli_out healthcheck) || rc=$?
[ "$rc" -eq 0 ] || fail "healthcheck (stopped, no pidfile): exit $rc, want 0
$out"
[ "$out" = stopped ] || fail "healthcheck (stopped, no pidfile): stdout '$out', want 'stopped'"

# Hand the daemon its pidfile back and take the sentinel away again, so the
# cases below start from a clean, stopped module.
rm -f "$MOD/run/stopped"
printf '%s\n' "$daemon_pid" > "$MOD/run/wg-user.pid"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after healthcheck): exit $rc, want 0
$out"

# ---------- g. two concurrent starts cannot make two daemons ----------

# The watchdog heals in the background, so `wg-user start` now has a second
# caller: a manual start can race the watchdog's. run/lock serialises the two,
# so exactly one daemon is launched and the other sees it running. The lock is
# also checked for staleness: a lock left behind by a killed command must not
# wedge every later command.

printf '== concurrent start is serialised by run/lock\n'
runs_before=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_before=0
# 999999999 is above Linux's pid_max, so it cannot name a live process: this is
# a lock whose holder is gone.
mkdir -p "$MOD/run/lock"
printf '999999999\n' > "$MOD/run/lock/pid"
( _rc=0; cli start > "$TMP/start-a.log" 2>&1 || _rc=$?; printf '%s\n' "$_rc" > "$TMP/start-a.rc" ) &
_a=$!
( _rc=0; cli start > "$TMP/start-b.log" 2>&1 || _rc=$?; printf '%s\n' "$_rc" > "$TMP/start-b.rc" ) &
_b=$!
wait "$_a" || true
wait "$_b" || true
[ "$(cat "$TMP/start-a.rc")" = 0 ] || fail "concurrent start A exited $(cat "$TMP/start-a.rc"), want 0:
$(cat "$TMP/start-a.log")"
[ "$(cat "$TMP/start-b.rc")" = 0 ] || fail "concurrent start B exited $(cat "$TMP/start-b.rc"), want 0:
$(cat "$TMP/start-b.log")"
runs_after=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_after=0
[ "$((runs_after - runs_before))" -eq 1 ] \
    || fail "two concurrent starts launched $((runs_after - runs_before)) daemons, want exactly 1:
$(cat "$MOD/run/stub-calls")"
cat "$TMP/start-a.log" "$TMP/start-b.log" | grep -F 'already running' >/dev/null \
    || fail "neither concurrent start noticed the daemon the other had started:
$(cat "$TMP/start-a.log")
$(cat "$TMP/start-b.log")"
[ ! -e "$MOD/run/lock" ] || fail "run/lock leaked after both starts finished"
pid=$(cat "$MOD/run/wg-user.pid")
daemon_pid=$pid
kill -0 "$pid" 2>/dev/null || fail "concurrent start: pid $pid is not alive"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the concurrent starts): exit $rc, want 0
$out"

# ---------- h. the stop sentinel ----------

# `stop` writes run/stopped and `start` removes it. The sentinel is what keeps
# the watchdog from resurrecting a daemon the user stopped on purpose.

printf '== stop writes the sentinel, start removes it\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (sentinel): exit $rc, want 0
$out"
[ -f "$MOD/run/stopped" ] || fail "stop did not write run/stopped"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (sentinel): exit $rc, want 0
$out"
[ ! -e "$MOD/run/stopped" ] || fail "start did not remove run/stopped"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null || fail "start (sentinel): pid $daemon_pid is not alive"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (sentinel, second): exit $rc, want 0
$out"
[ -f "$MOD/run/stopped" ] || fail "the second stop did not write run/stopped"
[ ! -e "$MOD/run/wg-user.pid" ] || fail "stop (sentinel): run/wg-user.pid still present"

# A *failed* start must not clear the sentinel: the user asked for the daemon
# to be down, and a broken install is not a reason to let the watchdog (or a
# later config edit) bring it back.
printf '== h2. a failed start does not erase a deliberate stop\n'
chmod -x "$MOD/bin/wg-user"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -ne 0 ] || fail "start without a binary exited $rc, want non-zero
$out"
[ -f "$MOD/run/stopped" ] || fail "a failed start erased run/stopped"
chmod 0755 "$MOD/bin/wg-user"

# ---------- h2b. a supervised start does not undo a deliberate stop ----------

# G1. The watchdog samples the health, then calls `start`; a `stop` the user
# runs in between writes run/stopped, and the supervised start would erase it
# and bring the daemon back. The watcher marks its own call with
# WGU_SUPERVISED=1 and cmd_start must then refuse: exit 0 (the watcher must
# not log a failure), no daemon, sentinel intact, lock released.
#
# A human or service.sh start leaves the marker unset — case h above proves it
# still clears the sentinel and starts the daemon.

printf '== h2b. a supervised start does not undo a deliberate stop\n'
[ -f "$MOD/run/stopped" ] || fail "supervised start: run/stopped is missing before the case"
[ ! -e "$MOD/run/wg-user.pid" ] || fail "supervised start: a pidfile exists before the case"
runs_before=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_before=0
rc=0
out=$(cli_supervised start) || rc=$?
[ "$rc" -eq 0 ] || fail "supervised start: exit $rc, want 0
$out"
[ ! -e "$MOD/run/wg-user.pid" ] || fail "supervised start launched the daemon"
[ -f "$MOD/run/stopped" ] || fail "supervised start removed run/stopped"
[ ! -e "$MOD/run/lock" ] || fail "supervised start left run/lock behind (the lock must be released)"
runs_after=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_after=0
[ "$runs_after" = "$runs_before" ] \
    || fail "supervised start ran the daemon binary ($runs_before -> $runs_after run calls):
$out"
must_contain 'not starting: the user stopped the daemon' "$out"

# ---------- h2c. a supervised restart does not undo a deliberate stop ----------

# A restart is stop+start, so it must refuse before the stop half as well.
# The fixture is the contradictory state that pins the order: the daemon is
# running *and* the sentinel says the user stopped it. The refusal comes
# before anything else, so the running daemon must not be signalled, the
# sentinel must survive, and nothing may be started.

printf '== h2c. a supervised restart does not undo a deliberate stop\n'
rm -f "$MOD/run/stopped"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "supervised restart: the fixture start failed: exit $rc
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null || fail "supervised restart: the fixture daemon is not alive"
: > "$MOD/run/stopped"
runs_before=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_before=0
rc=0
out=$(cli_supervised restart) || rc=$?
[ "$rc" -eq 0 ] || fail "supervised restart: exit $rc, want 0
$out"
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "supervised restart stopped the running daemon (the refusal must come before the stop)"
[ -f "$MOD/run/stopped" ] || fail "supervised restart removed run/stopped"
[ ! -e "$MOD/run/lock" ] || fail "supervised restart left run/lock behind (the lock must be released)"
runs_after=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_after=0
[ "$runs_after" = "$runs_before" ] \
    || fail "supervised restart ran the daemon binary ($runs_before -> $runs_after run calls):
$out"
must_contain 'not starting: the user stopped the daemon' "$out"
must_not_contain 'stopping wg-user' "$out"
# The fixture daemon must go, and the sentinel must be back, so the next case
# (h3) starts from the state it expects.
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "supervised restart: the fixture stop failed: exit $rc
$out"
[ -f "$MOD/run/stopped" ] || fail "the fixture stop did not write run/stopped"

# ---------- h3. reload while stopped is a no-op ----------
# A user `stop` writes run/stopped; the watcher's health sample can be up to one
# interval old, so a `reload` (from the watcher's config branch, or a human)
# would otherwise restart the daemon and erase the sentinel. `reload` checks the
# sentinel first, under the lock, and returns 0 without touching anything.

printf '== h3. reload while stopped does not restart the daemon\n'
[ -f "$MOD/run/stopped" ] || fail "test fixture: run/stopped is missing before the reload case"
runs_before=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_before=0
tests_before=$(grep -c '^configtest' "$MOD/run/stub-calls" 2>/dev/null) || tests_before=0
rc=0
out=$(cli reload) || rc=$?
[ "$rc" -eq 0 ] || fail "reload while stopped: exit $rc, want 0
$out"
[ ! -e "$MOD/run/wg-user.pid" ] || fail "reload while stopped started the daemon"
[ -f "$MOD/run/stopped" ] || fail "reload while stopped removed the stop sentinel"
runs_after=$(grep -c '^run' "$MOD/run/stub-calls" 2>/dev/null) || runs_after=0
[ "$runs_after" = "$runs_before" ] \
    || fail "reload while stopped launched a daemon ($runs_before -> $runs_after run calls):
$out"
tests_after=$(grep -c '^configtest' "$MOD/run/stub-calls" 2>/dev/null) || tests_after=0
[ "$tests_after" = "$tests_before" ] \
    || fail "reload validated the config while stopped; the sentinel check must come before any validation:
$out"
must_contain 'stopped by the user' "$out"

# ---------- i. a lock held by a live stranger is stale ----------
# A lock in /data/adb outlives crashes and reboots. After a reboot the recorded
# pid is normally reused by an unrelated process, so `kill -0` alone would call
# that lock live forever: every start/stop would wait 5 s and fail, and the
# module could not be started at all. R9: a lock is live only when the pid is
# alive, the boot id matches and the pid's *starttime* is the one the lock
# recorded — a recycled pid is a different generation.

printf '== i. a lock held by a live unrelated process is stolen\n'
sleep 60 >/dev/null 2>&1 &
stranger=$!
_hs=$(start_of "$stranger")
[ -n "$_hs" ] || fail "test fixture: cannot read starttime of pid $stranger"
mkdir -p "$MOD/run/lock"
printf '%s\n' "$stranger" > "$MOD/run/lock/pid"
cat /proc/sys/kernel/random/boot_id > "$MOD/run/lock/boot"
printf '%s\n' "$((_hs + 1))" > "$MOD/run/lock/start"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (lock held by a live stranger): exit $rc, want 0
$out"
kill -0 "$stranger" 2>/dev/null \
    || fail "start killed the stranger (pid $stranger is gone)"
[ ! -e "$MOD/run/lock" ] || fail "the stolen lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null || fail "start (live stranger): pid $daemon_pid is not alive"

# ---------- j. a lock from before the last boot is stale ----------
# The holder is alive and its starttime is recorded correctly, so pid and
# generation both say "live". Only the boot id can tell a pre-reboot lock
# (whose pid was recycled) from a real one.

printf '== j. a lock taken before the last boot is stolen\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the boot-id case): exit $rc, want 0
$out"
( sh -c 'while :; do sleep 1; done' wg-user >/dev/null 2>&1 & printf '%s\n' "$!" > "$TMP/boot-holder.pid" )
boot_holder=$(cat "$TMP/boot-holder.pid")
_bh=$(start_of "$boot_holder")
[ -n "$_bh" ] || fail "test fixture: cannot read starttime of pid $boot_holder"
mkdir -p "$MOD/run/lock"
printf '%s\n' "$boot_holder" > "$MOD/run/lock/pid"
printf '00000000-0000-0000-0000-000000000000\n' > "$MOD/run/lock/boot"
printf '%s\n' "$_bh" > "$MOD/run/lock/start"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (lock from another boot): exit $rc, want 0
$out"
kill -0 "$boot_holder" 2>/dev/null \
    || fail "start killed the holder (pid $boot_holder is gone)"
[ ! -e "$MOD/run/lock" ] || fail "the stale boot-id lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -KILL "$boot_holder" 2>/dev/null || true
wait "$boot_holder" 2>/dev/null || true

# ---------- k. a pid-less lock is judged by its age ----------
# The mkdir -> write-pid window (or a crash inside it) can leave a lock with no
# pid at all; no pid rule can judge it, so its directory mtime decides. Both
# halves are cheap here (the honoured half costs the waiter's 5 s budget), and
# both matter: an age-less rule wedges forever, while an always-steal rule
# breaks a live writer's lock.

printf '== k. a pid-less lock older than the grace is stolen\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the pid-less case): exit $rc, want 0
$out"
rm -rf "$MOD/run/lock"
mkdir -p "$MOD/run/lock"
# touch -t is the test host's tool; the device only ever reads the mtime.
touch -t 202001010000 "$MOD/run/lock"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (pid-less stale lock): exit $rc, want 0
$out"
[ ! -e "$MOD/run/lock" ] || fail "the pid-less stale lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null || fail "start (pid-less lock): pid $daemon_pid is not alive"

# The other half: a *fresh* pid-less lock belongs to a writer that has not yet
# written its pid, so it must be honoured. The waiter spends its 5 s budget and
# errors; stealing it here would be how two starts run at once.
#
# "Fresh" must not depend on the wall clock. With the lock's mtime set to now,
# the waiter's own 5 s budget (and any scheduling delay on a loaded CPU) can
# push the lock past LOCK_STALE (10 s) before the age is read, and then the
# age rule legitimately steals it -- the product is right, the premise is not.
# A future mtime is the deterministic form of "fresh": lock_age clamps a
# negative age to 0, so this lock stays fresh for as long as the test runs,
# whatever the schedule does.
printf '== k2. a fresh pid-less lock is honoured\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the fresh pid-less case): exit $rc, want 0
$out"
rm -rf "$MOD/run/lock"
mkdir -p "$MOD/run/lock"
touch -t 209912312359 "$MOD/run/lock"
_mt=$(stat -c %Y "$MOD/run/lock" 2>/dev/null) || _mt=0
_now=$(date +%s) || _now=0
[ "$_mt" -gt "$_now" ] \
    || fail "test fixture: the lock's mtime ($_mt) is not in the future ($_now), so the lock is not fresh"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -ne 0 ] || fail "start (fresh pid-less lock) exited 0, want non-zero
$out"
[ -d "$MOD/run/lock" ] || fail "start stole a fresh pid-less lock from its writer"
must_contain 'another wg-user command is running' "$out"
rm -rf "$MOD/run/lock"

# A waiter that was killed while it held the steal marker leaves that marker
# behind, and a marker nobody owns would block every later takeover: the
# module could never be started again. An old marker is reclaimed.
printf '== k3. a leftover steal marker does not block a takeover\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the steal-marker case): exit $rc, want 0
$out"
rm -rf "$MOD/run/lock"
mkdir -p "$MOD/run/lock/steal"
touch -t 202001010000 "$MOD/run/lock" "$MOD/run/lock/steal"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (leftover steal marker): exit $rc, want 0
$out"
[ ! -e "$MOD/run/lock" ] || fail "the lock with a leftover steal marker was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "start (steal marker): pid $daemon_pid is not alive"

# If `stat -c %Y` is unavailable there is no mtime to age a pid-less lock by.
# Honouring it forever would wedge every later command (5 s + exit 1 each), so
# the attempt falls back to counting polls: a lock that stays pid-less for the
# whole budget is stolen. A PATH stub makes wg-user's own stat call fail; the
# rest of PATH still finds sh/sleep/cat.
printf '== k4. a pid-less lock is reclaimed when stat is unavailable\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the no-stat case): exit $rc, want 0
$out"
rm -rf "$MOD/run/lock"
mkdir -p "$MOD/run/lock" "$TMP/nostat"
cat > "$TMP/nostat/stat" <<'NOSTAT'
#!/bin/sh
exit 1
NOSTAT
chmod 0755 "$TMP/nostat/stat"
rc=0
out=$( cd "$MOD" && PATH="$TMP/nostat:$PATH" sh wg-user start 2>&1 ) || rc=$?
[ "$rc" -eq 0 ] || fail "start (pid-less lock, no stat): exit $rc, want 0
$out"
[ ! -e "$MOD/run/lock" ] || fail "a pid-less lock wedged every command when stat is unavailable"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "start (no stat): pid $daemon_pid is not alive"

# ---------- l. restart holds the lock across the stop+start pair ----------
# A user `stop` (or uninstall.sh's) that lands between a restart's stop and its
# start writes run/stopped; without a lock across the pair the following start
# clears it and brings the daemon back after a deliberate stop. The restart
# keeps one lock level for the whole pair, so the concurrent stop waits and
# then wins. WGU_TEST_RESTART_PAUSE is the test-only hook that makes the window
# deterministic.

printf '== l. restart holds the lock across the stop+start pair\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the restart pair): exit $rc, want 0
$out"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (before the restart pair): exit $rc, want 0
$out"
( cd "$MOD" && WGU_TEST_RESTART_PAUSE=2 sh wg-user restart > "$TMP/restart.log" 2>&1; printf '%s\n' "$?" > "$TMP/restart.rc" ) &
_restart=$!
# The pause starts once cmd_stop has removed the pidfile.
_i=0
while [ "$_i" -lt 100 ] && [ -f "$MOD/run/wg-user.pid" ]; do
    sleep 0.1
    _i=$((_i + 1))
done
[ ! -f "$MOD/run/wg-user.pid" ] || fail "the restart did not stop the daemon:
$(cat "$TMP/restart.log")"
# The concurrent stop must block on the restart's lock, not slip into the gap.
( cd "$MOD" && sh wg-user stop > "$TMP/stop-during.log" 2>&1; printf '%s\n' "$?" > "$TMP/stop-during.rc" ) &
_stop=$!
wait "$_restart" || true
wait "$_stop" || true
[ "$(cat "$TMP/restart.rc")" = 0 ] || fail "restart exited $(cat "$TMP/restart.rc"), want 0:
$(cat "$TMP/restart.log")"
[ "$(cat "$TMP/stop-during.rc")" = 0 ] || fail "the concurrent stop exited $(cat "$TMP/stop-during.rc"), want 0:
$(cat "$TMP/stop-during.log")"
[ -f "$MOD/run/stopped" ] \
    || fail "the concurrent stop's sentinel was erased by the restart:
$(cat "$TMP/restart.log")
$(cat "$TMP/stop-during.log")"
[ ! -e "$MOD/run/wg-user.pid" ] \
    || fail "the daemon is still running after the concurrent stop:
$(cat "$TMP/restart.log")
$(cat "$TMP/stop-during.log")"

# ---------- l2. the restart pause hook defaults to 0 ----------
# WGU_TEST_RESTART_PAUSE is only for case l. Its default must stay 0: the pair
# normally has nothing between stop and start, so the gap while the daemon is
# down is milliseconds. A default of 2 (or the cap) would leave the service
# down for seconds on every plain `restart`, and no other case would notice.

printf '== l2. restart without WGU_TEST_RESTART_PAUSE does not pause\n'
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (before the default-pause case): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
# Time the plain restart with a 0.1 s ticker instead of looking for a gap in
# the pidfile: the stop+start window is milliseconds, so polling misses it. One
# tick per 0.1 s keeps working with a 1 s-resolution `date`.
: > "$TMP/ticks"
( while :; do printf 'x' >> "$TMP/ticks"; sleep 0.1; done ) &
_ticker=$!
rc=0
out=$(cli restart) || rc=$?
kill -TERM "$_ticker" 2>/dev/null || true
wait "$_ticker" 2>/dev/null || true
ticks=$(wc -c < "$TMP/ticks" | tr -d ' ')
[ "$rc" -eq 0 ] || fail "plain restart: exit $rc, want 0
$out"
[ -f "$MOD/run/wg-user.pid" ] || fail "the plain restart did not start the daemon again:
$out"
# A plain restart is stop (~0.5 s) + the 1 s start check: ~1.6 s = 16 ticks
# here. The 2 s test hook would add ~20 ticks (measured 35) and the 10 s cap
# would add ~100; the 26-tick bound sits between, with room for a slow host.
[ "$ticks" -lt 26 ] \
    || fail "a plain restart took ${ticks}00ms; WGU_TEST_RESTART_PAUSE must default to 0, not be used when unset
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")

# ---------- m. a live process carrying "wg-user" in its argv ----------
# R8 matched the whole cmdline, so a recycled pid belonging to
# `sh -c '… wg-user'` (also the daemon's own `bin/wg-user run`, or
# `wg-user-reload`) satisfied the owner check and the lock read as live for
# that process's lifetime: every start waited 5 s and failed. R9 compares the
# pid generation; the recorded starttime is not this process's.
#
# The second command (`:`) matters: a single-command `sh -c 'sleep 30' wg-user`
# is exec-optimised by bash/dash, which drops the extra argv, so the name would
# not be in the cmdline at all. With two commands the shell stays and its argv
# really carries wg-user.

printf '== m. a live process carrying wg-user in its argv is not the lock holder\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the argv case): exit $rc, want 0
$out"
( sh -c 'sleep 30; :' wg-user >/dev/null 2>&1 & printf '%s\n' "$!" > "$TMP/argv-holder.pid" )
argv_holder=$(cat "$TMP/argv-holder.pid")
tr '\0' '\n' < "/proc/$argv_holder/cmdline" 2>/dev/null | grep -F -x 'wg-user' >/dev/null \
    || fail "test fixture: pid $argv_holder's argv does not carry wg-user"
_ah=$(start_of "$argv_holder")
[ -n "$_ah" ] || fail "test fixture: cannot read starttime of pid $argv_holder"
mkdir -p "$MOD/run/lock"
printf '%s\n' "$argv_holder" > "$MOD/run/lock/pid"
cat /proc/sys/kernel/random/boot_id > "$MOD/run/lock/boot"
printf '%s\n' "$((_ah + 1))" > "$MOD/run/lock/start"
# The removed R8 file, kept here so the old cmdline rule still reads this lock
# as live: this case is exactly what that rule got wrong.
printf 'wg-user\n' > "$MOD/run/lock/owner"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (lock held by a live argv-carrying stranger): exit $rc, want 0
$out"
kill -0 "$argv_holder" 2>/dev/null \
    || fail "start killed the argv-carrying process (pid $argv_holder is gone)"
[ ! -e "$MOD/run/lock" ] || fail "the recycled-pid lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "start (argv-carrying stranger): pid $daemon_pid is not alive"
kill -KILL "$argv_holder" 2>/dev/null || true
wait "$argv_holder" 2>/dev/null || true

# ---------- n. a wrong starttime is stale; n2. a matching one is honoured ----------
# R9's second half: pid and boot can both be right while the process is a
# different generation. The starttime is the only thing that can tell them
# apart, so both directions are asserted: a mismatch is stolen, a match waits.

printf '== n. a lock with the wrong starttime is stolen\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the starttime cases): exit $rc, want 0
$out"
sleep 60 >/dev/null 2>&1 &
start_holder=$!
_hs=$(start_of "$start_holder")
[ -n "$_hs" ] || fail "test fixture: cannot read starttime of pid $start_holder"
mkdir -p "$MOD/run/lock"
printf '%s\n' "$start_holder" > "$MOD/run/lock/pid"
cat /proc/sys/kernel/random/boot_id > "$MOD/run/lock/boot"
printf '%s\n' "$((_hs + 1))" > "$MOD/run/lock/start"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (lock with a wrong starttime): exit $rc, want 0
$out"
kill -0 "$start_holder" 2>/dev/null \
    || fail "start killed the holder (pid $start_holder is gone)"
[ ! -e "$MOD/run/lock" ] || fail "the wrong-starttime lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "start (wrong starttime): pid $daemon_pid is not alive"

printf '== n2. a lock with the matching starttime is honoured\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the honoured-starttime case): exit $rc, want 0
$out"
mkdir -p "$MOD/run/lock"
printf '%s\n' "$start_holder" > "$MOD/run/lock/pid"
cat /proc/sys/kernel/random/boot_id > "$MOD/run/lock/boot"
printf '%s\n' "$_hs" > "$MOD/run/lock/start"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -ne 0 ] \
    || fail "start (lock generation still live) exited 0, want non-zero (it must wait for the holder)
$out"
[ -d "$MOD/run/lock" ] \
    || fail "start stole a lock that still names the live holder's generation"
must_contain 'another wg-user command is running' "$out"
kill -KILL "$start_holder" 2>/dev/null || true
wait "$start_holder" 2>/dev/null || true
rm -rf "$MOD/run/lock"

# n3. A recorded start that is not a number is corruption, not a live lock.
# The writer records either the pid's starttime or "unknown", so junk in the
# file proves its writer never reached the commit point. Treating it as live
# (the fail-safe for an unreadable /proc) wedges the module for the whole 5 s
# lock budget, and then every later command fails the same way.
printf '== n3. a lock whose recorded start is not a number is stolen\n'
sleep 60 >/dev/null 2>&1 &
start_holder=$!
mkdir -p "$MOD/run/lock"
printf '%s\n' "$start_holder" > "$MOD/run/lock/pid"
cat /proc/sys/kernel/random/boot_id > "$MOD/run/lock/boot"
printf 'garbage\n' > "$MOD/run/lock/start"
_t0=$(date +%s)
rc=0
out=$(cli start) || rc=$?
_t1=$(date +%s)
[ "$rc" -eq 0 ] || fail "start (lock with a non-numeric start): exit $rc, want 0
$out"
# A live-looking lock costs the waiter its whole 5 s budget before it gives up;
# stealing it up front is the ~1 s start the other lock cases take.
[ "$((_t1 - _t0))" -le 4 ] \
    || fail "start waited $((_t1 - _t0))s on a corrupt lock; a non-numeric start must be stolen at once
$out"
kill -0 "$start_holder" 2>/dev/null \
    || fail "start killed the lock's holder (pid $start_holder is gone)"
[ ! -e "$MOD/run/lock" ] || fail "the corrupt lock was left behind"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
kill -0 "$daemon_pid" 2>/dev/null \
    || fail "start (non-numeric start): pid $daemon_pid is not alive"
kill -KILL "$start_holder" 2>/dev/null || true
wait "$start_holder" 2>/dev/null || true
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the corrupt-lock case): exit $rc, want 0
$out"

# ---------- start rotates an oversized log instead of discarding it ----------
# `start` truncates log/wg-user.log with `>`, so a log that grew past 1 MiB
# would lose its evidence there. rotate_log moves it aside first and keeps
# exactly one backup: the second rotation overwrites .1 rather than growing a
# chain of files on a 2 GiB partition.

printf '== log rotation\n'

# 12a. A log below the limit is left alone. The >1 MiB cases below cannot see
# the rotate-always mutant: only a small log can tell "move an oversized log"
# from "move the log".
printf '== a small log is not rotated\n'
rm -f "$MOD/log/wg-user.log.1"
printf 'SMALL-LOG-MARKER\n' > "$MOD/log/wg-user.log"
small=$(wc -c < "$MOD/log/wg-user.log" | tr -d ' ')
[ "$small" -lt 1048576 ] || fail "test fixture: log is $small bytes, want < 1 MiB"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (small log): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
[ ! -f "$MOD/log/wg-user.log.1" ] \
    || fail "start rotated a $small-byte log; only a log larger than 1 MiB is rotated"
grep -q 'stub log line 0' "$MOD/log/wg-user.log" \
    || fail "the fresh log does not hold the new daemon's output"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the small-log case): exit $rc, want 0
$out"

# 12. start moves a >1 MiB log to wg-user.log.1 before truncating the log.
big_log OLD-LOG-MARKER
old_size=$(wc -c < "$MOD/log/wg-user.log" | tr -d ' ')
[ "$old_size" -gt 1048576 ] || fail "test fixture: log is $old_size bytes, want > 1 MiB"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (rotation): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
[ -f "$MOD/log/wg-user.log.1" ] || fail "start did not rotate a $old_size-byte log"
rotated=$(wc -c < "$MOD/log/wg-user.log.1" | tr -d ' ')
[ "$rotated" -ge "$old_size" ] || fail "rotated log is $rotated bytes, want >= $old_size"
grep -q 'OLD-LOG-MARKER' "$MOD/log/wg-user.log.1" \
    || fail "the rotated log lost the old bytes"
fresh=$(wc -c < "$MOD/log/wg-user.log" | tr -d ' ')
[ "$fresh" -lt 1048576 ] || fail "fresh log is $fresh bytes after the rotation, want < 1 MiB"
grep -q 'stub log line 0' "$MOD/log/wg-user.log" \
    || fail "the fresh log does not hold the new daemon's output"

printf '== log rotation keeps exactly one backup\n'
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (before the second rotation): exit $rc, want 0
$out"
big_log SECOND-LOG-MARKER
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (second rotation): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
if [ -f "$MOD/log/wg-user.log.2" ]; then
    fail "a second rotation created log/wg-user.log.2; only one backup is kept"
fi
grep -q 'SECOND-LOG-MARKER' "$MOD/log/wg-user.log.1" \
    || fail "the second rotation did not overwrite log/wg-user.log.1"
if grep -q 'OLD-LOG-MARKER' "$MOD/log/wg-user.log.1"; then
    fail "log/wg-user.log.1 still holds the first rotation's bytes"
fi
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the second rotation): exit $rc, want 0
$out"

# The size test is `-gt 1048576`: the limit itself is kept and one byte over
# is rotated. Both sides are pinned — a `-ge` mutant looks exactly like the
# oversized cases above.
printf '== log rotation boundary: exactly 1 MiB is kept\n'
rm -f "$MOD/log/wg-user.log.1"
dd if=/dev/zero bs=1024 count=1024 2>/dev/null | tr '\0' 'x' > "$MOD/log/wg-user.log"
size=$(wc -c < "$MOD/log/wg-user.log" | tr -d ' ')
[ "$size" -eq 1048576 ] || fail "test fixture: log is $size bytes, want exactly 1048576"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (exact 1 MiB log): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
[ ! -f "$MOD/log/wg-user.log.1" ] \
    || fail "start rotated a log of exactly 1048576 bytes; the limit itself is kept (-gt, not -ge)"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the exact-boundary case): exit $rc, want 0
$out"

printf '== log rotation boundary: one byte over 1 MiB is rotated\n'
{ dd if=/dev/zero bs=1024 count=1024 2>/dev/null; printf 'y'; } | tr '\0' 'x' > "$MOD/log/wg-user.log"
size=$(wc -c < "$MOD/log/wg-user.log" | tr -d ' ')
[ "$size" -eq 1048577 ] || fail "test fixture: log is $size bytes, want 1048577"
rc=0
out=$(cli start) || rc=$?
[ "$rc" -eq 0 ] || fail "start (1048577-byte log): exit $rc, want 0
$out"
daemon_pid=$(cat "$MOD/run/wg-user.pid")
[ -f "$MOD/log/wg-user.log.1" ] \
    || fail "start did not rotate a log of 1048577 bytes; one byte over the limit is rotated"
rotated=$(wc -c < "$MOD/log/wg-user.log.1" | tr -d ' ')
[ "$rotated" -ge 1048577 ] \
    || fail "rotated log is $rotated bytes, want >= 1048577 (the old bytes must be kept)"
rc=0
out=$(cli stop) || rc=$?
[ "$rc" -eq 0 ] || fail "stop (after the one-byte-over case): exit $rc, want 0
$out"

# ---------- help lists the subcommands ----------

# The usage text is the header comment of this script, and the watchdog (and
# every user with a broken install) finds `healthcheck` there. A subcommand
# that exists but is not listed is a subcommand nobody finds.

printf '== help lists healthcheck\n'
rc=0
out=$(cli help) || rc=$?
[ "$rc" -eq 0 ] || fail "help: exit $rc, want 0
$out"
must_contain 'healthcheck' "$out"
rc=0
out=$(cli) || rc=$?
[ "$rc" -eq 0 ] || fail "no argument: exit $rc, want 0
$out"
must_contain 'healthcheck' "$out"

# ---------- version ----------

printf '== version\n'
rc=0
out=$(cli version) || rc=$?
[ "$rc" -eq 0 ] || fail "version: exit $rc, want 0
$out"
must_contain '0.9.9' "$out"

# ---------- the SIGTERM window is long enough for a graceful shutdown ----------
# Asserted from the source, not by sleeping: the Go daemon may spend up to 10s
# finishing an in-flight UDP write before it exits.

printf '== stop timeout\n'
timeout=$(sed -n 's/^STOP_TIMEOUT=//p' "$MOD/wg-user")
case "$timeout" in
    ''|*[!0-9]*)
        fail "wg-user: no numeric STOP_TIMEOUT assignment (got '$timeout')"
        ;;
esac
[ "$timeout" -ge 20 ] \
    || fail "wg-user: STOP_TIMEOUT=$timeout, want >= 20 (a 10s UDP flush must fit)"

# ---------- common/abi.sh selects the single binary ----------

printf '== select_binary\n'
mkdir -p "$TMP/fakebin" "$MOD/bin/arm64-v8a"
printf '#!/bin/sh\necho arm64-v8a\n' > "$TMP/fakebin/getprop"
chmod 0755 "$TMP/fakebin/getprop"
cp "$MOD/bin/wg-user" "$MOD/bin/arm64-v8a/wg-user"
PATH="$TMP/fakebin:$PATH"
export PATH
rc=0
out=$(sh -c '. "$1/common/abi.sh" && select_binary "$1" "$2"' _ "$MOD" "$TMP/selected" 2>&1) || rc=$?
[ "$rc" -eq 0 ] || fail "select_binary: exit $rc, want 0
$out"
[ -x "$TMP/selected" ] || fail "select_binary: $TMP/selected missing or not executable"
cmp -s "$MOD/bin/arm64-v8a/wg-user" "$TMP/selected" \
    || fail "select_binary: copied the wrong file"
must_contain 'arm64-v8a' "$out"

printf 'PASS: cli_test.sh\n'
