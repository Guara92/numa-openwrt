# numa bench (real aarch64, GL-BE14000)

Data for upstream PR #395. The variant grid and the router vs HA/Pi4 A/B are
filled in below.

**Variant names.** The numbers below come from the v0.24.1 grid, which had a
`musl`/`mimalloc` axis. The current build has one variant per CPU (`generic`,
`cortex-a73`), both with mimalloc. The allocator and CPU comparisons still hold;
re-measure before quoting an absolute qps for a current build.

## Variants

| variant | note |
|---|---|
| upstream official aarch64 | baseline (= Pi4 build) |
| generic-musl | |
| generic-mimalloc | published (best throughput + CPU/query) |
| cortex-a73-musl | |
| cortex-a73-mimalloc | -6 to -8% vs generic-mimalloc |

Allocator and CPU effects are separable by comparing across the grid.

## Protocol v2: generic vs cortex-a73 (v0.25+)

Question: does the `cortex-a73` build spend measurably less CPU per query than
`generic` on the router, under a load that resembles its real traffic? If not,
the a73 CI leg and the a73 release asset are dead weight and can go.

Driver: `scripts/bench-variants.sh`. Estimated wall time on the router: 9-11
min for the default 12 runs (3 ABBA/BAAB blocks, ~45 s per run plus ~1 min
setup) [TBD: confirm on the first real run], capped by `BUDGET=840` s (whole
blocks only).

### What v1 got wrong

| v1 | problem |
|---|---|
| 52 cached names, saturating | The whole working set fits in L1/L2. No blocklist-hit path, no miss path, and a saturated resolver is not how a home router runs (tens to hundreds of qps). |
| qps as the headline | The router pins Ethernet IRQs to CPU0 (see the A/B diagnostics below), so a ~40k qps ceiling can be the kernel receive path. `-T 4 -c 32` not raising qps is consistent with that; v1 read it as "resolver limit" without separating the two. qps at saturation mixes both. |
| CPU/query from `sum(/proc/<pid>/task/*/stat)` | Threads that already exited (tokio blocking pool) drop out of the sum. `/proc/<pid>/stat` keeps them. |
| No settle gate | The staged process loads the blocklist and runs cache warm at start; nothing waited for that to finish before measuring. |
| Means only, no noise floor | 3 rounds, no A/A. A 4-6% delta had no stated noise to compare against. |
| "a73 ISA helps TLS/DNSSEC" | Does not hold for ring. Its aarch64 AES/PMULL/SHA2 paths are chosen at runtime from `getauxval(AT_HWCAP)` (ring 0.17.14, `src/cpu/arm/linux.rs`); `-C target-cpu` only adds a static fast path (`cpu/arm.rs`, `cfg!(target_feature = "aes")`). generic and a73 run the same ring assembly on an A73. Predicted result: no difference. Phase `dot` below tests it directly. |

Not fixed, cannot be fixed inside the budget: with `lto = "fat"` a 2-5% delta
between two binaries can be code layout, not `target-cpu`. A/A with one binary
does not catch this. Treat a borderline result as "no difference".

### Workload

One file set, generated once with fixed seeds; every run and both variants see
identical queries. The fake upstream is `dnsmasq` on the load PC, answering any
`*.bench.test` instantly (TTL 1 h), so the miss path costs the same on every
run and no internet is involved.

| phase | load | dnsperf | time |
|---|---|---|---|
| warm | 300 names x A/AAAA | `-c 1 -Q 2000 -n 1` | 1 s |
| `mix` (primary) | cache hits (Zipf-like skew over 300 names, 55% A / 45% AAAA) and names sampled from the live blocklist in the live 59:16 ratio, plus 20 unique-name misses per second (0.17%) forwarded to the LAN upstream (plain UDP) | `-c 8 -Q 12000 -l 12` | 12 s |
| `sat` | cached only, 300 names, no rate cap (continuity with v1) | `-c 8 -l 10` | 10 s |
| `dot` | cached only over DoT, 4 connections, 6000 qps | `-m dot -c 4 -Q 6000 -l 8` | 8 s |

- `HIT`/`BLK` (default 59:16) are the live ratio of cached+local+coalesced to
  blocked (see "Live traffic reference"). Misses are an absolute rate
  (`MISS_PER_S=20`), not a share. The live 25% miss share is not
  reproducible at stress rates: numa opens one UDP socket per forwarded
  query, and the router tracks each as a conntrack entry that lives up to
  180 s. Its table holds 23 768 entries (about 0.6k used at idle); a first run
  with 25% misses at 12k qps (3000 flows/s) filled it and dmesg logged
  `nf_conntrack: table full, dropping packet`, which also drops new LAN
  connections. The script now refuses to start above 70% conntrack use,
  checks before every run, and aborts above 85% after `mix`.
- The miss path here is plain UDP to a LAN host and is a trickle, so it is
  not a CPU factor in this benchmark. Real misses go to DoH. In production 17% of all
  queries go to DoH upstreams (p50 15 ms, network-bound, TLS client CPU) and
  8% to the local dnsmasq. The DoH client cost is not modeled.
- HTTPS/SVCB queries (13% live) are left out: the fake upstream returns NODATA
  without an SOA, so they would not be cached and would shift the mix.
- `mix` runs at a fixed offered load so the resolver is not saturated and CPU
  per query is comparable. `RATE=12000` is a guess at about half of the mixed
  capacity [TBD: confirm on the first run; lower it if `mix` rows are marked
  invalid for achieved qps]. It is a stress rate, about 10^4 times the real
  load; see below.
- The staged config is the live `/etc/numa/numa.toml` with only `[server]`
  bind/api/data_dir, `[upstream]`, `[dot]` and `blocking.lists` replaced, and
  `blocking.refresh_hours = 720` (no list refresh mid-run). numa downloads
  remote lists on every start (the on-disk cache is only a fallback), so the
  script fetches the Hagezi list once on the PC, pushes it to the router and
  loads it as a `file://` source: every run parses identical content, none
  depends on the internet, and the sampled blocked names are in the list. The
  per-query lookup is the same; only start-up differs from production.
- Not covered: DoH upstream (TLS client plus internet variance), DNSSEC
  validation, recursive mode, TCP.

### Live traffic reference (2026-11-18, v0.25.2, read-only)

From `/stats` (uptime 2796 s) and the last 1000 entries of `/query-log` on the
deployed instance. Nothing on the router was changed.

| item | value |
|---|---|
| queries since start | 3376 (about 1.2 qps average) |
| peak seen in the last 1000 | 68 queries in one second; the next seconds: 57, 37, 16 |
| path share | cached 56.2%, blocked 15.9%, DoH upstream 17.4%, dnsmasq-forwarded 8.1%, local zone 2.2%, coalesced 0.3% |
| types (last 1000) | A 47%, AAAA 38%, HTTPS 12%, PTR 2%, SVCB 1% |
| skew (last 1000) | 181 distinct names; top name 13.5% (Sentry ingest), then 5.9%, 3.1% |
| transports | UDP 100%; no DoT, DoH or TCP clients |
| resolver latency (query log) | cached p50 45 us, blocked p50 8 us, local 8 us, DoH upstream p50 15 ms / p90 69 ms |
| state | cache 879 entries, 252 577 blocked domains, RSS 31.7 MB, 0 errors, 0 refused |
| numa CPU | 413 ticks (4.1 s) since start; 5 ticks in a 10 s window = 0.5% of one core |
| router | 4 cores at ~4% busy, irq+softirq ~1%, load 0.4, 1.4 GB available, thermal zones 56-57 C, no cpufreq |

Consequences:

- At this load numa uses about 0.15% of one core. A -8% CPU/query difference
  between builds is about 4 us of CPU per second. It cannot be observed.
  Protocol v2 is a stress test of efficiency, not a prediction of what a
  user sees. The only outcome it can produce is "a73 is not better".
- The old 52-name set was not unrealistic for hit skew (the live top-3 names
  are 22% of queries), but a 12-20k qps saturating run is far outside
  anything this router serves.
- The CPU is a Cortex-A73 (`CPU part 0xd09`) and advertises `aes pmull sha1
  sha2 crc32`, so ring's runtime detection would pick the crypto paths for
  both builds.
- Router checks relevant to the script: `/tmp` is tmpfs (977 MB free, state
  dir is 4.8 MB, blocklist cache 5.0 MB); `taskset` and `getconf` are absent
  (the script falls back to `CLK_TCK=100`); BusyBox `wget` has no `--header`
  (the bench API is on loopback, which numa exempts from the token; checked
  against the local build only); the live API on the LAN address returns 401
  without the `api_token`.

### Per-run sequence

1. Copy state dir, start the binary on `[::]:5399` (DoT `5398`), wait until
   `domains_loaded > 1000` and the process burns <= 1 tick/s for 3 s in a row
   (max 60 s).
2. warm, then `mix`, `sat`, `dot`. Around each phase: snapshot
   `/proc/<pid>/stat` utime+stime, `/proc/stat` (busy, irq+softirq), `/stats`
   query counters, thermal zone.
3. Read VmSize/VmHWM/VmRSS, kill the process.

Schedule: `ABBA BAAB ABBA` (cancels linear drift such as thermal or background
load). Pair `i` is runs `2i-1, 2i`; the report uses paired deltas.

### Metrics

| metric | source | use |
|---|---|---|
| `proc_ms_q` | numa process CPU ms / completed query | **primary**, `mix` and `dot` |
| `lat_avg_ms` | dnsperf | `mix`: sanity, a73 must not add latency |
| `qps` | dnsperf | `sat` only |
| `sys_ms_q` | all CPUs busy ticks / query | context only: includes the kernel network path, the live numa and every other daemon |
| `irq_ms_q` | irq+softirq ticks / query | shows how much of `sys_ms_q` is the receive path |

CPU ticks are 10 ms (`CLK_TCK=100`): `mix` is about 144k queries, so the
primary metric resolves well below 1%.

### Validity gates (a row is dropped, with a warning, when any fails)

- completed >= 99.5% of sent, all responses NOERROR, no `errors`/`refused`
  growth in `/stats`;
- `mix` and `dot` achieved qps >= 97% of the target (otherwise the resolver
  was saturated and CPU/query is not comparable);
- `mix` server-side shares within 2 points of HIT/BLK/miss (the workload
  really hit the three paths); `sat`/`dot` >= 99% cached.

### Procedure

```sh
# PC, wired, same /24 as the router. Needs dnsperf >= 2.10, dnsmasq, curl,
# key-based ssh to the router, UDP 5300 open from the router to the PC.
gh release download v0.25.2-r1 -R Guara92/numa-openwrt \
  -p 'numa-generic*' -p 'numa-cortex-a73*' -D /tmp/numa-bin
(cd /tmp/numa-bin && sha256sum -c numa-generic.sha256 numa-cortex-a73.sha256 && chmod +x numa-generic numa-cortex-a73)

# 1. Noise floor, once per router/session: same binary under two labels.
#    4 runs, about 3 min. Off-peak; the router is live.
ROUTER=root@<router v4> BLOCKS=1 scripts/bench-variants.sh \
  generic=/tmp/numa-bin/numa-generic same=/tmp/numa-bin/numa-generic

# 2. The comparison. 12 runs, 9-11 min.
ROUTER=root@<router v4> scripts/bench-variants.sh \
  generic=/tmp/numa-bin/numa-generic cortex-a73=/tmp/numa-bin/numa-cortex-a73
```

Output: a paired table (mean, min, max of `(cortex-a73 - generic)/generic`
per pair, plus per-variant CV), memory per variant, and
`$TMPDIR/numa-bench/results.csv` with every row.

### Decision rule (fixed before running)

`T = max(3%, 2 x largest |paired delta| in the A/A run)`.

| outcome | condition | action |
|---|---|---|
| a73 better | `mix proc_ms_q` delta <= -T in every pair **and** `dot proc_ms_q` delta <= +T | candidate for `build.publish`; see portability below |
| a73 worse | `mix proc_ms_q` delta >= +T in every pair | drop the a73 leg |
| otherwise | | no measurable difference: keep `generic`, drop the a73 leg |

Portability, independent of the numbers: the ipk is tagged
`aarch64_cortex-a53`. A `-C target-cpu=cortex-a73` build enables `aes`, `sha2`
and `crc` at compile time (`rustc --print cfg`), and ring then skips its
runtime check for them. On an A53 SoC without the crypto extension (BCM2837,
Raspberry Pi 3) that is an illegal instruction on first TLS use. Not measured
here; it is a reason to ship `generic` in the ipk even if a73 wins by a small
margin.

### Results v2

2026-11-18, router `GL-BE14000` (MT7988A, 4x Cortex-A73), numa v0.25.2-r1
assets `numa-generic` (sha256 `d6cbf02f...`) and `numa-cortex-a73`
(`e6ca96e6...`), live numa left running on `:53`. Load from the wired PC,
`bench-variants.sh` defaults (`RATE=12000`, `MISS_PER_S=20`, `HOT=300`).
Router idle (load 0.5, 56 C throughout, conntrack peak 3.5k of 23.8k). All 36
rows passed the validity gates.

Noise floor (A/A, same binary twice, 4 runs): paired `mix proc_ms_q` delta
-2.0% / -2.1%, `dot proc_ms_q` -3.1% to -14.5%, `sat` qps -3.2% to +0.1%. So
`T(mix) = max(3%, 2 x 2.1%) = 4.2%`; the `dot` gate is loose (T about 29%).

12 runs, ABBA BAAB ABBA, 6 pairs:

| phase | metric | generic | cortex-a73 | paired delta (mean / min / max) |
|---|---|---|---|---|
| `mix` | `proc_ms_q` | 0.0726 | 0.0882 | **+21.4% / +15.8% / +25.7%** |
| `mix` | `lat_avg_ms` | 0.448 | 0.494 | +10.8% / -3.9% / +24.6% |
| `dot` | `proc_ms_q` | 0.0432 | 0.0437 | +1.2% / -5.4% / +7.4% |
| `sat` | `qps` | 42 249 | 34 019 | **-19.4% / -22.9% / -14.7%** |
| `sat` | `proc_ms_q` | 0.0640 | 0.0762 | +19.1% / +16.9% / +23.5% |

| variant | VmSize | VmHWM | VmRSS |
|---|---|---|---|
| generic | 1073 MB | 36.0 MB | 29.6 MB |
| cortex-a73 | 1073 MB | 37.4 MB | 30.0 MB |

Outcome by the decision rule: **a73 worse**. `mix` CPU/query is +15.8% or more
in every pair against `T = 4.2%`. `dot` shows no difference, as predicted
from ring's runtime dispatch: the ISA flags buy nothing on the TLS path. The
penalty is larger than the v0.24.1 figure (-6 to -8% qps) and the pair
spread is tight, so layout noise does not explain it.

Not resolved: `target-cpu=cortex-a73` (rustc) and `-O3 -mcpu=cortex-a73`
(C, mimalloc) were changed together, so which half costs the 20% is unknown.
This does not matter for the decision (neither half is worth keeping) but
would matter for an upstream report.

Practical size: at the live 1.2 qps average the difference is about 4 us of
CPU per second. The result removes a build leg and a portability risk; it
does not change anything a user can observe.

## Method v1 (v0.24.1 grid; superseded by Protocol v2)

Target: `numa-ctl stage --variant V --keep` -> `[::]:5399` on the router (LAN
zone input is allowed), where `V` is `generic` or `cortex-a73`. Run off-peak;
the router is live.

Load from a wired LAN PC with `dnsperf` 2.x (note: `-q` is max outstanding,
`-Q` is max qps):

```sh
dnsperf -s <lan v4> -p 5399 -d cached.txt -c 8 -l 12
```

`cached.txt` = 52 popular names, warmed once (`-c 1 -l 3`). Grid = 3
round-robin rounds over the 5 variants; the mimalloc pair is re-confirmed with
order A B B A x3. Stop the staged process with
`pgrep -f '^/tmp/numa-stage/numa'` - a bare `pkill -f /tmp/numa-stage/numa`
matches the ssh shell itself and kills nothing.

Metrics: qps; `VmRSS`/`VmSize` from `/proc/<pid>/status`; resolver CPU per
query from the sum over `/proc/<pid>/task/*/stat`
(`sum(utime+stime)/CLK_TCK/queries`).

Microbench: `cargo bench --no-run --bench throughput` with the variant's flags,
copy the binary to the router, run the `pipeline_parallel` group with 1/2/4
threads.

## Results

### End-to-end (dnsperf, cached)

Router, `:5399`, `cached.txt` = 52 names warmed first, `dnsperf` 2.x, `-c 8
-l 12`. Means; mimalloc rows are 6 ABBA runs, the rest 3 round-robin rounds.

| variant | mean qps | VmSize | VmRSS |
|---|---|---|---|
| upstream official aarch64 | 29 273 | 33 MB | ~20 MB |
| generic-musl | 29 629 | 33 MB | ~20 MB |
| cortex-a73-musl | 28 515 | 33 MB | ~20 MB |
| generic-mimalloc | 41 014 | 1072 MB | ~36 MB |
| cortex-a73-mimalloc | 38 512 | 1072 MB | ~36 MB |

Effects (same run):

| comparison | delta | reading |
|---|---|---|
| generic-musl -> generic-mimalloc | +39% | mimalloc |
| cortex-a73-musl -> cortex-a73-mimalloc | +34% | mimalloc |
| generic-musl -> cortex-a73-musl | -3.8% | a73 |
| generic-mimalloc -> cortex-a73-mimalloc | -6.1% | a73 |
| upstream -> generic-musl | +1% | noise |

- mimalloc is the win (+34-39%): the allocator, not the ISA tuning.
- `-C target-cpu=cortex-a73` costs ~4-6% cached throughput vs generic; kept
  anyway (see Decision).
- mem: mimalloc reserves ~1 GB **VmSize** (virtual arenas) but only ~20-36 MB
  RSS; the live numa reports VmSize 1048 MB, VmRSS 24.5 MB, VmHWM 37 MB.
  Address space, not RAM. Requirement: `overcommit_memory != 2` and no
  `ulimit -v` (router: overcommit=0, `ulimit -v` unlimited).
- not measured: the cold/unique path, DNSSEC on.

### Confirmation: generic-mimalloc vs cortex-a73-mimalloc (`-T 4 -c 32`)

Re-run with higher client parallelism to rule out a client-side ceiling, ABBA
x3, CPU/query summed over the staged pid's `/proc/<pid>/task/*/stat`
(`CLK_TCK=100`).

| variant | mean qps | CPU ms/query | dropped/run |
|---|---|---|---|
| generic-mimalloc | 38 958 | 0.0697 | 54 |
| cortex-a73-mimalloc | 35 760 | 0.0758 | 71 |

- More client parallelism did not raise qps: the earlier ~41k was the
  resolver/host limit, not the client, so the grid stands.
- a73 is -8.2% qps here (reproduces the -6.1% grid figure) and +8% CPU/query:
  no efficiency upside. The only unmeasured a73 upside is its ISA on
  TLS/DNSSEC paths (off).

### Microbench (`pipeline_parallel`)

Not run. The ISA question it was meant to answer is covered by phase `dot` in
Protocol v2, which needs no cross-built criterion binaries.

## Decision

`build.publish = generic-mimalloc` (switched 2026-10-05).

mimalloc is the win and ships either way. On top, generic beats a73 on cached
throughput (a73 -6 to -8%) and on CPU/query (a73 +8% CPU per query), so there
is no efficiency upside. The only a73 upside is its ISA (aes/sha2/crc) on
TLS/DNSSEC paths, which are off. Revisit only if DNSSEC/TLS-heavy server paths
are enabled and re-measured.

Erratum (2026-11-18): the ISA upside did not hold. ring selects its AES/SHA2
code at runtime regardless of `target-cpu`, and Protocol v2 on v0.25.2 found
a73 +21% CPU/query and -19% saturated qps against generic, with no gain on
DoT (see Results v2). `build.publish = "generic"` stays; the a73 variant has
no remaining justification.

## A/B: router vs HA add-on (Pi4), 2026-10-05

Load client wired (`enp11s0`, `<client v4>/24`), same /24 as both targets.
`dnsperf` 2.x, `cached.txt` = 52 popular names, warmed once per target first.

| target | build | host |
|---|---|---|
| A `<router v4>` | `cortex-a73-mimalloc` (published then) | GL-BE14000, MT7988A, 4x Cortex-A73 |
| B `<ha-host v4>` | upstream `numa-linux-aarch64` (generic) | Raspberry Pi 4 (BCM2711, 4x Cortex-A72), HA add-on, `host_network` |

### Throughput (cached, 8 clients, 15s, order A B B A x3)

```
dnsperf -s <ip> -p 53 -d cached.txt -c 8 -l 15
```

| round | A qps (a/b) | B qps (a/b) |
|---|---|---|
| 1 | 28371 / 28848 | 19980 / 19885 |
| 2 | 29140 / 28538 | 20245 / 20202 |
| 3 | 28726 / 28695 | 20186 / 20135 |

| target | mean qps | avg latency under load | dropped/run |
|---|---|---|---|
| A router | 28 720 | 2.77 ms | 66 |
| B Pi4 | 20 105 | 2.97 ms | 122 |

Router is **1.43x** the Pi4 in qps; drops <0.05% both.

### Low load (1 client, 500 qps cap, 15s)

```
dnsperf -s <ip> -p 53 -d cached.txt -c 1 -Q 500 -l 15
```

| target | dig avg latency | ping RTT (30x) | ping TTL | resolver cost (dig - RTT) |
|---|---|---|---|---|
| A router | 0.46 ms | 0.45 ms | 64 | ~0.01 ms |
| B Pi4 | 0.27 ms | 0.23 ms | 64 | ~0.04 ms |

### Reading

- Throughput tracks hardware + allocator: the variant grid above shows
  mimalloc is the win (+34-39%) and the a73 ISA tuning is neutral-to-negative,
  so the 1.43x vs the Pi4 comes from mimalloc plus A73-vs-A72, not the flags.
- The low-load gap is **network, not numa**: TTL is 64 for both (same subnet,
  zero L3 hops), so the ~0.2 ms difference is the router's software packet
  path, not an extra hop. Net of RTT the resolver adds ~0.01 ms (router) vs
  ~0.04 ms (Pi4) - sub-tenth-of-ms on both.
- Router-side diagnostics (2026-10-05): no `cpufreq` (no DVFS); `tc` only the
  default `fq_codel` (no SQM); nftables empty (the router uses iptables-legacy);
  Ethernet IRQs pinned to CPU0 (`/proc/interrupts`, 0 on CPUs 1-3), so network
  processing is single-core there. `ethtool -c` exposes no coalescing params.
- For a home LAN (tens to hundreds of qps) both are far beyond the need. The
  router's measurable win is throughput headroom and removing the HA host from
  the DNS path, not low-load latency.
