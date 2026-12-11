#!/bin/sh
# Build one signed apk from pkg/ + a built binary.
# Usage: [APK=/path/to/apk] [PUBLISH_VARIANT=v] [VERSION=v] KEY=/path/key.pem mkapk.sh
#
# apk must be apk-tools 3.0.5 with the openssl crypto backend: it is the build
# OpenWrt 25.12 makes in CI, and the only backend whose RSA signatures are
# byte-reproducible.
set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
lock="$root/upstream.lock"

APK=${APK:-apk}
ARCH=aarch64_cortex-a53

lock_get() {
    awk -v sec="$1" -v key="$2" '
        /^[[:space:]]*\[/ { s=$0; gsub(/[][[:space:]]/, "", s); next }
        s == sec {
            line=$0; sub(/#.*/, "", line)
            n=split(line, kv, "=")
            if (n < 2) next
            k=kv[1]; gsub(/[[:space:]]/, "", k)
            if (k != key) next
            v=kv[2]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", v); gsub(/"/, "", v)
            print v; exit
        }
    ' "$lock"
}

variant=${PUBLISH_VARIANT:-$(lock_get build publish)}
rev=$(lock_get build rev)
tag=$(lock_get upstream tag)
up_commit=$(lock_get upstream commit)
semver=${tag#v}
version=${VERSION:-$semver-r$rev}

key=${KEY:-${APK_SIGNING_KEY:-}}
# OUT_DIR lets the package check rebuild into a temp dir without touching dist/,
# whose numa-* glob the release job uploads.
outdir=${OUT_DIR:-$root/dist}
[ -n "$key" ] || { echo "set KEY=/path/to/signing-key.pem" >&2; exit 1; }
[ -f "$key" ] || { echo "KEY=$key is not a file" >&2; exit 1; }
command -v "$APK" >/dev/null 2>&1 || { echo "missing '$APK' (set APK=/path/to/apk)" >&2; exit 1; }

bin="$root/dist/numa-$variant"
# Artifacts lose the exec bit through upload/download; only existence matters.
[ -f "$bin" ] || { echo "missing $bin (build variant $variant first)" >&2; exit 1; }
chmod 0755 "$bin"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

stage="$work/root"
cp -a "$root/pkg/root/." "$stage/"
install -m 0755 "$bin" "$stage/usr/sbin/numa"
# mkpkg records the staged files' real owner. Root gets uid 0 but keeps the
# invoking user's group (runner on CI), so set the group explicitly.
if [ "$(id -u)" = 0 ]; then chown -R 0:0 "$stage"; fi

# sysupgrade subtracts these paths from the overlay backup: the new firmware's
# package manager reinstalls them. /lib/upgrade/keep.d/numa puts /etc/numa back
# on the keep side, so without that file a settings-keeping flash drops
# /etc/numa. Lines are bare absolute paths, one per file.
mkdir -p "$stage/lib/apk/packages"
(cd "$stage" && find . -type f -o -type l | sed 's|^\./||' | LC_ALL=C sort \
    | sed 's|^|/|') > "$stage/lib/apk/packages/numa.list"

# Reproducible: mkpkg stamps every member from SOURCE_DATE_EPOCH, so pin the
# epoch, the C locale and UTC. The epoch is the release commit's date.
if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$root" log -1 --format=%ct 2>/dev/null || echo 0)
fi
export SOURCE_DATE_EPOCH LC_ALL=C TZ=UTC

desc="Portable DNS resolver (upstream numa), static musl build. Built from $tag ($up_commit) with $variant CPU tuning. The config is generated on the router with numa-ctl gen-config; nothing is started on install."

mkdir -p "$outdir"

# mkpkg records the real uid/gid of the staged files. For a build user,
# unshare -r maps it to root so the package ships root:root. Real root needs
# no mapping, and one would leave files owned by other users unreadable
# inside the namespace.
rootns() {
    if [ "$(id -u)" = 0 ]; then "$@"; else unshare -r "$@"; fi
}

rootns "$APK" mkpkg \
    --info "name:numa" \
    --info "version:$version" \
    --info "arch:$ARCH" \
    --info "description:$desc" \
    --info "license:MIT" \
    --info "maintainer:numa-openwrt" \
    --info "url:https://github.com/Guara92/numa-openwrt" \
    --script "post-install:$root/pkg/apk/post-install" \
    --script "post-upgrade:$root/pkg/apk/post-upgrade" \
    --script "pre-deinstall:$root/pkg/apk/pre-deinstall" \
    --files "$stage" \
    --sign-key "$key" \
    --output "$work/numa-$version.apk"

out="$outdir/numa-$version.apk"

# --keys-dir is resolved relative to --root, so it must be absolute: a relative
# path loads no key and the package verifies as UNTRUSTED. The package is
# verified before it reaches the output dir: an untrusted one is not left
# beside the release artifacts.
if [ -n "${VERIFY_KEYS_DIR:-}" ]; then
    "$APK" verify --keys-dir "$(cd "$VERIFY_KEYS_DIR" && pwd)" "$work/numa-$version.apk" >&2
fi

mv "$work/numa-$version.apk" "$out"
sha256sum "$out" | sed "s|  .*/|  |" > "$out.sha256"

echo "mkapk: $(basename "$out") ($(stat -c %s "$out") bytes)"
