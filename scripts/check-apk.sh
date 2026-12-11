#!/bin/sh
# Check a built apk the way the router installs it.
# Usage: KEY=signing-key.pem PUBLISH_VARIANT=v [APK=/path/to/apk] \
#        [BUSYBOX=/path/to/busybox] [VERIFY_KEYS_DIR=dir] check-apk.sh <file.apk>
#
# PUBLISH_VARIANT names the built binary in dist/ that the two rebuilds pack.
#
# KEY is the key that signed <file.apk>. The trust dir defaults to the repo's
# keys/, so a package signed with a throwaway key needs VERIFY_KEYS_DIR.
set -eu

ARCH=aarch64_cortex-a53
APK=${APK:-apk}
BUSYBOX=${BUSYBOX:-busybox}

[ $# -eq 1 ] || { echo "usage: KEY=... check-apk.sh <file.apk>" >&2; exit 2; }
apk_new=$1
[ -f "$apk_new" ] || { echo "$apk_new is not a file" >&2; exit 1; }
[ -n "${KEY:-}" ] && [ -f "$KEY" ] || { echo "set KEY=/path/to/signing-key.pem" >&2; exit 1; }
command -v "$APK" >/dev/null 2>&1 || { echo "missing '$APK' (set APK=/path/to/apk)" >&2; exit 1; }
command -v "$BUSYBOX" >/dev/null 2>&1 || { echo "missing '$BUSYBOX' (set BUSYBOX=/path/to/busybox)" >&2; exit 1; }
: "${PUBLISH_VARIANT:?set PUBLISH_VARIANT to the variant that built the apk}"

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
keys=${VERIFY_KEYS_DIR:-$root/keys}
[ -f "$keys/numa-openwrt.pem" ] || [ -n "${VERIFY_KEYS_DIR:-}" ] || {
    echo "no keys/numa-openwrt.pem; set VERIFY_KEYS_DIR" >&2; exit 1; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
pubkeys="$work/keys"
mkdir -p "$pubkeys"
# Only the public half: in the repo, keys/*.pem also matches the private key.
for k in "$keys"/*.pem; do
    grep -q 'BEGIN PUBLIC KEY' "$k" && cp "$k" "$pubkeys/"
done
case "$apk_new" in /*) ;; *) apk_new=$PWD/$apk_new ;; esac

fail=0
# check <description> <command...>: passes when the command succeeds.
check() {
    _d=$1
    shift
    if "$@"; then echo "PASS: $_d"; else echo "FAIL: $_d" >&2; fail=1; fi
}

installed_version() { "$APK" list --root "$1" -I numa | awk '{print $1}'; }

# apk chroots into the target root and mounts /proc and /dev there, which
# needs a mount namespace. For a build user, -r maps it to root; real root
# needs no mapping, and one would leave files owned by other users unreadable.
# Hooks run chrooted
# from <root>/lib/apk/exec with a PATH-only environment, so the root needs a
# shell: a static busybox supplies it without host libraries.
seed_root() { # seed_root <dir>
    rm -rf "$1"
    mkdir -p "$1/lib/apk/db" "$1/etc/apk/keys" "$1/proc" "$1/dev" \
        "$1/bin" "$1/usr/bin" "$1/usr/sbin" "$1/tmp"
    : > "$1/etc/apk/world"
    printf '%s\n' "$ARCH" > "$1/etc/apk/arch"
    cp "$pubkeys"/*.pem "$1/etc/apk/keys/"
    cp "$BUSYBOX" "$1/bin/busybox"
    for a in sh mkdir chmod logger cat rm cp dirname; do
        ln -s busybox "$1/bin/$a"
    done
}

add() { # add <root> <file.apk>
    _root=$1
    _apk=$2
    if [ "$(id -u)" = 0 ]; then set -- unshare -m; else set -- unshare -r -m; fi
    "$@" "$APK" add --root "$_root" --arch "$ARCH" "$_apk"
}


# is_installed <root> <version>: the installed numa is <version>.
is_installed() { [ "$(installed_version "$1")" = "numa-$2" ]; }

# has_local_edit <file>: the file carries the edit made below.
has_local_edit() { grep -q '# local edit' "$1"; }
not_has_local_edit() { ! grep -q '# local edit' "$1"; }

# prints_ok: apk verify output ends in ": OK".
prints_ok() { case "$1" in *": OK") ;; *) return 1 ;; esac; }

# package_files <file.apk>: the files the package installs, one per line.
package_files() {
    "$APK" adbdump "$1" | awk '
        /^  - name: / { dir=$3; next }
        /^      - name: / { n=$3; sub(/:$/, "", n); print "/" dir "/" n }' | LC_ALL=C sort
}

# has_keep_d: the package carries /lib/upgrade/keep.d/numa. Without it a
# settings-keeping flash drops /etc/numa.
has_keep_d() { printf '%s\n' "$@" | grep -qx '/lib/upgrade/keep.d/numa'; }

expected="
/etc/init.d/numa
/etc/numa/allow.txt
/etc/numa/canary-block.txt
/etc/numa/numa.toml.example
/lib/apk/packages/numa.list
/lib/upgrade/keep.d/numa
/usr/sbin/numa
/usr/sbin/numa-ctl"

# --- 1. signature and integrity -------------------------------------------

if v=$("$APK" verify --keys-dir "$pubkeys" "$apk_new" 2>&1); then
    check "verify: $v" prints_ok "$v"
else
    check "verify: $v" false
fi

# --- 2. fresh install, ownership and file set ------------------------------

r="$work/root-a"
seed_root "$r"
check "install without flags" add "$r" "$apk_new"

# An unprivileged install leaves the files owned by the build user, so
# ownership is read from the package, not with stat.
owners=$("$APK" adbdump "$apk_new" | awk '/^ +(user|group): /{print $2}' | sort -u | tr '\n' ' ')
check "package is root:root (got: $owners)" [ "$owners" = "root " ]

got=$(package_files "$apk_new")
want=$(printf '%s\n' "$expected" | sed '/^$/d' | LC_ALL=C sort)
check "file set:
$got" [ "$got" = "$want" ]
if [ "$got" != "$want" ]; then
    echo "file set diff (expected -> got):" >&2
    printf '%s\n' "$want" > "$work/files.want"
    printf '%s\n' "$got" > "$work/files.got"
    diff "$work/files.want" "$work/files.got" >&2 || true
fi

check "post-install ran: /etc/numa/state is 700" \
    [ "$(stat -c %a "$r/etc/numa/state" 2>/dev/null || true)" = 700 ]

# --- 3 and 4. upgrade, conffile protection, downgrade ---------------------

# There is no previous apk release yet, so the previous package is built
# here as <version>-r0, which apk sorts below the real one.
ver=$("$APK" adbdump "$apk_new" | awk '/^  version: /{print $2; exit}')
prev_ver=${ver%-r*}-r0
prev="$work/prev/numa-$prev_ver.apk"
OUT_DIR="$work/prev" VERSION="$prev_ver" PUBLISH_VARIANT="$PUBLISH_VARIANT" KEY="$KEY" \
    sh "$root/scripts/mkapk.sh" >&2

r="$work/root-b"
seed_root "$r"
check "install previous $prev_ver" add "$r" "$prev"
check "installed $prev_ver" is_installed "$r" "$prev_ver"

echo '# local edit' >> "$r/etc/numa/allow.txt"
echo '# local edit' >> "$r/usr/sbin/numa-ctl"

check "upgrade to $ver" add "$r" "$apk_new"
check "installed $ver after upgrade" is_installed "$r" "$ver"
check "edited /etc/numa/allow.txt kept its edit" has_local_edit "$r/etc/numa/allow.txt"
check "packaged allow.txt is beside it as .apk-new" [ -f "$r/etc/numa/allow.txt.apk-new" ]
check "edited /usr/sbin/numa-ctl was replaced" not_has_local_edit "$r/usr/sbin/numa-ctl"

rm -f "$r/etc/numa/allow.txt.apk-new"
check "downgrade to $prev_ver" add "$r" "$prev"
check "installed $prev_ver after downgrade" is_installed "$r" "$prev_ver"
check "edited allow.txt kept the edit through the downgrade" \
    has_local_edit "$r/etc/numa/allow.txt"

# --- 5. keep.d and reproducibility ----------------------------------------

check "package has /lib/upgrade/keep.d/numa" \
    has_keep_d "$(package_files "$apk_new")"

again="$work/again"
OUT_DIR="$again" VERSION="$ver" PUBLISH_VARIANT="$PUBLISH_VARIANT" KEY="$KEY" \
    sh "$root/scripts/mkapk.sh" >&2
check "rebuild is byte-identical" cmp -s "$apk_new" "$again/numa-$ver.apk"

[ "$fail" = 0 ] || { echo "check-apk: FAILED" >&2; exit 1; }
echo "check-apk: OK ($ver)"
