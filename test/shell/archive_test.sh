#!/bin/sh
# test/shell/archive_test.sh — the packaged archive must carry every file the
# module needs at runtime, and `make check-archive` must say so.
#
# The list under test is the Makefile's own PKG_REQUIRED, and this suite builds
# two throwaway archives in a temporary DIST and runs the real `check-archive`
# target against them (DIST is overridable on the command line):
#
#   1. a complete archive passes, and the check reports all 15 entries
#   2. an archive without common/watchdog.sh fails, naming the missing file
#
# The second case is the one that matters: service.sh copies
# common/watchdog.sh to wg-user-reload at boot and aborts under `set -eu`
# when that copy fails, so an archive that ships without the supervisor
# breaks the module at boot — silently, because `zip -r` exits 0 when a named
# entry is missing and merely leaves it out.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/wg-user-archive.XXXXXX")

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}
pass() { printf 'ok: %s\n' "$*"; }

# The entries the module needs at runtime. Written out by hand instead of read
# out of the Makefile, so that a file the Makefile forgot is caught by the
# first case and a file the Makefile dropped is caught by the second.
ENTRIES="module.prop wg-user service.sh customize.sh uninstall.sh
common/util.sh common/abi.sh common/watchdog.sh
webroot/app.js webroot/index.html
etc/wireproxy.conf.example
bin/arm64-v8a/wg-user bin/armeabi-v7a/wg-user bin/x86_64/wg-user bin/x86/wg-user"

n=$(printf '%s\n' $ENTRIES | wc -l | tr -d ' ')
[ "$n" -eq 15 ] || fail "the fixture lists $n entries, want 15"

# The check needs a zip to inspect and a tool to inspect it with. Without them
# there is nothing to test: report it instead of passing silently.
if ! command -v zip >/dev/null 2>&1; then
    echo "  archive test: SKIPPED (zip is not installed)"
    exit 0
fi
if ! command -v zipinfo >/dev/null 2>&1 && ! command -v unzip >/dev/null 2>&1; then
    echo "  archive test: SKIPPED (neither zipinfo nor unzip is installed)"
    exit 0
fi

VERSION=$(sed -n 's/^version=//p' "$ROOT/module.prop")
[ -n "$VERSION" ] || fail "no version= in module.prop"

# build_zip <dest-zip> <entry>... — a zip whose paths are exactly the entries,
# so `zipinfo -1` prints them the way the check compares them.
build_zip() {
    _zip=$1
    shift
    _tree="$TMP/tree"
    rm -rf "$_tree"
    mkdir -p "$_tree"
    for _e in "$@"; do
        mkdir -p "$_tree/$(dirname -- "$_e")"
        printf 'x\n' > "$_tree/$_e"
    done
    ( cd "$_tree" && zip -q -X -r "$_zip" "$@" )
}

# check_archive <dist-dir> — the real target, with the temporary DIST.
check_archive() {
    MAKEFLAGS= make -s --no-print-directory -C "$ROOT" check-archive DIST="$1" 2>&1
}

# ---------- a complete archive passes ----------

printf '== a complete archive passes the check\n'
dist="$TMP/dist-full"
mkdir -p "$dist"
build_zip "$dist/wg-user-$VERSION.zip" $ENTRIES
rc=0
out=$(check_archive "$dist") || rc=$?
[ "$rc" -eq 0 ] || fail "check-archive rejected a complete archive (exit $rc):
$out"
case "$out" in
    *"all 15 required entries present"*) : ;;
    *) fail "check-archive did not report the 15 required entries:
$out" ;;
esac
pass "a complete archive passes"

# ---------- an archive without the supervisor fails ----------

printf '== an archive without common/watchdog.sh fails the check\n'
dist="$TMP/dist-missing"
mkdir -p "$dist"
missing=""
for e in $ENTRIES; do
    if [ "$e" = common/watchdog.sh ]; then
        continue
    fi
    missing="$missing $e"
done
build_zip "$dist/wg-user-$VERSION.zip" $missing
rc=0
out=$(check_archive "$dist") || rc=$?
[ "$rc" -ne 0 ] \
    || fail "check-archive accepted an archive without common/watchdog.sh:
$out"
case "$out" in
    *common/watchdog.sh*) : ;;
    *) fail "check-archive did not name the missing entry:
$out" ;;
esac
# The check removes the archive it rejected, so a broken package cannot be
# uploaded by accident.
[ ! -f "$dist/wg-user-$VERSION.zip" ] \
    || fail "check-archive left the rejected archive in place"
pass "a missing runtime file is rejected"

printf 'PASS: archive_test.sh\n'
