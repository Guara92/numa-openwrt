# Decisions

Each record: the decision, the evidence, and what reopens it. The raw benchmark
tables and the harness are in git history at tag `pre-apk`
(`docs/BENCH.md`, `docs/BENCH-mimalloc.md`, `scripts/bench-variants.sh`).

## 1. mimalloc with `MIMALLOC_ARENA_RESERVE=64M`

**Decision.** numa is built with mimalloc (upstream links it on musl), and
`/etc/init.d/numa` exports `MIMALLOC_ARENA_RESERVE=64M` to procd. Override it in
`/etc/numa/numa.env`.

**Evidence.** Measured on the Flint 4, 2026-10-05, numa 0.24.1, one factor per
run against the default:

| setting | VmSize | VmRSS | cached qps | CPU per query |
|---|---|---|---|---|
| default (1 GiB arena) | 1048 MB | 28 966 kB | 41 454 | 0.0689 ms |
| `ARENA_RESERVE=64M` | 87.6 MB | 28 450 kB | 41 422 (-0.08 %, noise) | 0.0688 ms |

Means of six runs per side, ABBA order; VmSize was the same on every 64M run. The other knobs
(`PURGE_DELAY`, `PURGE_DECOMMITS`, `MINIMAL_PURGE_SIZE`, `ALLOW_THP`,
`USE_NUMA_NODES`) either raised RSS by 40-50 % with no qps gain, or cost qps
(`PURGE_DELAY=0`: -4.5 % qps, +7 % CPU). Only the arena reserve is set.

The reload-time RSS numbers in that matrix come from the pre-v0.25.0 reload
path and do not apply. On v0.25.0 the arena reserve is unaffected by upstream's
`PURGE_DELAY=0` and `mi_collect` calls around a reload.

**Cost.** Under a cold load of 5000 unique names the arena grew by one step
(89 696 kB to 155 296 kB VmSize) and stayed there, with no OOM and no failed
resolution. That path is bound by the DoH upstream, so it is a memory
observation and not a qps comparison. The micro-benchmark
(`pipeline_parallel`) was not run.

**Reopens when.** Upstream changes its allocator or its `mi_option_set` calls;
the cache or blocklist is sized several times larger; or `VmRSS` on the device
grows past 64 MB.

## 2. Publish `generic`; the `cortex-a73` build is worse

**Decision.** The package carries the `generic` binary (`build.publish =
"generic"` in `upstream.lock`). The `cortex-a73` binary is still built and
uploaded for `numa-ctl stage --variant cortex-a73`, nothing else. That path runs
an unsigned binary as root on `:5399`: its `.sha256` comes from the same release
and only catches a damaged download. `stage` warns when it is used, and it is
for testing.

**Evidence.** Protocol v2, 2026-11-18, numa v0.25.2-r1, GL-BE14000 (MT7988A, 4x
Cortex-A73), router idle, 12 runs in ABBA order, 6 pairs. The noise floor from an
A/A run was 2.1 % on the mix phase, so the threshold was 4.2 %.

| phase | metric | generic | cortex-a73 | paired delta (mean / min / max) |
|---|---|---|---|---|
| mix (fixed load) | CPU per query | 0.0726 ms | 0.0882 ms | +21.4 % / +15.8 % / +25.7 % |
| saturated | qps | 42 249 | 34 019 | -19.4 % / -22.9 % / -14.7 % |
| DoT | CPU per query | 0.0432 ms | 0.0437 ms | +1.2 % / -5.4 % / +7.4 % |

Memory is the same (VmSize 1073 MB, VmRSS 29.6 vs 30.0 MB). The decision rule
was fixed before the run: a73 worse if mix CPU per query is above the threshold
in every pair. It was, in all six.

The DoT result matches the expectation that `ring` picks its AES and SHA code at
runtime, so `-C target-cpu=cortex-a73` buys nothing on the TLS path.

**Not resolved.** `target-cpu=cortex-a73` (rustc) and `-O3 -mcpu=cortex-a73` (C,
mimalloc) changed together, so which half costs the 20 % is unknown. It does not
change the decision.

**Practical size.** At the live average of 1.2 qps the difference is about 4 us
of CPU per second. The decision removes a portability risk (a73 enables `aes`,
`sha2` and `crc` at compile time, which a Cortex-A53 SoC without the crypto
extension would trap on) rather than a user-visible slowdown.

`targets/flint4.features` and `scripts/check-features.sh` stay: they pin what
`target-cpu=cortex-a73` enables, and fail when a rustc bump widens that set.

**Reopens when.** A rustc or mimalloc change alters the code generated for
cortex-a73, or numa starts doing DNSSEC or TLS work in-process at a rate where
the ISA flags matter. Re-run the mix, saturated and DoT phases and compare to the
table above.

## 3. Upstreams: Quad9 DoH primary, Cloudflare DoH fallback

**Decision.** `numa-ctl gen-config` and `numa.toml.example` ship
`https://9.9.9.9/dns-query` as the primary and `https://1.1.1.1/dns-query` as the
fallback. A proposal to move Cloudflare to the primary was rejected.

**Evidence.**
- IP literals give `reqwest` no hostname to resolve, so `bootstrap_resolver`
  never sends the upstream name in plaintext. With `RUST_LOG=debug` the hostname
  form logs a `bootstrap_resolver: resolved dns.quad9.net` line and the IP form
  logs none. Encryption is unchanged: TLS with certificate validation.
- Both endpoints answered 120 of 120 unique names with no 403, and on
  2026-12-09 both answered DoH from the router with `dig +https +tls-ca`.
- A bare IP in `fallback` becomes a plaintext UDP upstream, so the fallback must
  stay an `https://` entry.

**Cost.** Every query that hedges (after `hedge_ms = 200` without an answer)
shows that name to Cloudflare as well as Quad9. Upstream's own figure for 200 ms
is +7 % upstream queries for p99 869 ms down to 476 ms. The hedge rate and p99
on this router are [TBD].

A dead primary used to hide behind the working fallback, because the health
suite only proves that some upstream answered. `numa-ctl stage`, `enable` and
`upgrade` now ask every configured upstream first and refuse to continue if one
is dead, and `numa-ctl status` warns when the primary is failed or the fallback
is asked first.

**Reopens when.** Quad9 stops answering for this line (the pre-flight probe and
`status` report it), or a measured p99 from the router justifies changing the
order.

## 4. `numa-ctl upgrade` downloads the release when asked

**Decision.** `numa-ctl upgrade` with no argument downloads the latest release
and installs it only if it is newer than the installed package; otherwise it
stops with exit 0. `--version V` installs that release, older ones included. A file
argument still works. Nothing runs by itself: there is no cron job and no check
command.

**Evidence.** From a workstation on 2026-12-11, against the real repository:
`curl -sIL .../releases/latest` ends at `.../releases/tag/v0.25.2-r3`;
`.../releases/download/v0.25.2-r3/numa-0.25.2-r3.apk` returns the 4 771 092 byte
file whose sha256 equals the release's `.sha256`; the ipk-era `v0.25.2-r1` and an
unknown tag return 404, and `fetch` leaves no partial file. The router has `curl`
8.6.0 (`uclient-fetch` cannot download from `github.com` on this firmware, see
NOTES). The version is `<upstream>-r<rev>`, the release tag is `v` plus that, the
file is `numa-<version>.apk`, and the compare is numeric. On the router: [TBD].

**Cost.**
- The download needs working DNS, which numa serves. With numa unhealthy the file
  route is the only one. Nothing is changed before the download completes and
  `stage` has verified the signature.
- The signature proves a package is ours, not that it is newer. The default path
  refuses an equal or older release, but `--version` installs any signed release,
  including an old vulnerable one. That is the point of the option.
- The file name of a release asset is not authenticated: a validly signed older
  package can sit under a newer name, and `apk add` installs it. After `apk add`,
  `numa-ctl` compares the installed version with the one it asked for and, if they
  differ, puts the previous package back before numa restarts.
- apk 3.0.5 cannot reinstall an installed package from a file: `apk add` has no
  reinstall option and installs nothing when the package is already there, and
  `apk fix --reinstall` takes names and skips a package it cannot find in a
  repository or cache. Naming the installed version therefore stops, and `upgrade`
  refuses to restart numa when `/usr/sbin/numa` is missing after `apk add`.
- The GitHub `latest` pointer only chooses which version to fetch; it is never
  trusted for authenticity.
- `upgrade` runs the installed script, so the feature is available from the
  release that ships it.

**Rejected.** The GitHub API (60 requests an hour unauthenticated, JSON parsing for
one field), checking the `.sha256` (the apk signature already covers integrity),
and any scheduled check.

**Reopens when.** GitHub stops redirecting `/releases/latest` to the tag, or the tag
and asset naming changes.
