# numa-openwrt notes

Verification log for one device: GL-BE14000 (Flint 4) on GL.iNet firmware
4.11.0 or later. Keep it factual: command, result, date. The reasoning behind
the shipped choices is in `docs/DECISIONS.md`; procedures are in
`docs/RUNBOOK.md`.

## Pins

- upstream tag `v0.26.0` -> commit `4c572aefce1bd3e74bf5c0237d42dd1ef01e7d0c`
  (re-verified 2026-12-26).
- mimalloc comes from upstream: v0.26.0 depends on `mimalloc 0.1.52` and
  `libmimalloc-sys 0.1.49` under `cfg(target_env = "musl")`, so this repo applies
  no patch. `cargo tree --target aarch64-unknown-linux-musl` lists both; the gnu
  target lists neither.
- rust pinned `1.100.1`. v0.26.0 has no `rust-version` and builds on it. 1.100.1
  only reverts an unstable const `Iterator` change from 1.100.0.
- `-C target-cpu=cortex-a73` target features (rustc 1.100.1,
  `aarch64-unknown-linux-musl`): `aes crc neon pmuv3 sha2` (+ `crt-static`),
  mapped to cpuinfo `aes pmull crc32 asimd sha1 sha2`. `pmuv3` and `crt-static`
  are in `scripts/check-features.sh` IGNORE (PMU baseline and linkage, not
  user-space ISA). Raising the rust pin needs no `targets/flint4.features`
  change unless that set widens, and `check-features.sh` fails when it does.
- apk-tools `b5a31c0d865342ad80be10d68f1bb3d3ad9b0866` (the OpenWrt 25.12.6 pin),
  built with the openssl backend, for `mkpkg` in CI. Recipe in `build.yml`.
- The mimalloc micro-benchmark is the `pipeline_parallel` group in
  `benches/throughput.rs`: `cargo bench --bench throughput pipeline_parallel`.

## Target and package format

Measured on the device over SSH (read-only, 2026-12-06 and 2026-12-09) or with
the real apk-tools 3.0.5 built from the pin.

| fact | value |
|---|---|
| firmware | 4.11.0, OpenWrt 25.12-SNAPSHOT, kernel 6.12, BusyBox 1.37 |
| package manager | `apk` 3.0.5-r3, `/usr/bin/apk`, package `apk-mbedtls` |
| package arch | `aarch64_cortex-a53` (`/etc/apk/arch`); `apk --print-arch` prints `aarch64` and the solver rejects that string |
| package format | `.apk` v3 (ADB, not a tar); `apk adbdump` reads it, `tar` cannot |
| build applets on the router | `mkpkg`, `adbsign`, `index`, `mkndx`, `convdb`, `adbgen` are **absent** |
| runtime applets | `add`, `del`, `list`, `info`, `verify`, `extract`, `fix` |
| trusted keys | only `openwrt-25.12.pem` and `public-key.pem`, both P-256, until `bootstrap.sh` adds ours |
| `apk list -I` line | `busybox-1.37.0-r6 aarch64_cortex-a53 {feeds/base/utils/busybox} (GPL-2.0) [installed]` |

- `apk add <file>` verifies the signature against `/etc/apk/keys/` and upgrades,
  downgrades or replaces as needed. A failing `pre-deinstall` still lets the
  package be removed.
- `apk add` is a write command, so apk first refreshes every remote repository
  index older than 4 hours (`cache_max_age`, apk-tools 3.0.5) unless it gets
  `--no-network`. The router has GL's repositories configured and its `wget`
  failed on them on 2026-12-12 (`Failed to send request: Operation not permitted`,
  then a stall of the install). The indexes in `/var/cache/apk` dated from the
  `bootstrap.sh` run 25 hours earlier. `numa-ctl` and `bootstrap.sh` therefore call
  `apk --no-network add`, which is also what `--repair` needs with no resolver.
- `apk extract --destination <dir> <file>` is how `numa-ctl stage --apk` reads
  the binary. The destination must already exist; `--root` is not an `extract`
  option in 3.0.5.
- `apk verify --keys-dir <dir>`: the directory is resolved relative to `--root`,
  so a relative path loads no key and prints `UNTRUSTED`. Pass an absolute path.
- `mkpkg` records the **real** uid and gid of the staged files. `fakeroot` still
  yields `nobody:nobody`; `unshare -r` yields `root:root`. As real root, `mkapk.sh`
  runs `chown -R 0:0` on the staged tree instead, because root keeps the invoking
  user's group.
- A scratch-root install needs `lib/apk/db/`, an empty `etc/apk/world` and the
  public key in `lib/apk/keys/`, and runs under `unshare -r -m`: apk chroots and
  mounts `/proc` and `/dev`, so `unshare -r` alone fails with `Failed to open apk
  database`. Read ownership with `apk adbdump`, not `stat`.
- `sysupgrade` on 25.12 reads `/lib/apk/packages/<name>.list` to know which files
  a package owns; `mkapk.sh` writes `numa.list`.
- Package config files are the ones apk protects under `/etc`. Confirmed on the
  device: `/etc/config/*.apk-new` and `/etc/netifyd/*.apk-new` exist. For this
  package `check-apk.sh` asserts that an edited `/etc/numa/allow.txt` survives as
  `.apk-new` and an edited `/usr/sbin/numa-ctl` is replaced; `/etc/init.d/numa` is
  not asserted.

Signing key (measured on x86_64 with apk-tools 3.0.5, openssl backend):

| key | sign | verify and install | byte-reproducible |
|---|---|---|---|
| RSA 2048/3072/4096 | yes | yes | yes |
| EC P-384 / P-521 | yes | yes | no (ECDSA nonce is randomised) |
| Ed25519 | `crypto error` | - | - |
| post-quantum | not in apk-tools 3.0.x | - | - |

RSA-4096 is used because only RSA keeps byte-reproducible packages. The router's
`apk-mbedtls-3.0.5-r3` verified an RSA-4096 package and installed it with no
flags; its `libmbedcrypto.so.3.6.6` exports `mbedtls_rsa_pkcs1_verify`. The mbedtls
backend is not used for signing: the build on the development host failed to parse
every PEM private key, and the ARM runner was not tested. apk-tools build traps:
`-Durl_backend=libfetch` breaks on meson 1.9 or later, and leaving `help` enabled
demands a host `lua5.3`.

`keep.d`: on 4.11.0 the flash computed its backup list on the old system, where the
package still shipped `/lib/upgrade/keep.d/numa`, and then deleted the file with
the package. `/etc/numa` survived that flash, and `sysupgrade -l` afterwards listed
nothing under `/etc/numa`. The package ships the file again and `check-apk.sh`
asserts it. `sysupgrade -l` prints one absolute path per line.

GL's DNS layer: `table inet dns_table` hooks `br-lan` and `br-iot` :53 into
`dns_dispatcher`, which jumps to `aw_redirect`, `adg_redirect`, `policy_redirect`
and `dns_redirect`. All four chains were empty on 2026-12-09. `numa-ctl status`
prints them and warns when one holds a rule.

## Tools on the router (2026-12-09; beta image checked 2026-12-28)

Present: `dig` (BIND 9.20.23, with `+https`, `+tls`, `+tls-ca`), `curl` 8.6.0,
`flock`, `timeout`, `pidof`, `jsonfilter` (reads a document from stdin),
`sha256sum`, `mktemp`, `hexdump`, `cmp`, `nft`, `ls -t`, BusyBox `awk`/`sed`/`grep`,
`sleep 1`, `uci del_list`, and `/var/lock`. `localuse` appears in
`/etc/init.d/dnsmasq`.

Absent: `od`, `stat`, `xxd`, `base64`, `diff`. `sleep` takes whole seconds only
and `grep` has no `--line-buffered`. `numa-ctl` orders the package cache with
`ls -t` for that reason, and probes DoH and DoT upstreams with `dig` instead of
decoding a reply. Without `diff`, `gen-config` skips its diff silently. Use
`cmp -s a b` to test whether two files are identical. `grep -vxFf a b; grep -vxFf b a`
lists the lines of one file that the other lacks; it compares line membership only,
so reordered or repeated lines go unnoticed and empty output does not prove the
files are identical.

Beta firmware (2026-12-28, OpenWrt 25.12 base): the image ships **without** `dig`
and `apk list -I` has no `bind-dig`. `numa-ctl enable` then printed
`upstream DEAD: https://9.9.9.9/dns-query` and `DEAD: https://1.1.1.1/dns-query`
and refused, although both upstreams answered from the PC and from the router
before the flash; the clock was correct. `apk update` on this beta printed
`wget: Operation not permitted` for the GL feeds (`mediatek/filogic` and
`telephony`), while the OpenWrt indexes loaded (10 518 packages). After
installing `bind-dig`, both probes answered and `enable` completed. A missing
`dig` reads as two dead upstreams, not as a missing tool; check for `bind-dig`
before blaming WAN.

`numa-ctl` assumes the present tools and does not probe for alternatives. A
missing tool is a loud failure on a device you can log into. Check any new
command against this list before using it; a script that works on the
development host has already failed here twice.

`pgrep -x numa` returns exit 1 with no output for a running process on this
BusyBox (`pidof numa` works), which made `upgrade` read an empty pid, fail H1 and
roll itself back. `uclient-fetch` cannot download from `github.com` on this
firmware: it reaches TLS and never sends the request once SNI is set, while curl
to the same address succeeds. `numa-ctl` uses curl.

`ula_addr` reads the ULA from `ipv6-address[*].address`. The first query it tries,
`ipv6-prefix-assignment[*]["local-address"]`, returns an object
(`{ "address": ..., "mask": ... }`) on this firmware, which never matches `fc*`/`fd*`;
the fallback finds `fdd7:...` and H3 probes it.

## CI

- `strategy.matrix` must resolve to a **mapping**; `fromJson` of a bare array
  fails with "A sequence was not expected". Use `{"include":[...]}`.
- `replace()` is not a GitHub Actions expression function.
- Runners have no git identity; a step that commits in a fresh clone needs a
  repo-local `user.name` and `user.email`.
- `upload-artifact` drops the exec bit (files land 0644); do not gate on `-x`.
- sudo on ubuntu-26.04 ignores `-E`; pass values as arguments or on the `sudo`
  command line. The runner image blocks unprivileged user namespaces, so the
  apk steps run as root.
- gitlab.com answers runner clones with 418; apk-tools is cloned from the GitHub
  mirror.
- Each CPU leg runs: build, check-config, check-features (a73 only), check-apk,
  smoke, upload. There is no qemu gate: the target hardware is fixed and a73
  is not published.

## Reproducibility

- mimalloc (C) compiles `__DATE__`/`__TIME__` into its version banner, so the
  binary changes on every rebuild unless the epoch is pinned. `build.sh` exports
  `SOURCE_DATE_EPOCH` from the source HEAD commit date before `cargo build`; the
  `cc` crate inherits it and gcc derives both macros from it.
- `SOURCE_DATE_EPOCH` is not in `cc`'s `rerun-if-env-changed` set, so changing the
  epoch alone does not force a C rebuild. `Cargo.lock` is part of rust-cache's
  automatic key, so a pin that moves mimalloc misses the cache on its own.
  Residual gap: a pin that moves without touching `Cargo.lock` reuses the cached
  `libmimalloc-sys` object and keeps the old date in its banner, which is
  cosmetic.
- `Cargo.toml` pins `libmimalloc-sys = "=0.1.49"`, so a new mimalloc release
  cannot silently reuse a stale object.
- `git describe` reaches the binary, so `[build].describe` in `upstream.lock`
  stays as the drift detector.
- The package is reproducible: `mkapk.sh` exports `SOURCE_DATE_EPOCH` (the release
  commit date), `LC_ALL=C` and `TZ=UTC`, and `check-apk.sh` builds twice and
  compares sha256.

## dnsmasq handoff (2026-12-09)

numa takes `:53`; dnsmasq moves to `:5354` with `noresolv=1`. The state is in
`/etc/numa/state/`: `dnsmasq.orig` (the three original values) and
`dhcp-dns-added` (pools given `dhcp_option=6,0.0.0.0`).

An incident left dnsmasq on `:5354` after numa was gone. Root causes and the rules
that now apply:

- `disable` restored the options only when the snapshot existed, and always said
  "dnsmasq back on :53". With a snapshot it now restores only the keys present in
  it and then resolves `example.com` on `127.0.0.1:53`; if that fails it exits 1
  and keeps the snapshot so the command can be repeated. Without a snapshot it
  changes nothing, prints the `uci` commands and exits 1, and it does not stop
  numa. `noresolv` is never deleted without a snapshot: a dnsmasq with explicit
  `server=` entries is legitimately `noresolv=1`.
- `enable` snapshotted a leaked `noresolv=1` and `disable` then restored it.
  `enable` now refuses when `noresolv=1` is set and dnsmasq has no `server=`
  entries. Device state on 2026-12-09: `noresolv='1'` with `list server
  '1.1.1.1' '1.0.0.1'`, no conf-dir `server=` lines (`/tmp/dnsmasq.d` empty), so
  `enable` proceeds. The check looks at UCI only. A leak next to real `server=`
  entries is not detected.
- A dead primary upstream hid behind a working fallback for weeks, because the
  health suite only proves that something answered. `stage` probes every
  configured upstream first.
- The listeners were tested with `netstat -ln | grep`. `enable` now waits until
  dnsmasq answers on `127.0.0.1:5354` and treats an answer on `:53` as "port
  held"; `dig` exits 0 for any reply (including REFUSED) and 9 for none.
- `wait_pid` waits for a pid that differs from the pre-restart one. A restart
  returns before the old daemon has exited, and the first `pidof` hit used to be
  that old daemon: an upgrade to 0.25.2 rolled back a healthy daemon on 2026-11-18.
  `restart_numa` wraps restart and wait for `upgrade` and both rollback paths.
  On 25.12 (procd) a restart also starts the new instance while the old one
  still holds `:53`; it exits at once and procd starts another, so the first
  live pid can be gone a moment later (2026-12-11: pids 22104 and 22133 died,
  22154 stayed, and `upgrade` rolled back a healthy daemon). `wait_pid` therefore
  accepts a pid only when it is alive on two samples one second apart. DNS was
  not interrupted: the old daemon serves until it exits.
- The watchdog does nothing but a local `dig` on `127.0.0.1:53`. Its cron line
  is guarded by `[ -x /usr/sbin/numa-ctl ]`, so it stays silent after removal.

The upstream probe: `dig +short +time=3 +tries=1 +tls-ca +https=<path> -p <port>
@<ip> example.com A` for `https://`, `+tls +tls-hostname=<name>` for `tls://`,
`+tcp` for `tcp://`, and plain `dig` otherwise. `+tls-ca` validates the server
certificate against the system store, as numa does. Verified from the router on
2026-12-09 against `9.9.9.9`, `1.1.1.1`, `1.0.0.1` and `8.8.8.8`.

## Config and behaviour of numa

Checked against each tag's source and published binary.

**v0.25.0 (2026-11-11)**

- The generated `numa.toml` and `tests/smoke.toml` load with zero unknown-key
  warnings, enforced by `scripts/check-config.sh`. The only key added in that range
  is `[proxy] authoritative` (default `true`).
- A named config file that does not exist is fatal (`Error: config file not found`,
  rc 1). `init.d/numa` checks for it first so the log says why.
- `names_this_host` exempts loopback only for an exact `numa.<tld>`, not every
  `*.numa` name. `/health` stays unauthenticated, so the `numa-ctl` probe works.
- DNSSEC validation runs only in recursive mode. This deployment uses `forward`,
  so `[dnssec] enabled` is a no-op here.
- `bootstrap_resolver` accepts `upstream.fallback` entries as IP literals only; a
  DoH entry is skipped even when written as `https://1.1.1.1/dns-query`, and the
  hardcoded `9.9.9.9, 1.1.1.1` list is used instead.
- `upstream.fallback` feeds two consumers: `bootstrap_resolver` (keeps IP literals)
  and the failover chain, where a bare IP becomes a **plaintext UDP** upstream.
  Verified with a local UDP stub that answered after both DoH upstreams pointed at
  dead ports. Keep the fallback an `https://` entry.
- `MIMALLOC_ARENA_RESERVE=64M` still applies: upstream sets `ARENA_EAGER_COMMIT=0`
  at startup and restores `PURGE_DELAY` after a reload, neither of which touches
  the reserve. Idle VmSize on the x86_64 build: 130 MB with 64M against 1113 MB.
- Blocklist reload does not copy the domain table and purges eagerly.

**v0.25.1 (2026-11-15)**

- `src/config.rs` is byte-identical to v0.25.0.
- Upstream failover is list-ordered, not SRTT-ordered: a failed upstream is asked
  last and about 1 query in 20 re-tests it. `[upstream] srtt = false` disables that.
- REFUSED is retried on the next upstream and returned only when all refuse.
- A `search local` line in `/etc/resolv.conf` no longer becomes a forwarding rule.
  The `gen-config` forwarding block is unaffected.

**v0.26.0 (2026-12-26)**

- `allow_from = []` no longer means all peers: empty is loopback plus private
  networks (RFC 1918, link-local, ULA `fc00::/7`, Tailscale `100.64.0.0/10`).
  The shipped configs keep the empty value because the LAN's IPv6 DNS and DHCPv6
  DNS are the router ULA and DHCPv4 option 6 is the LAN IPv4 (checked on the
  device 2026-12-26); see the `allow_from` note in "Dashboard and API quirks".
  First refused client logs one warning naming the setting.
- New `[proxy] trusted_proxies` key (default empty; not set here, proxy disabled).
  The proxy now replaces client-supplied `X-Forwarded-For`, `X-Real-Ip` and
  `Forwarded` with the peer address unless the peer is in `trusted_proxies` or
  loopback; irrelevant while `[proxy] enabled = false`.
- TLS moved from ring to aws-lc-rs; X25519MLKEM768 is offered first on DoT/DoH
  and ODoH legs, and P-384-only peers can no longer connect. Build now compiles
  aws-lc-sys with CMake; `build.yml` installs it explicitly. Binary size grew:
  cortex-a73 9 919 904 -> 11 230 864
  bytes, generic 9 985 440 -> 11 296 464 bytes; apk generic 4 915 964 ->
  5 541 230 bytes; smoke idle VmRSS 10 528 -> 11 876 kB (cortex-a73) and
  10 628 -> 11 952 kB (generic), still under the 20 480 kB gate.
- Blocklists are stored as 64-bit hashes with `*` glob entries supported, so
  HaGeZi `wildcard` entries like `||ads*.example.com^` now match too; upstream
  measures about half the list memory (HaGeZi Pro 29 -> 14 MB at start, 61 ->
  34 MB peak). Lists are capped at 64 MiB (ours are far below). Cache eviction
  is O(1) instead of a full scan. Single-core blocklist parsing fix does not
  apply to the 4x Cortex-A73.
- Client flags and EDNS options are no longer forwarded upstream: numa builds
  its own upstream query, so cached answers no longer depend on which client
  asked first. `dig +cd` gets the same answer; `dig +nsid` no longer shows the
  upstream NSID.
- Recursive/ODoH fixes (lame nameservers, REFUSED retry, local-network names,
  IPv6 UDP probes, ODoH mixed key types, failure backoff) do not apply: this
  router runs `mode = "forward"`, where `[[forwarding]]` still takes precedence.
  Non-IN classes and non-QUERY opcodes now get NOTIMP; no shipped check uses them.
- `sudo numa update` is systemd-only and refuses here; keep `numa-ctl upgrade`.

**v0.25.4 (2026-12-14)**

- Two fixes with no config change: the ODoH client refuses redirects (ODoH is
  not used here) and wire parsing rejects names over 255 octets and malformed
  query counts. No new keys; `check-config.sh` stays clean.

**v0.25.3 (2026-12-13)**

- One config key added: `[blocking] exclude` (client IPs and CIDRs whose queries skip
  the blocklists, loopback included; `[[client_policy]]` still applies). Neither
  shipped config sets it. Never put loopback in it: health check H4 queries
  `blocked.numa-ctl.internal` from `127.0.0.1` and expects `0.0.0.0`.
- `[dnssec]` is a no-op here (forward mode), so the strict-mode fixes (GHSA-4p56) do
  not apply.
- UDP answers stop at 1232 bytes; larger ones set TC and the client retries over TCP.
  Check that TCP/53 reaches the LAN.
- Queries to DoH upstreams are padded to a multiple of 128 bytes (RFC 8467).
- Answers from numa's own zones (the canary) carry AA. No `numa-ctl` check reads flags.
- Zones accept SRV records (`priority weight port target`). Unused here.
- Checked from upstream sources, not measured on the device: [TBD: idle RSS and
  binary size of `v0.25.3-r1`; the smoke leg gates RSS at 20 480 kB].

**v0.25.2 (2026-11-18)**

- No config key added or removed.
- Blocklist downloads resolve through numa's own pipeline (upstream #507, reported
  from this repo), not `bootstrap_resolver`. With IP-literal DoH no name leaves in
  plaintext. `cdn.jsdelivr.net` loaded 252 576 domains.
- `hedge_ms` is now the delay before numa also asks the *next* upstream (default
  200; a single upstream gets no second query). Both shipped configs set 200. Each
  hedge shows that name to Cloudflare as well as Quad9. [TBD: hedge rate and p99
  measured from the router.]
- Primary racing needs two or more primaries of the same kind. The shipped config
  has one primary and the second operator in `fallback`, so list order is fixed.
- `/stats` has an `upstreams` list (`addr`, `kind`, `asked_first`, `failed`,
  `answers`, `p50_ms`). `numa-ctl status` prints it. `failed` is 20 strikes and
  `answers` counts since start, so there is no timestamp for "recently".
- `/blocking/pause` and overrides answer 400 for a duration the clock cannot
  represent; `numa-ctl` calls neither.

## Tailscale MagicDNS (2026-11-15)

`gen-config` reads the tailnet suffix from `tailscale status --json`
(`CurrentTailnet.MagicDNSSuffix`, only when `MagicDNSEnabled`) and gives it its
own `[[forwarding]]` block pointing at `100.100.100.100:53`. The suffix is never
hardcoded; without tailscale, or with MagicDNS off, the file is the same as before.

Why a separate rule: `dhcp.@dnsmasq[0].domain` was the tailnet domain on this
router, so the dnsmasq rule carried the suffix. dnsmasq answers those names from
its static leases, which shadow the tailnet address, and REFUSES names it does not
know. Measured on the Flint 4 before the change:

| query | result |
|---|---|
| a known `<host>.<tailnet>.ts.net` via numa | the router's LAN addresses, from its static leases |
| the same name via MagicDNS | the real `100.x` tailnet address |
| an unknown `*.<tailnet>.ts.net` via numa | `SERVFAIL` in 1 ms (dnsmasq REFUSED) |

The MagicDNS rule is emitted **after** the dnsmasq rule because
`match_forwarding_rule` returns the first match. `gen-config` also drops the suffix
from the dnsmasq rule, and drops a dnsmasq suffix that is a **parent** of the
tailnet suffix (`ts.net`), which would also match first. Both checks normalise
first (lowercase, no trailing dot, no leading dot), as
`system_dns::ForwardingRule::new` does; raw string comparison let `TS.NET` slip
through.

Two dependencies that fail without an error:

- `rebind_protect` must stay `false`, which is what `gen-config` emits. Every
  MagicDNS answer is private (`100.64/10` for A, ULA for AAAA) and arrives as
  `QueryPath::Forwarded`, which `rebind.rs` strips. Turning it on makes the whole
  tailnet rule return NODATA with no error anywhere.
- `timeout` bounds the `tailscale status` call so a wedged `tailscaled` cannot hang
  `gen-config`. It is present on the device.

`scripts/check-config.sh` covers the generated heredoc, including a byte-level
check that the MagicDNS rule exists and follows the dnsmasq rule.

## LAN and tailnet share one namespace (2026-11-16, re-checked 2026-12-09)

`dhcp.@dnsmasq[0].domain` is the tailnet suffix on the Flint 4, and `numa-ctl`
never writes it. The vendor script `/usr/bin/gl_tailscale` does: while
`tailscale.settings.enabled=1`, `/etc/hotplug.d/iface/19-tailscale-iface` runs
`gl_tailscale restart` on every `ifup`, and that sets `domain` to the
`MagicDNSSuffix` (also from `start_dns_poller`, up to 15 tries). The stock value is
saved once in `tailscale.settings.original_domain` and restored only when Tailscale
is disabled. A hand-set `domain=lan` reverts on the next `ifup` or reboot. With the
suffix set, for clients that do not run Tailscale:

- DHCP option 15 and the RA search list carry the tailnet suffix, so a bare `host`
  becomes `host.<tailnet>.ts.net`.
- dnsmasq registers leases as `<host>.<tailnet>.ts.net`; a host that is also a
  tailnet node resolves to its `100.x` address through the MagicDNS rule.

A LAN-only client cannot use that `100.x`: with `tcpdump -ni tailscale0` the echo
requests leave with the client's `192.168.1.x` source and no reply returns.
`NetfilterMode=2` inserts tailscaled's `ts-forward` chain first in `FORWARD`; it
ends in `-o tailscale0 -j ACCEPT`, and its SNAT only applies to packets that
arrived from `tailscale0`, so LAN traffic skips the firewall and keeps its source.

Fix: stop `gl_tailscale` writing `domain`, then set it once. On firmware 4.11.0
the writes are still at lines 119, 155, 171 and 175 (the same as on 4.9.2):

```sh
cp -a /usr/bin/gl_tailscale /root/gl_tailscale.orig
sed -i 's|uci set dhcp\.@dnsmasq\[0\]\.domain=|: |' /usr/bin/gl_tailscale
sh -n /usr/bin/gl_tailscale && echo syntax ok
uci set dhcp.@dnsmasq[0].domain=lan && uci commit dhcp
/etc/init.d/dnsmasq restart
```

Verified on 4.9.2: `domain` stayed `lan` after `ACTION=ifup INTERFACE=lan sh
/etc/hotplug.d/iface/19-tailscale-iface` and after a reboot. On 2026-12-09,
after the 4.11.0 flash, `domain` is `taild130.ts.net` again: the patch did not
survive. Clients keep the old search suffix until they renew their lease.

Costs:

- A firmware upgrade restores the stock script and the suffix returns. Reapply the
  patch. `numa-ctl status` prints `dnsmasq domain:` and warns when it is the
  tailnet suffix or a parent of it.
- LAN clients lose the vendor's bare tailnet names. Those resolved to `100.x`
  addresses they could not reach.
- The vendor's `server=/ts.net/100.100.100.100` line in `/etc/dnsmasq.conf` stays
  and is harmless once leases are registered under `.lan`.

`domain=lan` needs no numa restart only if the active `numa.toml` already lists
`lan` in the dnsmasq `[[forwarding]]` suffix list, which a config generated with
`local=/lan/` does.

Not fixed: a non-Tailscale client that queries `<host>.<tailnet>.ts.net` explicitly
still gets the `100.x` address and cannot reach it. The firewall has no useful lever:

| Change | Result |
|---|---|
| `uci delete firewall.<lan→tailscale0 forwarding>` | None. `ts-forward` accepts the packet before the firewall sees it. |
| `firewall.tailscale0.masq=1` | LAN clients reach online peers as the router. Gives the whole `lan` pool the router's tailnet access and drops per-device ACLs. Not applied. |
| tailscale `--netfilter-mode=off` | Not tested. The router is an exit node and a subnet router, which rely on `ts-forward`. |

## Dashboard and API quirks

- **"resolver elsewhere" advisory (2026-10-05).** The dashboard shows `This host's
  DNS points at 127.0.0.1, not this Numa instance`. False positive.
  `GET /health` returns `system_resolver.matches_listener=false` because
  `src/system_dns.rs::matches_numa_listener()` only treats a wildcard listener as
  claiming loopback when the address family matches, and `gen-config` binds one
  dual-stack `[::]:53`. With `bindv6only=0` that socket answers IPv4 too. Not
  fixable from `bind_addr`: `["0.0.0.0:53","[::]:53"]` collides (`UdpListener` never
  sets `IPV6_V6ONLY`) and `0.0.0.0:53` alone drops IPv6. Cosmetic; the fix belongs
  upstream. `/health.lan_ip` reports the WAN address (`detect_lan_ip()`
  mis-detects on OpenWrt).
- **`allow_from = []`.** Empty became a private-networks allowlist in numa 0.26.0
  (`10/8`, `172.16/12`, `192.168/16`, `169.254/16`, `100.64/10`, `fc00::/7`,
  `fe80::/10`, loopback always). Checked on the router 2026-12-26: the `lan` RA
  offers both the ISP GUA and the ULA prefix and its RDNSS option advertises
  only the router's ULA (`fdd7:8a95:fbd0:2::1`); DHCPv4 option 6 is the LAN IPv4
  and DHCPv6 DNS is the same ULA. Clients whose IPv6 DNS is that ULA are inside
  `fc00::/7`, so an empty list keeps serving them; the Thread Border Routers'
  own ULA prefixes are inside the same range, which is why the default replaces
  the old need to allow all peers. A live 15 s capture saw no IPv6 DNS to the
  router and `/query-log` held only v4-mapped LAN sources. WAN remains
  `input='DROP'` and nothing forwards `:53`. If a client ever queries numa from
  its GUA source, add that prefix to `allow_from`.
- The API token and the loopback exemption rules are in the README.

## Verified on the device (2026-12-11 and 2026-12-12, `v0.25.2-r2` to `-r4`, firmware 4.11.0)

- Install with `bootstrap.sh`: `apk add` accepted the package against the
  provisioned key and ran `post-install`. `apk list -I numa` prints
  `numa-0.25.2-r2 aarch64_cortex-a53 {numa} (MIT) [installed]`; the cache key is its
  first field. `sysupgrade -l` lists `/etc/numa/*`.
- `numa-ctl stage --apk` (`apk extract`), the upstream probes through the BusyBox
  awk parser (a comment after `[upstream]`, single-quoted addresses), `enable`,
  `disable` and `enable` again. After `disable`, `uci show dhcp` was identical to
  the copy taken before `enable`: the `guest` pool has no option 6, got `6,0.0.0.0`
  on `enable` and lost it on `disable`.
- Fail-open with `kill -STOP $(pidof numa)`: DNS was down from 17:26:21 to 17:29:08
  (169 s). That is three watchdog misses on the 17:27, 17:28 and 17:29 ticks, 2 s
  for the probe, then 7 s until dnsmasq took `:53` (presumably the stopped numa held
  it until procd killed it). A hang that starts just after a tick takes about 4
  minutes. Afterwards numa was gone and `uci show dhcp` was identical again.
  `enable` costs about 2 s of DNS and `disable` about 1 s.
- Version change: `sh /tmp/numa-ctl.r3 upgrade numa-0.25.2-r3.apk` (r2 to r3) printed
  `Upgrading`, ran `post-upgrade`, passed health and left both apks in the cache.
  The installed `/usr/sbin/numa-ctl` was then byte-identical to the one in the
  `v0.25.2-r3` tag. `numa-ctl rollback` downgraded to r2 (`Downgrading`,
  `post-upgrade`, health OK, `rollback OK`). Two more same-version `upgrade` runs
  with the installed r3 script passed. The once-a-second `dig` loop on the PC showed a
  single failed probe during these runs.
- The restart race (see "dnsmasq handoff"), counted: with the r2 script 4 of 5
  restarts failed H1 (a healthy numa reported dead); with the r3 script 5 of 5
  passed. `upgrade` and `rollback` run the installed script, so moving from r2 to r3
  needs the script from the tag run once from `/tmp`
  (`git show v0.25.2-r3:pkg/root/usr/sbin/numa-ctl`), and a rollback to r2 puts the
  race back: the next `rollback` (r2 to r3) installed r3 and then failed H1 although
  numa was healthy.
- The download path of `numa-ctl upgrade` (2026-12-12, r3 installed), with the script
  of PR #58 run from `/tmp`. With the router's `curl` and BusyBox awk,
  `latest_version` returned `0.25.2-r3`, the compare gave `gt eq lt lt gt`, and a
  download of the r3 apk matched the release's sha256 and the cached copy. A bare
  `upgrade` printed "up to date"; `--version 0.25.2-r3` printed "already installed";
  `--version=`, `v` and `latest` were refused; `--version 0.25.2-r1` gave 404 and
  left an existing `/tmp/numa-0.25.2-r1.apk` alone and no `.part` file. An r2
  package served as an "r4" asset was installed by `apk`, detected (`holds
  numa-0.25.2-r2, not numa-0.25.2-r4`) and replaced by r3 before any restart; the
  numa pid did not change. `upgrade --version 0.25.2-r2` (a downgrade) and a bare
  `upgrade` back to r3 each downloaded, passed health and ended in `upgrade OK`.
  The last runs had `/var/cache/apk` indexes 25 hours old and did not stall,
  because `numa-ctl` calls `apk --no-network add` (see the `apk add` note under
  "Target and package format").
- Release `v0.25.2-r4` (2026-12-12), r3 installed, the apk indexes still stale. The
  installed `/usr/sbin/numa-ctl` was byte-identical to the one in the tag
  (sha256 `27090026...3658`) after the upgrade, so the signed package carries the
  tag's script. Run from the extracted package, a bare `upgrade` found r4 newer than
  r3, downloaded it and ended in `upgrade OK` (`Upgrading numa (0.25.2-r3 ->
  0.25.2-r4)`); the cache then held r3 and r4. The installed script printed "up to
  date", and `--version 0.25.2-r4` printed "already installed". `numa-ctl rollback`
  (installed r4 script) downgraded to r3, and a second `rollback`, run from the
  extracted r4 script, returned to r4; neither stalled. The `dig` loop on the PC
  showed two failed probes across the three restarts.

## Verified on the device (2026-12-28, `v0.26.0-r1`, beta firmware on OpenWrt 25.12)

- The settings-keeping `sysupgrade` kept `/etc/numa/` (allow.txt, canary-block.txt,
  numa.env, numa.toml, numa.toml.example, both cached apks, state files). It did
  not keep `/etc/apk/keys/numa-openwrt.pem`; `bootstrap.sh` provisioned it again.
  `sysupgrade -l` printed nothing under `/etc/numa` while the package was gone
  and printed 14 entries after reinstall (`keep.d/numa` restored).
- The beta still reports `apk-tools 3.0.5`, `/etc/apk/arch` = `aarch64_cortex-a53`
  and no `opkg`. The stock `/usr/bin/gl_tailscale` returned and set
  `dhcp.@dnsmasq[0].domain` to the tailnet suffix; the `sed` patch applied with
  `sh -n` ok, `domain=lan` and a dnsmasq restart cleared the `numa-ctl status`
  WARN and changed `/tmp/resolv.conf` to `search lan`.
- `dig` is not in the image (see "Tools on the router"). After `bind-dig` was
  installed, `numa-ctl enable` passed both upstream probes, stage on `:5399`,
  health on `:53` and the watchdog line, and `numa-ctl status` showed dnsmasq on
  `5354`, both upstreams, empty `dns_dispatcher` chains, `failed_open: no`.
  `dig @127.0.0.1 example.com` resolved and
  `dig @127.0.0.1 blocked.numa-ctl.internal` returned `0.0.0.0`.
- `uci show dhcp` before/after the flash differed only by
  `dhcp.@dnsmasq[0].localuse='1'`, set by `enable`; the beta's
  `/etc/init.d/dnsmasq` still contains `localuse`.

## Open / to verify on device

- `blocked.numa-ctl.internal` sinkhole is pinned to `A -> 0.0.0.0` NOERROR (upstream
  issue #400); the health suite and `smoke.sh` require exactly `0.0.0.0`.
- Not run on the 4.11.0 device yet: `cutover` and `cutover --revert` (the `lan` pool
  was already cut over on 2026-10-05, and a second `cutover lan` would overwrite its
  saved state), `bootstrap.sh --repair` after a real flash, and the `pre-deinstall`
  hook (`apk del numa`).
- Not run on the router: the guard that stops `upgrade` when `/usr/sbin/numa` is
  missing after `apk add`, and the `--no-network` change in `bootstrap.sh` (both
  only with stubs; the guard would take DNS down if it failed). `bootstrap.sh` was
  run on the beta without `--repair` and reinstalled from cache.
- `v0.26.0-r1` was verified on the 2026-12-28 beta flash; `allow_from` stayed empty.
- Also unverified: RDNSS advertises the router after `cutover` deletes the `dns`
  list (checked 2026-12-26: the `lan` RA already advertises the router ULA via
  RDNSS); the GL UI DNS settings page can rewrite the dnsmasq port back to 53 (see
  the RUNBOOK hard rules); `/etc/init.d/numa` is not asserted as a protected
  config file; the current LAN DHCP option-6 host (RUNBOOK open decisions).
- `console.gl-inet.com` is a `dhcp.@domain` entry (static override to the router,
  two entries on 2026-12-09). numa forwards only the suffix list to dnsmasq, so it
  probably goes upstream instead. Check with `dig console.gl-inet.com @<router>`.

## Workflow notes

- `watch-upstream.yml` mints a GitHub App installation token (`vars.APP_CLIENT_ID`
  and `secrets.APP_PRIVATE_KEY`) so its PRs trigger `build.yml`; PRs opened with
  `GITHUB_TOKEN` would not.
- Releases are signed with `secrets.APK_SIGNING_KEY`; the matching public key is
  `keys/numa-openwrt.pem`. The private half is gitignored.
- The package must not ship its own trust anchor, so the public key lives in
  `keys/`, not under `pkg/root/`.
