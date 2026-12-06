#!/bin/sh
# A/B benchmark of two numa binaries on the router, driven from a wired LAN PC.
# Usage: ROUTER=root@<router v4> scripts/bench-variants.sh generic=dist/numa-generic cortex-a73=dist/numa-cortex-a73
# Protocol and how to read the output: docs/BENCH.md ("Protocol v2").
#
# Needs on the PC: dnsperf >= 2.10 (-m dot), dnsmasq, curl, ssh, awk.
# Needs on the router: the live /etc/numa config and state (read only), BusyBox ash, wget.
# The blocklist is fetched once on the PC and pushed, so no run depends on the internet.
# LOCAL=1 runs the router side on this machine (dry run; both labels may be one binary).
set -eu

ROUTER=${ROUTER:-}
LOCAL=${LOCAL:-}
ROUTER_IP=${ROUTER_IP:-${ROUTER#*@}}
PC_IP=${PC_IP:-}
UP_PORT=${UP_PORT:-5300}
PORT=${PORT:-5399}
API=${API:-5381}
DOT_PORT=${DOT_PORT:-5398}
HIT=${HIT:-59}
BLK=${BLK:-16}
MISS_PER_S=${MISS_PER_S:-20}
CT_START_MAX_PCT=${CT_START_MAX_PCT:-70}
CT_ABORT_PCT=${CT_ABORT_PCT:-85}
RATE=${RATE:-12000}
DOT_RATE=${DOT_RATE:-6000}
HOT=${HOT:-300}
P1=${P1:-12}
P2=${P2:-10}
P3=${P3:-8}
BLOCKS=${BLOCKS:-3}
BUDGET=${BUDGET:-840}
BLOCKLIST_URL=${BLOCKLIST_URL:-https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/wildcard/pro-onlydomains.txt}
BLOCKLIST_FILE=${BLOCKLIST_FILE:-}
LIVE_CONF=${LIVE_CONF:-/etc/numa/numa.toml}
LIVE_STATE=${LIVE_STATE:-/etc/numa/state}
WORK=${WORK:-${TMPDIR:-/tmp}/numa-bench}
RD=${RD:-/tmp/numa-bench}
NUMA_HOME=${NUMA_HOME:-/root}

die() { echo "bench: $*" >&2; exit 1; }
log() { echo "bench: $*" >&2; }

[ "$#" -eq 2 ] || die "need exactly two LABEL=BINARY arguments"
label_a=${1%%=*}; bin_a=${1#*=}
label_b=${2%%=*}; bin_b=${2#*=}
[ "$label_a" != "$label_b" ] || die "labels must differ"
[ -x "$bin_a" ] && [ -x "$bin_b" ] || die "binaries must exist and be executable"
[ "$MISS_PER_S" -lt "$RATE" ] || die "MISS_PER_S must be below RATE"
for t in dnsperf dnsmasq curl awk; do
    command -v "$t" >/dev/null 2>&1 || die "missing $t"
done
if [ -n "$LOCAL" ]; then
    ROUTER_IP=127.0.0.1
    PC_IP=127.0.0.1
    RD=$WORK/rt
else
    [ -n "$ROUTER" ] || die "set ROUTER=root@<router v4> (or LOCAL=1)"
    [ -n "$PC_IP" ] || PC_IP=$(ip -4 route get "$ROUTER_IP" | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [ -n "$PC_IP" ] || die "cannot derive PC_IP; set it"
fi

# HIT:BLK are weights of the non-miss traffic; misses are an absolute flow rate
# because every miss costs the router a conntrack entry that lives up to 180 s.
shares=$(awk -v h="$HIT" -v b="$BLK" -v m="$MISS_PER_S" -v r="$RATE" 'BEGIN {
    mp = m * 100 / r; rest = 100 - mp
    printf "%.4f %.4f %.4f\n", rest * h / (h + b), rest * b / (h + b), mp }')
HIT_PCT=${shares%% *}
MISS_PCT=${shares##* }
BLK_PCT=${shares#* }; BLK_PCT=${BLK_PCT%% *}
log "mix: ${HIT_PCT}% hit, ${BLK_PCT}% blocked, ${MISS_PCT}% unique-name miss (${MISS_PER_S} flows/s)"

mkdir -p "$WORK"
SSH_OPTS="-o BatchMode=yes -o ControlMaster=auto -o ControlPath=$WORK/ssh.sock -o ControlPersist=300"
dns_pid=

rsh() {
    if [ -n "$LOCAL" ]; then sh -c "$1"; else
        # shellcheck disable=SC2086,SC2029
        ssh $SSH_OPTS "$ROUTER" "$1"
    fi
}
rt() { # rt <subcommand> [args]: run the router-side helper
    rsh "D=$RD API=$API STATE=$LIVE_STATE NUMA_HOME=$NUMA_HOME NEED_BL=$NEED_BL sh $RD/rt.sh $*"
}

cleanup() {
    rt stop >/dev/null 2>&1 || true
    [ -n "$dns_pid" ] && kill "$dns_pid" 2>/dev/null || true
    # shellcheck disable=SC2086
    [ -n "$LOCAL" ] || ssh $SSH_OPTS -O exit "$ROUTER" >/dev/null 2>&1 || true
}
NEED_BL=1
trap cleanup EXIT INT TERM

start=$(date +%s)
elapsed() { echo $(($(date +%s) - start)); }

# ---- router-side helper ----------------------------------------------------
rsh "mkdir -p $RD && cat > $RD/rt.sh" <<'RT'
set -eu
: "${D:?}" "${API:?}"
http_get() { if command -v wget >/dev/null 2>&1; then wget -qO- "$1"; else curl -fsS "$1"; fi; }
ticks() { sed 's/^.*) //' "/proc/$1/stat" | awk '{print $12 + $13}'; }
cpu() { awk '/^cpu /{print $2+$3+$4+$7+$8+$9, $7+$8, $5+$6}' /proc/stat; }
temp() {
    for z in /sys/class/thermal/thermal_zone*/temp; do
        [ -r "$z" ] && { echo $(($(cat "$z") / 1000)); return; }
    done
    echo NA
}
qstat() {
    s=$(http_get "http://127.0.0.1:$API/stats") || return 1
    q=$(printf '%s' "$s" | sed -n 's/.*"queries":{\([^}]*\)}.*/\1/p')
    for k in total cached blocked upstream errors refused; do
        printf '%s ' "$(printf '%s' "$q" | sed -n "s/.*\"$k\":\([0-9]*\).*/\1/p")"
    done
    printf '%s\n' "$(printf '%s' "$s" | sed -n 's/.*"domains_loaded":\([0-9]*\).*/\1/p')"
}
case "$1" in
pre)
    echo "load: $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "temp_c: $(temp)"
    echo "mem_avail_kb: $(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
    echo "clk_tck: $( (getconf CLK_TCK 2>/dev/null) || echo 100)"
    a=$(cpu); sleep 5; b=$(cpu)
    echo "bg_busy_pct_5s: $(echo "$a $b" | awk '{printf "%.1f", ($4-$1)/(($4-$1)+($6-$3))*100}')"
    ;;
prep) # prep <up_ip> <up_port> <port> <dot_port>
    awk -v port="$4" -v api="$API" -v dd="$D/state" -v ip="$2" -v up="$3" -v dot="$5" -v bl="$D/blocklist.txt" '
    /^\[/ { sec = $0; skip = (sec == "[upstream]" || sec == "[dot]") }
    skip { next }
    inl { if ($0 ~ /\]/) inl = 0; next }
    sec == "[blocking]" && /^[ \t]*lists[ \t]*=/ { print "lists = [\"file://" bl "\"]"; inl = ($0 !~ /\]/); next }
    sec == "[server]" && /^[ \t]*bind_addr[ \t]*=/ { print "bind_addr = \"[::]:" port "\""; next }
    sec == "[server]" && /^[ \t]*api_port[ \t]*=/ { print "api_port = " api; next }
    sec == "[server]" && /^[ \t]*api_bind_addr[ \t]*=/ { print "api_bind_addr = \"127.0.0.1\""; next }
    sec == "[server]" && /^[ \t]*data_dir[ \t]*=/ { print "data_dir = \"" dd "\""; next }
    sec == "[blocking]" && /^[ \t]*refresh_hours[ \t]*=/ { print "refresh_hours = 720"; next }
    { print }
    END { printf "\n[upstream]\nmode = \"forward\"\naddress = \"%s:%s\"\n\n[dot]\nenabled = true\nport = %s\nbind_addr = \"0.0.0.0\"\n", ip, up, dot }
    ' "${CONF:?}" > "$D/numa.toml"
    ;;
start) # start <label>
    cp "$D/bin-$2" "$D/numa"
    rm -rf "$D/state"; mkdir -p "$D/state"
    [ -d "${STATE:-}" ] && cp -a "$STATE/." "$D/state/"
    HOME="$NUMA_HOME" "$D/numa" run "$D/numa.toml" > "$D/log" 2>&1 < /dev/null &
    echo $! > "$D/pid"
    cat "$D/pid"
    ;;
settle) # settle <pid> <max_s>: idle CPU for 3 consecutive seconds and blocklist loaded
    pid=$2; i=0; ok=0; prev=$(ticks "$pid")
    while [ "$i" -lt "$3" ]; do
        sleep 1; i=$((i + 1))
        kill -0 "$pid" 2> /dev/null || { echo dead; exit 1; }
        cur=$(ticks "$pid")
        s=$(qstat 2> /dev/null) || s=''
        dl=$(echo "$s" | awk '{print $7}')
        if [ -n "$dl" ] && [ $((cur - prev)) -le 1 ] && { [ "$NEED_BL" = 0 ] || [ "$dl" -gt 1000 ]; }; then
            ok=$((ok + 1))
        else
            ok=0
        fi
        prev=$cur
        [ "$ok" -ge 3 ] && { echo "$i"; exit 0; }
    done
    echo timeout
    exit 1
    ;;
ct) # conntrack count and max
    echo "$(cat /proc/sys/net/netfilter/nf_conntrack_count) $(cat /proc/sys/net/netfilter/nf_conntrack_max)"
    ;;
snap) # snap <pid>
    echo "$(ticks "$2") $(cpu) $(qstat) $(temp)"
    ;;
mem) # mem <pid>: VmSize VmHWM VmRSS in kB
    awk '/^VmSize:/{a=$2} /^VmHWM:/{b=$2} /^VmRSS:/{c=$2} END{print a, b, c}' "/proc/$2/status"
    ;;
stop)
    [ -f "$D/pid" ] || exit 0
    p=$(cat "$D/pid"); rm -f "$D/pid"
    kill "$p" 2> /dev/null || exit 0
    i=0
    while kill -0 "$p" 2> /dev/null && [ "$i" -lt 5 ]; do sleep 1; i=$((i + 1)); done
    kill -9 "$p" 2> /dev/null || true
    ;;
esac
RT

# ---- workload (same files for every run and both variants) -------------------
gen() { # gen <seed> <lines> <hit%> <blk%> <miss-prefix>
    awk -v seed="$1" -v n="$2" -v hit="$3" -v blk="$4" -v hot="$HOT" -v pfx="$5" -v blf="$WORK/blocklist.txt" '
    BEGIN {
        srand(seed); nb = 0
        while ((getline l < blf) > 0) if (l !~ /^#/ && l != "") bl[nb++] = l
        m = 0
        for (i = 0; i < n; i++) {
            r = rand() * 100
            t = (rand() < 0.55) ? "A" : "AAAA"
            if (r < hit) { u = rand(); print "h" int(hot * u * u * u) + 1 ".bench.test " t }
            else if (r < hit + blk) print bl[int(rand() * nb)] " " t
            else { m++; print pfx m ".bench.test A" }
        }
    }'
}

if [ -n "$BLOCKLIST_FILE" ]; then cp "$BLOCKLIST_FILE" "$WORK/blocklist.txt"
elif [ ! -s "$WORK/blocklist.txt" ]; then curl -fsSL "$BLOCKLIST_URL" -o "$WORK/blocklist.txt"; fi
[ "$(wc -l < "$WORK/blocklist.txt")" -gt 1000 ] || die "blocklist has fewer than 1000 lines"
gen 1 $((RATE * P1 * 13 / 10)) "$HIT_PCT" "$BLK_PCT" m1- > "$WORK/mix.txt"
gen 2 400000 100 0 x > "$WORK/hot.txt"
awk -v hot="$HOT" 'BEGIN { for (i = 1; i <= hot; i++) { print "h" i ".bench.test A"; print "h" i ".bench.test AAAA" } }' > "$WORK/warm.txt"
printf 'h1.bench.test A\n' > "$WORK/probe.txt"

# ---- fake upstream: answers every *.bench.test instantly, TTL 1 h ------------
dnsmasq -k --user="$(id -un)" --no-resolv --no-hosts --port="$UP_PORT" \
    --listen-address="$PC_IP" --bind-interfaces \
    --address=/bench.test/192.0.2.1 --address=/bench.test/2001:db8::1 \
    --local-ttl=3600 --cache-size=0 --pid-file= > "$WORK/dnsmasq.log" 2>&1 &
dns_pid=$!
sleep 1
dnsperf -s "$PC_IP" -p "$UP_PORT" -d "$WORK/probe.txt" -n 1 -c 1 > "$WORK/probe.out" 2>&1 || true
grep -q 'NOERROR 1 ' "$WORK/probe.out" || die "fake upstream on $PC_IP:$UP_PORT does not answer"

# ---- router setup ------------------------------------------------------------
put() { rsh "cat > $RD/bin-$2 && chmod 0755 $RD/bin-$2" < "$1"; }
put "$bin_a" "$label_a"
put "$bin_b" "$label_b"
rsh "cat > $RD/blocklist.txt" < "$WORK/blocklist.txt"
rsh "CONF=$LIVE_CONF D=$RD API=$API sh $RD/rt.sh prep $PC_IP $UP_PORT $PORT $DOT_PORT"
log "router preflight:"
rt pre | sed 's/^/  /' >&2
ct_check() { # ct_check <max_pct>: print "count max", fail when above the limit
    _ct=$(rt ct)
    echo "$_ct" | awk -v lim="$1" '{ exit ($1 * 100 / $2 > lim) }' && { echo "$_ct"; return 0; }
    echo "$_ct"; return 1
}
_c=$(ct_check "$CT_START_MAX_PCT") || die "router conntrack already at $_c (count max) > ${CT_START_MAX_PCT}%: refusing to start"
log "conntrack at start: $_c (count max)"

# ---- one run -----------------------------------------------------------------
CSV=$WORK/results.csv
MEM=$WORK/mem.csv
echo "run,label,phase,sent,comp,lost,noerror,qps,lat_avg_ms,lat_max_ms,proc_ms_q,sys_ms_q,irq_ms_q,cached_pct,blocked_pct,miss_pct,errs,temp0,temp1,valid" > "$CSV"
echo "run,label,vmsize_kb,hwm_kb,rss_kb,settle_s,ct_before,ct_after_mix,ct_max" > "$MEM"

record() { # record <run> <label> <phase> <target_qps> <s0> <s1>; dnsperf output on stdin
    awk -v run="$1" -v label="$2" -v phase="$3" -v target="$4" -v s0="$5" -v s1="$6" \
        -v hit="$HIT_PCT" -v blk="$BLK_PCT" '
    /Queries sent:/ { sent = $3 }
    /Queries completed:/ && !c { comp = $3; c = 1 }
    /Queries lost:/ { lost = $3 }
    /Response codes:/ { for (i = 1; i <= NF; i++) if ($i == "NOERROR") noerror = $(i + 1) }
    /Queries per second:/ { qps = $4 }
    /Average Latency/ && !l { avg = $4 * 1000; mx = $8; gsub(/\)/, "", mx); mx = mx * 1000; l = 1 }
    END {
        split(s0, a, " "); split(s1, b, " ")
        if (comp == 0) comp = 1
        proc = (b[1] - a[1]) * 10 / comp
        sys = (b[2] - a[2]) * 10 / comp
        irq = (b[3] - a[3]) * 10 / comp
        dq = b[5] - a[5]; if (dq == 0) dq = 1
        cp = (b[6] - a[6]) / dq * 100; bp = (b[7] - a[7]) / dq * 100; mp = (b[8] - a[8]) / dq * 100
        errs = (b[9] - a[9]) + (b[10] - a[10])
        ok = (comp / (sent ? sent : 1) >= 0.995) && (noerror == comp) && (errs == 0)
        if (target > 0 && qps < 0.97 * target) ok = 0
        if (phase == "mix") {
            d1 = cp - hit; d2 = bp - blk; d3 = mp - (100 - hit - blk)
            if (d1 < -2 || d1 > 2 || d2 < -2 || d2 > 2 || d3 < -0.5 || d3 > 0.5) ok = 0
        } else if (cp < 99) ok = 0
        printf "%s,%s,%s,%d,%d,%d,%d,%.0f,%.4f,%.3f,%.4f,%.4f,%.4f,%.1f,%.1f,%.1f,%d,%s,%s,%d\n",
            run, label, phase, sent, comp, lost, noerror, qps, avg, mx, proc, sys, irq, cp, bp, mp, errs, a[12], b[12], ok
    }' >> "$CSV"
}

phase() { # phase <run> <label> <pid> <name> <target_qps> <dnsperf args...>
    _run=$1 _label=$2 _pid=$3 _name=$4 _target=$5; shift 5
    _s0=$(rt snap "$_pid")
    _out=$(dnsperf -s "$ROUTER_IP" "$@" 2>&1) || true
    _s1=$(rt snap "$_pid")
    printf '%s\n' "$_out" | record "$_run" "$_label" "$_name" "$_target" "$_s0" "$_s1"
}

one_run() { # one_run <run> <label>
    _run=$1 _label=$2
    _pid=$(rt start "$_label")
    _settle=$(rt settle "$_pid" 60) || die "run $_run ($_label): numa did not settle ($_settle); see $RD/log on the router"
    _ct0=$(ct_check "$CT_START_MAX_PCT") || die "run $_run: conntrack $_ct0 above ${CT_START_MAX_PCT}% before the run; leftover flows have not expired"
    dnsperf -s "$ROUTER_IP" -p "$PORT" -d "$WORK/warm.txt" -c 1 -Q 2000 -n 1 > "$WORK/warm.out" 2>&1 || true
    grep -q 'Queries lost: *0 ' "$WORK/warm.out" || die "run $_run ($_label): warm-up lost queries; is :$PORT reachable and the upstream up?"
    phase "$_run" "$_label" "$_pid" mix "$RATE" -p "$PORT" -d "$WORK/mix.txt" -c 8 -Q "$RATE" -l "$P1"
    _ct1=$(ct_check "$CT_ABORT_PCT") || die "run $_run: conntrack $_ct1 above ${CT_ABORT_PCT}% after mix; aborting to protect the router"
    phase "$_run" "$_label" "$_pid" sat 0 -p "$PORT" -d "$WORK/hot.txt" -c 8 -l "$P2"
    phase "$_run" "$_label" "$_pid" dot "$DOT_RATE" -m dot -p "$DOT_PORT" -d "$WORK/hot.txt" -c 4 -Q "$DOT_RATE" -l "$P3"
    _ct2=$(rt ct)
    echo "$_run,$_label,$(rt mem "$_pid" | tr ' ' ','),$_settle,${_ct0% *},${_ct1% *},${_ct2% *}" >> "$MEM"
    rt stop
    log "run $_run $_label done at $(elapsed)s"
}

# ---- schedule: ABBA BAAB ABBA ... (cancels linear drift), whole blocks only -------
run=0
block=0
block_start=$(elapsed)
while [ "$block" -lt "$BLOCKS" ]; do
    case $((block % 2)) in 0) order="A B B A" ;; *) order="B A A B" ;; esac
    for x in $order; do
        run=$((run + 1))
        if [ "$x" = A ]; then one_run "$run" "$label_a"; else one_run "$run" "$label_b"; fi
    done
    block=$((block + 1))
    per_block=$((($(elapsed) - block_start) / block))
    if [ $(($(elapsed) + per_block)) -gt "$BUDGET" ] && [ "$block" -lt "$BLOCKS" ]; then
        log "stopping after $block block(s): $(elapsed)s used, next block needs ~${per_block}s, BUDGET=${BUDGET}s"
        break
    fi
done

# ---- summary -----------------------------------------------------------------
awk -F, -v la="$label_a" -v lb="$label_b" '
FNR == 1 { next }
{
    run = $1; lab = $2; ph = $3; valid = $20
    pair = int((run - 1) / 2)
    n_all[ph]++
    if (!valid) { bad[ph]++; next }
    split("qps lat_avg_ms proc_ms_q sys_ms_q irq_ms_q", m, " ")
    col["qps"] = 8; col["lat_avg_ms"] = 9; col["proc_ms_q"] = 11; col["sys_ms_q"] = 12; col["irq_ms_q"] = 13
    for (i = 1; i <= 5; i++) {
        v = $(col[m[i]]); k = ph SUBSEP m[i]
        cnt[k, lab]++; sum[k, lab] += v; sq[k, lab] += v * v
        pv[k, pair, lab] = v; haspair[k, pair] = 1
        if (!(k in seen)) { seen[k] = 1; keys[++nk] = k }
    }
}
END {
    printf "\n%-5s %-11s %12s %12s %7s %7s | paired %s vs %s (mean min max n)\n", "phase", "metric", la, lb, "cv_a", "cv_b", lb, la
    for (j = 1; j <= nk; j++) {
        k = keys[j]; split(k, p, SUBSEP)
        for (w = 1; w <= 2; w++) {
            lab = (w == 1) ? la : lb
            n = cnt[k, lab]
            if (n) { mean[w] = sum[k, lab] / n; var = sq[k, lab] / n - mean[w] ^ 2; cv[w] = (var > 0 && mean[w]) ? sqrt(var) / mean[w] * 100 : 0 } else { mean[w] = 0; cv[w] = 0 }
        }
        np = 0; ds = 0; mn = 1e9; mx = -1e9
        for (pr = 0; pr < 100; pr++) if (haspair[k, pr] && ((k, pr, la) in pv) && ((k, pr, lb) in pv) && pv[k, pr, la] > 0) {
            d = (pv[k, pr, lb] - pv[k, pr, la]) / pv[k, pr, la] * 100
            np++; ds += d; if (d < mn) mn = d; if (d > mx) mx = d
        }
        if (np) printf "%-5s %-11s %12.4f %12.4f %6.1f%% %6.1f%% | %+6.1f%% %+6.1f%% %+6.1f%% %d\n", p[1], p[2], mean[1], mean[2], cv[1], cv[2], ds / np, mn, mx, np
        else printf "%-5s %-11s %12.4f %12.4f %6.1f%% %6.1f%% | no complete pair\n", p[1], p[2], mean[1], mean[2], cv[1], cv[2]
    }
    for (ph in n_all) if (bad[ph]) printf "\nWARNING: %d of %d %s rows invalid (saturated client, loss, wrong mix or errors); see results.csv\n", bad[ph], n_all[ph], ph
}' "$CSV"

awk -F, 'NR > 1 { n[$2]++; vs[$2] += $3; hw[$2] += $4; rs[$2] += $5; st[$2] += $6; if ($8 > cm) cm = $8 }
END { print ""; for (l in n) printf "mem %-12s VmSize %7.0f kB  VmHWM %6.0f kB  VmRSS %6.0f kB  settle %4.1f s (mean of %d)\n", l, vs[l] / n[l], hw[l] / n[l], rs[l] / n[l], st[l] / n[l], n[l]; printf "conntrack peak seen after mix: %d\n", cm }' "$MEM"
log "raw rows: $CSV  ($(elapsed)s total)"
