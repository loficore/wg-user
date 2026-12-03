#!/system/bin/sh
# wg-user-reload — supervise the daemon: apply config edits, and restart it
# when it stops answering. service.sh copies this file to $ROOT/wg-user-reload;
# the name is part of the interface (uninstall.sh's watcher_is_ours and the
# docs match on it), not a choice made here.
#
# `wg-user healthcheck` answers in one word — healthy|stopped|dead|stale — and
# this script is its only unattended caller. Two rules keep that safe:
#
#   * `stopped` means run/stopped exists: the user asked for the daemon to be
#     down. Nothing here may bring it back — neither healing nor a config edit.
#   * an unhealthy word is acted on only after the *same* word has been seen
#     for GRACE wall-clock seconds (ruling R8: ten, not a tick count). A fresh
#     daemon writes run/state at startup and is `healthy`, but a slow boot or a
#     wedged process must not be restarted on one sample, and a word that flaps
#     between `dead`/`stale` must never accumulate time. `healthy`, `stopped`
#     and an unusable answer reset the clock immediately.
#
# The watcher runs its child in the background and waits for it, so a TERM can
# interrupt the wait: the trap kills the child and exits at once. Deferring the
# signal for the child's whole lifetime is what let uninstall.sh stop the
# daemon and then have this watcher start it again.
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$ROOT/common/util.sh"

CONF="$ROOT/etc/wireproxy.conf"

# num <value> — echo <value> as a plain decimal with leading zeros stripped, or
# nothing when it is not one. The environment and files under run/ are writable
# by anything; no arithmetic below may ever see a non-number (mksh reads "08"
# as an invalid octal and aborts the script).
num() {
    _num=$1
    case "$_num" in
        ''|*[!0-9]*) return 0 ;;
    esac
    while [ "${_num#0}" != "$_num" ]; do
        _num=${_num#0}
    done
    if [ -z "$_num" ]; then
        _num=0
    fi
    if [ "${#_num}" -gt 9 ]; then
        return 0
    fi
    printf '%s\n' "$_num"
}

# Seconds between ticks. 0 or junk falls back to 5: a zero interval would spin.
INTERVAL=$(num "${WGU_RELOAD_INTERVAL:-5}")
case "$INTERVAL" in
    ''|0) INTERVAL=5 ;;
esac
# Upper bound for the failure backoff. Same treatment.
BACKOFF_MAX=$(num "${WGU_BACKOFF_MAX:-60}")
case "$BACKOFF_MAX" in
    ''|0) BACKOFF_MAX=60 ;;
esac
# How long the same unhealthy word must persist before it is acted on. The
# shipped default is 10 (R8); the env override exists only so the shell suite
# can exercise the reset and backoff paths without 30 s waits, and the suite
# pins the default in its own case. Capped at 600 s: a stray value must not
# silently disable healing for hours.
GRACE=$(num "${WGU_UNHEALTHY_GRACE:-10}")
case "$GRACE" in
    ''|0) GRACE=10 ;;
esac
if [ "$GRACE" -gt 600 ]; then
    GRACE=600
fi

# sig <file> — a content signature, not a timestamp: `stat -c %Y` has
# one-second granularity, and two saves inside the same second would leave the
# mtime unchanged (the WebUI promises "within ~5 s"). cksum is POSIX; the byte
# count is included so a collision needs both a CRC and a length collision.
sig() {
    cksum < "$1" 2>/dev/null | awk '{print $1 "-" $2}'
}

if [ -f "$CONF" ]; then
    conf_sig=$(sig "$CONF" || true)
else
    conf_sig=""
fi

# R8's memory (wall clock, not a tick count): the epoch second at which the
# current unhealthy word was first seen. A word change, `healthy`, `stopped`
# or an unusable answer clears it, so only a sustained same-word problem acts.
#
# `last` starts at a word no healthcheck can return, so an answer that is
# empty from the very first tick still warns once: the warning below fires
# only when the word changes, and an empty first answer would otherwise look
# like "no change".
last="(none)"
first_word=""
first_at=0

# Backoff state: failed attempts in a row, and the earliest epoch second at
# which another attempt may run. Success resets both.
fails=0
next_try=0

log_info "reload-watcher started (interval ${INTERVAL}s, grace ${GRACE}s); watching $CONF (cksum)"

# _wait_child <pid> — wait for a background action, keeping its pid in
# child_pid while it runs so the TERM trap can kill it. A background child is
# what makes the TERM trap able to interrupt the wait.
child_pid=""
_wait_child() {
    child_pid=$1
    _crc=0
    wait "$child_pid" || _crc=$?
    child_pid=""
    return "$_crc"
}

# run_child <command...> — run one CLI action in the background and wait for
# it. Backgrounding, not a foreground child, is what lets a signal interrupt
# the wait instead of being deferred for the child's whole lifetime.
run_child() {
    "$@" >/dev/null 2>&1 &
    _wait_child "$!"
}

# run_supervised <command...> — run_child with WGU_SUPERVISED=1 in the child's
# environment. Only the heal action carries the marker (cmd_start/cmd_restart
# refuse to clear run/stopped when they see it). The config path calls
# run_child without it: `reload` has the same sentinel guard itself, so the
# marker would add nothing there.
run_supervised() {
    WGU_SUPERVISED=1 "$@" >/dev/null 2>&1 &
    _wait_child "$!"
}

# on_signal — a TERM from uninstall.sh (or a human) is a normal way to end: kill
# the in-flight action and leave 0 at once. TERM first so the CLI can release
# its lock, then SIGKILL if it is still deferred inside a sleep. Reap it so no
# zombie survives us, and drop a watcher pidfile that names us so uninstall's
# bounded wait ends instead of sitting out its full window.
on_signal() {
    if [ -n "$child_pid" ]; then
        kill -TERM "$child_pid" 2>/dev/null || true
        _i=0
        while [ "$_i" -lt 10 ] && kill -0 "$child_pid" 2>/dev/null; do
            sleep 0.1
            _i=$((_i + 1))
        done
        kill -KILL "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
        child_pid=""
    fi
    if [ -f "$ROOT/run/watcher.pid" ]; then
        _wp=$(cat "$ROOT/run/watcher.pid" 2>/dev/null) || _wp=""
        if [ "$_wp" = "$$" ]; then
            rm -f "$ROOT/run/watcher.pid"
        fi
    fi
    exit 0
}

trap 'on_signal' TERM INT HUP

while :; do
    # The sleep runs in the background and is waited for, so a TERM reaches
    # the trap at once: a foreground sleep makes mksh defer the trap for the
    # whole interval (5 s), which is exactly the window uninstall.sh waits
    # before it gives up on this watcher.
    # `|| exit 0`: the trap above exits when the TERM arrives anyway, but if
    # the sleep fails for another reason there is nothing left to supervise
    # with, so end cleanly instead of spinning.
    sleep "$INTERVAL" &
    wait $! || exit 0

    # Ask the one question first: the config branch below has to know whether
    # the user asked for the daemon to be down.
    health=$("$ROOT/wg-user" healthcheck 2>/dev/null || true)

    case "$health" in
        healthy|stopped)
            first_word=""
            first_at=0
            # Design §4.5: a healthy (or deliberately stopped) sample clears
            # the failure count too, so a manual recovery restores the full
            # 5 -> 10 -> 20 -> 40 -> 60 progression instead of resuming
            # partway through it.
            fails=0
            next_try=0
            ;;
    esac

    # 1. A config edit is the other reason to touch the daemon. `reload` does
    #    its own configtest and restart, so this branch never also heals.
    cur=""
    if [ -f "$CONF" ]; then
        cur=$(sig "$CONF" || true)
    fi
    if [ -n "$cur" ] && [ "$cur" != "$conf_sig" ]; then
        conf_sig=$cur
        sleep 1  # debounce: the editor may still be writing
        if [ "$health" = stopped ]; then
            log_info "config changed while stopped; not reloading"
            first_word=""
            first_at=0
            continue
        fi
        log_info "config change detected; reloading"
        if ! run_child "$ROOT/wg-user" reload; then
            log_warn "reload failed; see $ROOT/log/wg-user.log"
        fi
        first_word=""
        first_at=0
        continue
    fi

    # 2. Heal, but only on a sustained identical unhealthy word. The word is
    #    logged when it changes (and only then): a line per tick would bury the
    #    real errors, which is what this release is about.
    if [ "$health" != "$last" ]; then
        case "$health" in
            healthy|stopped|dead|stale) log_info "health: $health" ;;
            *) log_warn "healthcheck returned no usable answer: '$health'" ;;
        esac
        last=$health
    fi

    case "$health" in
        dead|stale) ;;
        *)
            # healthy, stopped or no answer at all: never touch the daemon.
            first_word=""
            first_at=0
            continue
            ;;
    esac

    now=$(date +%s) || now=0
    # date +%s is 10 digits, so `num`'s 9-digit cap would reject it; a plain
    # digit check keeps a broken date from reaching the arithmetic. 0 means
    # "no clock": skip this whole tick instead of aborting the watcher under
    # `set -e` — and without touching first_at, which a 0 would make the next
    # good tick read as "unhealthy for an eternity" and act on at once.
    case "$now" in
        ''|*[!0-9]*) now=0 ;;
    esac
    if [ "$now" -eq 0 ]; then
        continue
    fi

    # R8: time the *same* word in wall-clock seconds. A word change restarts
    # the clock, so dead/stale flapping never accumulates the grace; healthy or
    # stopped cleared it above.
    if [ "$health" != "$first_word" ]; then
        first_word=$health
        first_at=$now
    fi
    elapsed=$((now - first_at))
    if [ "$elapsed" -lt "$GRACE" ]; then
        continue
    fi

    if [ "$now" -lt "$next_try" ]; then
        continue
    fi

    if [ "$health" = dead ]; then
        action=start
        what="starting wg-user"
    else
        action=restart
        what="restarting wg-user"
    fi
    log_warn "health $health for ${elapsed}s; $what"
    # WGU_SUPERVISED=1 marks this call as the watcher's own: cmd_start and
    # cmd_restart refuse to clear run/stopped when they see it, so a stop that
    # landed after our health sample still wins (G1).
    if run_supervised "$ROOT/wg-user" "$action"; then
        fails=0
        next_try=0
    else
        fails=$((fails + 1))
        # INTERVAL * 2^n, n = previous consecutive failures, capped: 5, 10,
        # 20, 40, 60 s by default. The doubling loop stops as soon as it
        # reaches the cap, so a corrupt BACKOFF_MAX cannot spin it.
        delay=$INTERVAL
        _exp=$((fails - 1))
        _i=0
        while [ "$_i" -lt "$_exp" ] && [ "$delay" -lt "$BACKOFF_MAX" ]; do
            delay=$((delay * 2))
            _i=$((_i + 1))
        done
        if [ "$delay" -gt "$BACKOFF_MAX" ]; then
            delay=$BACKOFF_MAX
        fi
        next_try=$((now + delay))
        log_warn "$action failed (attempt $fails); next attempt in ${delay}s"
    fi
    first_word=""
    first_at=0
done
