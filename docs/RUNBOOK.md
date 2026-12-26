# numa-openwrt runbook

Operational procedures for the Flint 4. Facts and pin values live in
`docs/NOTES.md`; the build inputs live in `upstream.lock`.

## Model

numa owns `:53` (dual-stack, `bind_addr = "[::]:53"`). dnsmasq moves to `:5354`
and keeps DHCP plus local names; numa forwards `lan`, the dnsmasq domain and the
reverse zones to it. Cutover is per DHCP pool, so clients keep their current DNS
until they renew.

When Tailscale MagicDNS is on, the tailnet suffix gets its own `[[forwarding]]`
rule pointing at `100.100.100.100:53`, and that suffix is removed from the
dnsmasq rule. Consequence: names dnsmasq used to answer under the tailnet domain
— static leases and DHCP hostnames — now go to MagicDNS instead. If a NAS or the
router was reachable as `<host>.<tailnet>.ts.net` through a lease, that name now
resolves to the tailnet address, which is the point of the rule but a change in
behaviour for anything that pinned the old answer.

Keep `dhcp.@dnsmasq[0].domain` a LAN-only name (`lan`), never the tailnet suffix.
Otherwise DHCP hands the tailnet suffix to every client, bare names resolve to
`100.x` addresses that non-Tailscale clients cannot reach, and leases collide
with tailnet node names. On GL firmware `gl_tailscale` rewrites it on every
`ifup`, so setting it by hand does not last: patch the script as described in
`docs/NOTES.md` ("LAN and tailnet share one namespace"), and reapply the patch
after a firmware upgrade.

After changing the domain, run `uci commit dhcp && /etc/init.d/dnsmasq restart`.
Clients pick up the new suffix on lease renewal.

numa only forwards a name to dnsmasq if its suffix is in the `suffix` list of the
active `[[forwarding]]` block in `/etc/numa/numa.toml`. `gen-config` builds that
list from `local` and `domain` when it runs, so check it after any change:

```sh
grep -A2 '^\[\[forwarding\]\]' /etc/numa/numa.toml
```

The default `local=/lan/` with `domain=lan` already lists `lan`; nothing more is
needed. If the new name is missing, add it to that list by hand, then
`numa-ctl stage --binary /usr/sbin/numa` and `/etc/init.d/numa restart`. Do not
run `gen-config --apply` on a customised file: it replaces the whole
`numa.toml` and drops every `[[forwarding]]` rule you added, including GL dynamic
DNS rules. `gen-config` without `--apply` writes `numa.toml.new` and prints a diff
only when the router has `diff`; the Flint 4 does not (BusyBox). Compare by hand,
then delete the file. `cmp` detects any difference, reordered lines included; the
greps then locate missing lines, but compare line membership only, so a swap of
lines between two `[[forwarding]]` blocks shows up in `cmp` and not in them:

```sh
cmp -s /etc/numa/numa.toml /etc/numa/numa.toml.new && echo identical
grep -vxFf /etc/numa/numa.toml /etc/numa/numa.toml.new     # only in the generated file
grep -vxFf /etc/numa/numa.toml.new /etc/numa/numa.toml     # only in the live file
rm /etc/numa/numa.toml.new
```

`numa-ctl` is the only supported way to enable, disable, upgrade and roll back.
Nothing starts numa at install time.

## Package facts

- The package manager is `apk` 3.0.5 (`apk-mbedtls`). The package arch is the
  constant `aarch64_cortex-a53`, the string in `/etc/apk/arch`. Do not take it
  from `apk --print-arch`: that prints `aarch64`, the default compiled into
  apk-tools, and the solver here rejects it.
- Packages are signed with one RSA-4096 key. The public half is
  `keys/numa-openwrt.pem` in this repo and `/etc/apk/keys/numa-openwrt.pem` on
  the router. `bootstrap.sh` provisions it; by hand:

  ```sh
  scp -O keys/numa-openwrt.pem root@router:/etc/apk/keys/
  ```

  Rotating the key means provisioning the new public half by hand, with the
  router at hand.
- `apk --no-network add /tmp/numa-<version>.apk` verifies the signature against
  `/etc/apk/keys/` and installs, upgrades or downgrades. Keep `--no-network`: a
  plain `apk add` first refreshes every repository index older than 4 hours, and the
  router cannot fetch GL's repositories, so it warns and stalls. `apk del numa`
  removes it. `apk list -I numa` shows what is installed.
- A removal runs `pre-deinstall`, which runs `numa-ctl disable` and drops the
  watchdog cron line. apk removes the package even if that script fails, so
  check `numa-ctl status` before removing, and `dig @127.0.0.1 example.com`
  after.

## First install

On a PC, copy three files out-of-band. `-O` forces the legacy SCP protocol:
OpenWrt ships no sftp-server and OpenSSH 9 defaults `scp` to SFTP, which fails
with `sftp-server: not found`.

```sh
sha256sum -c numa-<version>.apk.sha256
scp -O bootstrap.sh keys/numa-openwrt.pem numa-<version>.apk root@router:/tmp/
ssh root@router 'sh /tmp/bootstrap.sh /tmp/numa-openwrt.pem /tmp/numa-<version>.apk'
```

`bootstrap.sh` copies the key to `/etc/apk/keys/`, runs `apk add`, and caches
the package in `/etc/numa/pkgcache/`. It starts nothing. It also accepts an
`http(s)` URL of one release asset instead of a file; that is its only network
access. Then, on the router:

```sh
numa-ctl gen-config --apply
numa-ctl stage --apk /etc/numa/pkgcache/numa-<version>.apk
numa-ctl enable
# test one client: set its DNS to the router, confirm it resolves and is filtered
numa-ctl cutover lan
```

`stage` and `enable` first ask every upstream in `numa.toml` one query over its
own transport and stop if any is dead. `enable` refuses when
`dhcp.@dnsmasq[0].noresolv=1` is set and dnsmasq has no `server=` entries:
that is a leftover of a failed handoff, and it would be snapshotted as the
original. `noresolv=1` next to `server=` entries is a normal setting and passes.
Only UCI `dhcp.@dnsmasq[0].server` entries count: `server=` lines in
`/etc/dnsmasq.conf` or a conf-dir file do not, so move those to UCI
(`uci add_list dhcp.@dnsmasq[0].server=ADDR`) before `enable`.

## Hard rules

- **Never touch the GL UI DNS settings, AdGuard Home, or VPN-client DNS pages.**
  If GL rewrites the dnsmasq port back to 53 while numa holds `:53`, dnsmasq
  fails to start and **DHCP goes down**. `numa-ctl status` reports the drift.
- **Never touch a protected pool**: pools listed one per line in
  `/etc/numa/state/protected_pools` are refused by `cutover`. Add any site pool
  that must keep bypassing to its own DNS.
- GL dynamic DNS rules written into dnsmasq are bypassed once numa is primary.
  Re-express them as `[[forwarding]]` in `numa.toml`.
- `allow_from` is left empty on purpose. Since numa 0.26.0 an empty list means
  loopback plus private networks (RFC 1918, link-local, ULA `fc00::/7` and
  Tailscale `100.64.0.0/10`), not all peers. On this router the LAN RA RDNSS
  and DHCPv6 DNS advertise the router's ULA, and DHCPv4 hands out its LAN IPv4,
  so LAN clients stay inside the default even though the LAN also carries a GUA
  prefix; a client that reaches numa from a global IPv6 address needs that
  prefix listed. Reachability is still contained by the firewall: the `wan`
  zone must keep `input='DROP'` and **nothing may forward or expose `:53`**
  (`[dot]`/`[proxy]` stay disabled). Do not add a public or global prefix
  unless a client actually uses it.
- GL's DNS layer is armed but empty. `table inet dns_table` hooks `br-lan` and
  `br-iot` :53 into `dns_dispatcher`, which jumps to four chains
  (`aw_redirect`, `adg_redirect`, `policy_redirect`, `dns_redirect`). A GL UI
  toggle can fill them and redirect client DNS around numa and dnsmasq.
  `numa-ctl status` prints the chains and warns when one has a rule; check it
  after every firmware upgrade and every visit to the GL DNS pages. Undo the
  toggle in the GL UI. Do not edit the nft rules by hand.

## Firmware upgrade

`/etc/numa/` survives a settings-keeping flash only because the package ships
`/lib/upgrade/keep.d/numa`. sysupgrade builds its backup list on the **old**
system, so the file must be installed when you flash; the new firmware does not
keep `/etc/numa` on its own. The 4.11.0 flash kept it only because the old
package still shipped that file when the list was built. The file then went away
with the package, so the next flash would have dropped `/etc/numa`.

Before flashing:

1. `sysupgrade -l | grep '^/etc/numa'` must print lines. If it prints nothing
   while the package is installed, stop: the keep list is not in effect.
2. `ls /etc/numa/pkgcache/` must show the current `.apk`; keep a copy on the PC.
3. `numa-ctl disable` (restores dnsmasq on `:53` and checks that it answers).

The flash removes `/usr/sbin/numa`, `/usr/sbin/numa-ctl` and `/etc/init.d/numa`
with the package; `numa.toml`, `state/` and `pkgcache/` stay. `/tmp` is empty
after the reboot, so copy the installer and the key again from the PC, then
install from the cache:

```sh
scp -O bootstrap.sh keys/numa-openwrt.pem root@router:/tmp/
ssh root@router 'ls /etc/numa/pkgcache/ /etc/apk/keys/'
ssh root@router 'sh /tmp/bootstrap.sh /tmp/numa-openwrt.pem /etc/numa/pkgcache/numa-<version>.apk'
ssh root@router 'numa-ctl enable'
```

If `/etc/apk/keys/numa-openwrt.pem` survived, pass that path and skip copying the
key. If the cache is empty, also `scp -O numa-<version>.apk` to `/tmp/` and pass
that path. A re-installed package keeps your `numa.toml`, and `bootstrap.sh`
does not print the `gen-config --apply` step then: it would overwrite the file.

If the flash ran **without** `numa-ctl disable`, dnsmasq is still on `:5354`
with numa gone, and the router has no resolver on `:53`: nothing that needs a
name will work, including a URL fetch. Use `--repair`, which puts dnsmasq back on
`:53` first and checks that it answers, then installs. Copy the three files as
in "First install" (`bootstrap.sh`, the key and the package), then:

```sh
sh /tmp/bootstrap.sh --repair /tmp/numa-openwrt.pem /tmp/numa-<version>.apk
```

With `state/dnsmasq.orig` present it restores exactly what the snapshot holds.
Without it, it deletes `port`, and deletes `noresolv` only when dnsmasq has no
`server=` entries. Either way it removes the `6,0.0.0.0` DHCP options that
`enable` added to the pools listed in `state/dhcp-dns-added`, as `disable`
does. A repair that stopped before dnsmasq answered keeps the
snapshot, or a `state/repair.pending` marker when there was none, and running
`--repair` again retries the restart and the check. With the snapshot, use
`--repair` and not the commands below: they leave `noresolv=1` in place next to
explicit `server=` entries, and the snapshot holds the original value. Without
`state/dnsmasq.orig`, the same fix by hand is:

```sh
uci -q delete dhcp.@dnsmasq[0].port
[ -z "$(uci -q get dhcp.@dnsmasq[0].server)" ] && uci -q delete dhcp.@dnsmasq[0].noresolv
[ -f /etc/numa/state/dhcp-dns-added ] && while read -r p; do uci -q del_list "dhcp.$p.dhcp_option=6,0.0.0.0"; done < /etc/numa/state/dhcp-dns-added
uci commit dhcp && /etc/init.d/dnsmasq restart
dig +short @127.0.0.1 example.com    # must print an address
```

Afterwards:

- Reapply the `gl_tailscale` patch (docs/NOTES.md, "LAN and tailnet share one
  namespace"): the new firmware restores the stock script and the tailnet
  suffix returns. `numa-ctl status` warns when `dnsmasq domain` is the tailnet
  suffix.
- Check the `dns_dispatcher` chains in `numa-ctl status`.

## Upgrade and rollback (no firmware change)

```sh
numa-ctl upgrade                           # latest release, only if newer than the installed one
numa-ctl upgrade --version 0.25.2-r2       # that release, newer or older
numa-ctl upgrade /tmp/numa-<version>.apk   # a file you copied over
```

With no argument, `upgrade` asks GitHub which release is the latest (the
`/releases/latest` redirect) and compares it with the installed version as numbers.
If the installed version is the same or newer it says so and exits 0 without
changing anything. Otherwise it downloads `numa-<version>.apk` to `/tmp`.
`--version` skips that comparison and installs exactly that release, including an
older one. Naming the installed version stops with "already installed": apk cannot
reinstall an installed package from a file. Releases before `0.25.2-r2` have no apk.

The download needs DNS, which numa serves: with numa unhealthy, copy the file from a
PC instead.

```sh
sha256sum -c numa-<version>.apk.sha256
scp -O numa-<version>.apk root@router:/tmp/
ssh root@router 'numa-ctl upgrade /tmp/numa-<version>.apk'
```

Nothing changes until the download is complete, and `apk` checks the signature
when `stage` extracts the package, so a bad or truncated download stops there. A
signed package of another version under the requested name is caught after
`apk add`, before numa restarts: the previous version is put back and `upgrade`
exits non-zero. The file stays in `/tmp` after a failed upgrade, and after a
failed cache copy: `numa-ctl upgrade /tmp/numa-<version>.apk` retries it without
downloading again. The download is trusted no more than a file
copied by hand: the key in `/etc/apk/keys/` decides.

`upgrade` probes the upstreams, stages the new binary on `:5399` from the
package, runs `apk add`, restarts numa and runs the health suite. On a failure
it reinstalls the cached copy of the version it replaced, and exits non-zero. On
success it caches the new file under the installed package's name
(`numa-<version>.apk`), whatever the file was called; the cache keeps the two
newest. A bare `upgrade` no longer installs the newest cached package: use
`rollback`, or `upgrade /etc/numa/pkgcache/numa-<version>.apk`.

`upgrade` refuses to start when the installed version has no copy in the cache,
because a failed upgrade could not be rolled back. Copy that version's signed
`.apk` to `/etc/numa/pkgcache/numa-<installed-version>.apk` and run it again.
`numa-ctl upgrade --no-backup FILE` skips the check and accepts that a failure
leaves the new package installed.

```sh
numa-ctl rollback       # apk add the newest cached package that is not installed
```

After a second `rollback` you are back on the newer version: the cache is two
files and the command swaps to the one that is not installed.

Both commands run the `numa-ctl` that is installed now, and the scripts before
`v0.25.2-r4` have two faults. `r2` has a restart race that can report a healthy numa
as dead (H1) and make `upgrade` roll back. `r2` and `r3` call a plain `apk add`,
which first refreshes repository indexes older than 4 hours and stalls on this
router; a bare `upgrade` in them installs the newest cached package instead of
downloading. To leave r2 or r3, run the script from the new release once, from
`/tmp`. The signed package carries it (it is also `pkg/root/usr/sbin/numa-ctl` in
the release tag); a bare `upgrade` from it downloads the latest release:

```sh
d=$(mktemp -d /tmp/numa-new.XXXXXX) && apk extract --destination "$d" /tmp/numa-<version>.apk && sh "$d/usr/sbin/numa-ctl" upgrade
```

To install the package you copied instead, end with
`upgrade /tmp/numa-<version>.apk`. Each run extracts into a fresh directory and the
chain stops at the first failure, so it deletes nothing and never runs a leftover
script: an old script in a reused directory would run its bare `upgrade`, which
installs the newest cached package instead of downloading. `/tmp` is cleared at
reboot; `rm -rf "$d"` removes the directory sooner.

A rollback to r2 or r3 reinstalls that script, so run the command that follows it
from the same directory: `sh "$d/usr/sbin/numa-ctl" rollback`, or in a new shell
find it with `ls -d /tmp/numa-new.*`. With the r2 script a health check can fail
with the package installed and numa running: check `numa-ctl status` before
assuming a failure.

`apk --no-network add /tmp/numa-<version>.apk` alone also works and runs none of
the checks. It does not fill the cache either, so the next `upgrade` refuses until the
installed version's `.apk` is in `/etc/numa/pkgcache/`.
`stage` runs the candidate on `:5399` with a copy of the live state, so a bad
binary never touches `:53`.

The files the package installs under `/etc/numa/` (`allow.txt`,
`canary-block.txt`, `numa.toml.example`) are config files. If you edited one, an
upgrade or a rollback leaves your version in place and writes the packaged one
beside it as `<file>.apk-new`; an edited `/usr/sbin/numa-ctl` is replaced. After a rollback an
old binary can therefore run against a newer config. Compare by hand (the router
has no `diff`):

```sh
find /etc -name '*.apk-new'
cmp /etc/numa/allow.txt /etc/numa/allow.txt.apk-new
```

Nothing checks for a newer release on its own, and there is no dry run:
`numa-ctl upgrade` installs the latest release when it is newer. `numa-ctl status`
prints the installed `package:` line.

## Watchdog

`enable` installs one cron line, replacing any earlier one:

```text
* * * * * [ -x /usr/sbin/numa-ctl ] && /usr/sbin/numa-ctl watchdog
```

It probes the canary on `127.0.0.1:53`; after 3 consecutive misses it runs
`disable`, leaves `/etc/numa/state/FAILED_OPEN`, and logs `daemon.crit`. This is
**fail-open**: the router falls back to dnsmasq rather than losing DNS. `enable`
clears the flag. The watchdog exits quietly when numa is not installed or not
enabled, and `numa-ctl status` reports duplicate or stale cron entries.

The probe runs once a minute and three misses are needed, so a hung numa takes DNS
down for about 3 to 4 minutes before dnsmasq is back (169 s measured on the Flint
4, plus up to a minute if the hang starts just after a tick).

If there is no `state/dnsmasq.orig`, `disable` (and so the watchdog) changes
nothing, does not stop numa, logs that dnsmasq was **not** restored and exits
non-zero. The restore steps go to stderr, not to the log: run `numa-ctl disable` in
a terminal to see them, and run them in the order shown.

If dnsmasq does not answer on `:53` after the restore, `disable` keeps the
snapshot, logs an `ERROR: dnsmasq restored from the snapshot ...` line instead of
`numa disabled`, and exits non-zero. The watchdog sets `FAILED_OPEN` and does not
retry. Read that `ERROR` line (dnsmasq answers but cannot resolve, or does not
answer at all), fix the listener or the upstream, and run `numa-ctl disable` again
while the snapshot remains. Run `numa-ctl enable` only after
`numa disabled; dnsmasq answers on :53` is logged and you want numa back.

Test it only after `numa-ctl enable` has completed and `ls /etc/numa/state/dnsmasq.orig`
finds the snapshot: without it the drill leaves a stopped numa holding `:53`, and
DNS stays down. Then run `kill -STOP $(pidof numa)` with `logread -f -e numa-ctl`,
from an SSH session opened by IP. This takes DNS down for the whole drill (about 3
minutes), so do it when the LAN can lose DNS. After `watchdog: 3 consecutive
failures, failing open` and `numa disabled`, numa is gone; `numa-ctl enable` brings
it back and clears `FAILED_OPEN`.

If the drill leaves DNS down, `kill -CONT $(pidof numa)` gives it back at once, and
`rm /etc/numa/state/FAILED_OPEN` re-arms the watchdog. Or run `numa-ctl disable`
in the SSH session and follow the steps it prints.

## Open decisions

Until answered, defaults hold:
1. the current LAN DHCP option-6 host keeps serving; decide whether numa
   replaces it after cutover.
2. the iot pool and any protected pool keep bypassing to their own DNS.
3. Upstream provider: Quad9 DoH.
4. Watchdog is fail-open.
