#!/system/bin/sh
# wg-user autostart + hot reload.
# Invoked by KSU/Magisk/APatch at late_start. Do NOT block the boot path —
# fork everything.

set -eu

# Resolve module dir regardless of which root solution invoked us.
SELF="${0:-/data/adb/modules/wg-user/service.sh}"
case "$SELF" in
    /*) ;;
    *)  SELF="/data/adb/modules/wg-user/service.sh" ;;
esac
ROOT="$(CDPATH= cd -- "$(dirname -- "$SELF")" && pwd)"

. "$ROOT/common/util.sh"
. "$ROOT/common/abi.sh"

mkdir -p "$ROOT/run" "$ROOT/log"

# Sanity: ensure the binary is in place. customize.sh / install.sh should have
# run; if not (e.g. partial install), pick it now.
if [ ! -x "$ROOT/bin/wg-user" ]; then
    log_warn "bin/wg-user missing; running ABI selection"
    select_binary "$ROOT" "$ROOT/bin/wg-user" || {
        log_err "no wg-user binary available; service.sh exiting"
        exit 1
    }
fi

# Start the single daemon. A failure (bad config, port in use) is logged but not
# fatal: the reload watcher below retries after the next config edit, which is
# how a boot-time typo gets fixed without a reboot.
"$ROOT/wg-user" start || log_warn "wg-user failed to start; waiting for a config change"

# Start the reload + self-healing watcher in the background. etc/wireproxy.conf
# is the only config the module has now; a transport change is an edit to that
# file, and a daemon that dies or wedges is restarted. The script is shipped in
# common/ (so `make verify` syntax-checks it and the tests can drive it) and
# copied here under its historical name: uninstall.sh's watcher_is_ours and the
# docs match on $ROOT/wg-user-reload.
WATCHER="$ROOT/wg-user-reload"
cp -f "$ROOT/common/watchdog.sh" "$WATCHER"
chmod 0755 "$WATCHER"

nohup "$WATCHER" > "$ROOT/log/watcher.log" 2>&1 &
watcher_pid=$!
echo "$watcher_pid" > "$ROOT/run/watcher.pid"
log_info "watcher started (pid $watcher_pid)"

# Hand off; service.sh returns immediately so the root framework isn't blocked.
exit 0
