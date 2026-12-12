#!/bin/sh
# Install numa on the router. Run as root.
# Usage: bootstrap.sh [--repair] PUBKEY.pem NUMA.apk|URL
#
# PUBKEY.pem is the public half of the signing key (keys/numa-openwrt.pem in
# the repo), trusted out-of-band. NUMA.apk is a file on the router or an
# http(s) URL of one release asset; that single download is the only network
# access. apk verifies the package signature against /etc/apk/keys/.
#
# --repair first puts dnsmasq back on :53 when a firmware flash left it on
# :5354 with numa gone (the router then has no DNS).
set -eu

KEYDIR=/etc/apk/keys
STATE_DIR=/etc/numa/state
PKGCACHE=/etc/numa/pkgcache
PENDING=$STATE_DIR/repair.pending
ADDED=$STATE_DIR/dhcp-dns-added

log() { logger -t numa-bootstrap "$*" 2>/dev/null || true; echo "bootstrap: $*"; }
die() { echo "bootstrap: ERROR: $*" >&2; exit 1; }

repair=0
if [ "${1:-}" = --repair ]; then repair=1; shift; fi
[ $# -eq 2 ] || die "usage: bootstrap.sh [--repair] PUBKEY.pem NUMA.apk|URL"
[ "$(id -u)" = 0 ] || die "run as root"

pem=$1
src=$2

[ -f "$pem" ] || die "no such file: $pem"
if grep -q 'PRIVATE KEY' "$pem"; then
    die "$pem holds a private key; pass the public half (keys/numa-openwrt.pem)"
fi
grep -q 'BEGIN PUBLIC KEY' "$pem" || die "$pem is not a PEM public key"

restore_opt() { # restore_opt KEY: set or delete one option from the snapshot
    grep -q "^$1=" "$STATE_DIR/dnsmasq.orig" || return 0
    v=$(sed -n "s/^$1=//p" "$STATE_DIR/dnsmasq.orig")
    if [ -n "$v" ]; then
        uci set "dhcp.@dnsmasq[0].$1=$v"
    else
        uci -q delete "dhcp.@dnsmasq[0].$1" || true
    fi
}

repair_dnsmasq() {
    port=$(uci -q get dhcp.@dnsmasq[0].port || true)
    # A kept snapshot or a pending marker means an earlier repair or disable did
    # not finish: the port may already be back while dnsmasq is still down, so
    # retry the restart and the probe.
    if [ "$port" != 5354 ] && [ ! -f "$STATE_DIR/dnsmasq.orig" ] && [ ! -f "$PENDING" ]; then
        log "repair: dnsmasq port is ${port:-53}; nothing to do"
        return 0
    fi
    if [ -f "$STATE_DIR/dnsmasq.orig" ]; then
        for k in port noresolv localuse; do restore_opt "$k"; done
    else
        # No snapshot to keep the retry alive, so the marker does.
        mkdir -p "$STATE_DIR"
        : > "$PENDING"
        uci -q delete dhcp.@dnsmasq[0].port || true
        noresolv=$(uci -q get dhcp.@dnsmasq[0].noresolv || true)
        servers=$(uci -q get dhcp.@dnsmasq[0].server || true)
        # noresolv=1 is legitimate next to explicit server= entries; without
        # them dnsmasq has no upstream at all.
        if [ "$noresolv" = 1 ] && [ -z "$servers" ]; then
            uci -q delete dhcp.@dnsmasq[0].noresolv || true
        fi
    fi
    # numa-ctl disable removes the option-6 entries enable added. Left behind,
    # the next enable skips those pools as already having one, or overwrites the
    # record, and a later disable never removes them.
    if [ -f "$ADDED" ]; then
        while IFS= read -r s; do
            [ -n "$s" ] || continue
            uci -q del_list "dhcp.$s.dhcp_option=6,0.0.0.0" || true
        done < "$ADDED"
    fi
    uci commit dhcp
    /etc/init.d/dnsmasq restart || die "repair: dnsmasq restart failed; run --repair again"

    i=0
    while [ "$i" -lt 20 ]; do
        r=$(dig +short +time=2 +tries=1 -p 53 @127.0.0.1 example.com A 2>/dev/null | head -n1)
        case "$r" in
            ""|*[!0-9.]*) ;;
            *) rm -f "$STATE_DIR/dnsmasq.orig" "$PENDING" "$ADDED"; log "repair: dnsmasq answers on :53"; return 0 ;;
        esac
        i=$((i + 1)); sleep 1
    done
    die "repair: dnsmasq restarted but example.com does not resolve on :53"
}

[ "$repair" = 0 ] || repair_dnsmasq

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM

case "$src" in
    http://*|https://*)
        apk=$work/${src##*/}
        curl -fsSL -m 300 -o "$apk" "$src" || die "download failed: $src"
        ;;
    /*) apk=$src ;;
    *) apk=$PWD/$src ;;
esac
[ -f "$apk" ] || die "no such file: $apk"
case ${apk##*/} in
    numa-*.apk) ;;
    *) die "expected numa-<version>.apk, got ${apk##*/}" ;;
esac

mkdir -p "$KEYDIR"
[ "$pem" -ef "$KEYDIR/numa-openwrt.pem" ] || cp "$pem" "$KEYDIR/numa-openwrt.pem"
chmod 0644 "$KEYDIR/numa-openwrt.pem"

apk --no-network add "$apk" || die "apk add failed"

# numa-ctl rollback and upgrade work from this cache; keep the two newest. The
# file is cached under the package identity apk reports, which upgrade looks up;
# the given file name is only the fallback.
mkdir -p "$PKGCACHE"
pkg=$(apk list -I numa 2>/dev/null | awk 'NR == 1 { print $1 }')
name=${pkg:+$pkg.apk}
name=${name:-${apk##*/}}
if ! { cp "$apk" "$PKGCACHE/.$name.tmp" && mv -f "$PKGCACHE/.$name.tmp" "$PKGCACHE/$name"; }; then
    rm -f "$PKGCACHE/.$name.tmp"
    die "installed ${name%.apk} but could not cache it in $PKGCACHE (disk full?); upgrade will refuse until it is there"
fi
touch "$PKGCACHE/$name"
# shellcheck disable=SC2012
ls -t "$PKGCACHE"/numa-*.apk | sed -n '3,$p' | while read -r f; do rm -f "$f"; done

log "installed ${name%.apk} (no service started)"
echo "Next steps:"
n=1
if [ -f /etc/numa/numa.toml ]; then
    echo "  /etc/numa/numa.toml is kept; gen-config --apply would overwrite it, so skip it."
else
    echo "  $n. numa-ctl gen-config --apply"
    n=$((n + 1))
fi
cat <<EOF
  $n. numa-ctl stage --apk $PKGCACHE/$name
  $((n + 1)). numa-ctl enable
  $((n + 2)). test one client: set its DNS to the router
  $((n + 3)). numa-ctl cutover lan
EOF
