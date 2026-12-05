#!/usr/bin/env bash
# Slice 10 test: the entry point negotiates hybrid post-quantum key exchange (X25519MLKEM768), classical clients
# still connect, the cost is measured (wire size, handshake time, extra round trip), and a downgrade fires an alert.
# Needs tls-up.sh first. Writes the capture, the k6 summaries and results.md to pq-results/ (CI artifact).
source "$(dirname "$0")/lib.sh"
TOOLS=ha-storage/tls-tools:local
K6_IMAGE=grafana/k6:1.8.3
CERTS="$REPO_ROOT/.tls"
CLASSIC="$REPO_ROOT/tls/classic-only-tlsoption.yaml"
OUT="$REPO_ROOT/pq-results"
SUMMARY=${GITHUB_STEP_SUMMARY:-/dev/null}
rm -rf "$OUT"; mkdir -p "$OUT"; chmod 777 "$OUT"
results=(); perf=()
note() { results+=("| $1 | $2 |"); ok "$1: $2"; }
PF=""
cleanup() {
  kubectl delete -f "$CLASSIC" --ignore-not-found >/dev/null 2>&1 || true
  docker run --rm --network host --cap-add NET_ADMIN "$TOOLS" tc qdisc del dev lo root >/dev/null 2>&1 || true
  docker rm -f pqcap >/dev/null 2>&1 || true
  [ -n "$PF" ] && kill "$PF" 2>/dev/null || true
}
trap cleanup EXIT

log "Building the test tools image (OpenSSL 3.5, curl, tcpdump, tshark, tc)"
docker build -q -t "$TOOLS" "$REPO_ROOT/tls/tools" >/dev/null
docker run --rm "$TOOLS" openssl version

# Tools run on the host network: localhost:8443 is the k3d load balancer in front of Traefik.
tools() { docker run --rm --network host --cap-add NET_ADMIN --cap-add NET_RAW -v "$CERTS:/tls:ro" -v "$OUT:/out" "$TOOLS" "$@"; }
# One handshake, certificate verified against the lab CA; extra s_client arguments in "$@".
# Up to 3 attempts: rare connection resets on the k3d load-balancer path were seen (even on HTTP-quiet runs).
# Every failed attempt is logged with OpenSSL's output and counted in the results, so retries are never hidden.
handshake1() { tools sh -c 'timeout 10 openssl s_client -brief -connect localhost:8443 -servername localhost -CAfile /tls/ca.crt -verify_return_error "$@" </dev/null 2>&1' _ "$@"; }
handshake() {
  local out i
  for i in 1 2 3; do
    out=$(handshake1 "$@") || true
    if grep -q "Protocol version" <<<"$out"; then echo "$out"; return 0; fi
    { echo "=== $(date -u +%T) attempt $i, args: $*"; echo "$out"; } >> "$OUT/handshake-failures.log"
    sleep 2
  done
  echo "$out"
}
group_of() { sed -n -e 's/.*Negotiated TLS1.3 group: *\([A-Za-z0-9]*\).*/\1/p' -e 's/.*Peer Temp Key: *\([A-Za-z0-9]*\).*/\1/p' | head -1; }
wait_group() { for _ in $(seq 1 40); do [ "$(handshake | group_of)" = "$1" ] && return 0; sleep 2; done; return 1; }
server_classic() { kubectl apply -f "$CLASSIC" >/dev/null; wait_group X25519 || fail "Traefik did not apply the classic-only TLSOption"; sleep 5; }
server_default() { kubectl delete -f "$CLASSIC" --ignore-not-found >/dev/null; wait_group X25519MLKEM768 || fail "Traefik did not return to its post-quantum defaults"; sleep 5; }
gname() { sed -e 's/\b4588\b/X25519MLKEM768/g' -e 's/\b4587\b/SecP256r1MLKEM768/g' -e 's/\b4589\b/SecP384r1MLKEM1024/g' \
              -e 's/\b29\b/X25519/g' -e 's/\b23\b/P-256/g' -e 's/\b24\b/P-384/g' -e 's/,/ + /g'; }
# Key-share groups in the first ClientHello of a capture.
offered() { tools tshark -r "/out/$1" -d tcp.port==8443,tls -Y "tls.handshake.type == 1" -T fields \
              -e tls.handshake.extensions_key_share_group 2>/dev/null | head -1 | gname; }

log "1. Gate: a modern client gets hybrid post-quantum key exchange"
server_default
out=$(handshake)
echo "$out" | grep -E "Protocol version|group|Temp Key|ignature type|Verification" || true
proto=$(sed -n 's/.*Protocol version: *\(TLSv[0-9.]*\).*/\1/p' <<<"$out" | head -1)
g=$(group_of <<<"$out")
[ "$proto" = TLSv1.3 ] && [ "$g" = X25519MLKEM768 ] || fail "expected TLSv1.3 + X25519MLKEM768, got '$proto' + '$g'"
grep -q "Verification: OK" <<<"$out" || fail "certificate did not verify against the lab CA"
sig=$(sed -n 's/.*[Ss]ignature type: *\([A-Za-z0-9_]*\).*/\1/p' <<<"$out" | head -1)
note "Modern client (OpenSSL 3.5 defaults)" "TLS 1.3 + **X25519MLKEM768** (hybrid post-quantum); certificate verified, signature ${sig:-?} (classical)"

log "2. Fallback: classical-only clients still connect"
g=$(handshake -groups X25519 | group_of)
[ "$g" = X25519 ] || fail "X25519-only client failed (got '$g')"
handshake -groups P-256 | grep -q "Protocol version" || fail "P-256-only client failed"
note "Classical-only clients" "X25519-only and P-256-only clients still connect: nobody is locked out"

log "3. On the wire: ClientHello size, hybrid vs classical"
tools sh -c '
  tcpdump -i lo -U -s 0 -w /out/handshakes.pcap "tcp port 8443" 2>/dev/null & P=$!
  sleep 2
  openssl s_client -connect localhost:8443 -servername localhost </dev/null >/dev/null 2>&1
  sleep 1
  openssl s_client -connect localhost:8443 -servername localhost -groups X25519 </dev/null >/dev/null 2>&1
  sleep 2; kill $P; wait $P 2>/dev/null; true'
tools tshark -r /out/handshakes.pcap -d tcp.port==8443,tls -Y "tls.handshake.type == 1" -T fields -E separator='|' \
  -e tcp.stream -e tls.handshake.length -e tls.handshake.extensions_key_share_group \
  -e tls.handshake.extensions_key_share_key_exchange_length 2>/dev/null | awk -F'|' '!seen[$1]++' > "$OUT/clienthello.txt"
cat "$OUT/clienthello.txt"
[ "$(wc -l < "$OUT/clienthello.txt")" -ge 2 ] || fail "capture did not contain both ClientHellos"
IFS='|' read -r _ h_len h_groups h_shares < <(sed -n 1p "$OUT/clienthello.txt")
IFS='|' read -r _ c_len c_groups c_shares < <(sed -n 2p "$OUT/clienthello.txt")
note "ClientHello, hybrid" "$h_len bytes; key shares $(gname <<<"$h_groups") = $h_shares bytes"
note "ClientHello, classical" "$c_len bytes; key share $(gname <<<"$c_groups") = $c_shares bytes"
if [ $((h_len + 9)) -gt 1460 ]; then   # +4 handshake header +5 record header; MSS 1460 on a 1500-byte MTU link
  note "Segments (computed)" "the hybrid ClientHello no longer fits one TCP segment on a 1500-byte MTU link (MSS 1460): 2 segments vs 1"
fi

# k6 run: $1 name, $2 GODEBUG value. Prints "med p95 req/s failed%".
k6run() {
  docker run --rm --network host -e GODEBUG="$2" -e RUN="$1" -v "$REPO_ROOT/loadtest:/scripts:ro" -v "$OUT:/out" \
    "$K6_IMAGE" run --quiet /scripts/tls-handshake.js >/dev/null || fail "k6 run $1 failed"
  jq -r '.metrics | [ (.http_req_tls_handshaking.values.med*100|round/100), (.http_req_tls_handshaking.values["p(95)"]*100|round/100),
         .http_reqs.values.count, (.http_req_failed.values.rate*10000|round/100) ] | @tsv' "$OUT/$1.json"
}
# Capture the first ClientHellos k6 sends during a run (BPF: TLS record type 22, handshake type 1).
cap_start() { docker run -d --name pqcap --network host --cap-add NET_RAW -v "$OUT:/out" "$TOOLS" \
  tcpdump -i lo -U -s 0 -c 3 -w "/out/$1.pcap" 'tcp dst port 8443 and tcp[((tcp[12:1] & 0xf0) >> 2):1] = 0x16 and tcp[((tcp[12:1] & 0xf0) >> 2)+5:1] = 0x01' >/dev/null; sleep 2; }
cap_stop() { sleep 1; docker rm -f pqcap >/dev/null 2>&1 || true; }
perfrow() { read -r med p95 rps failed <<<"$4"; perf+=("| $1 | $2 | $3 | $med ms | $p95 ms | $rps | $failed % |"); }

# Handshake time over new connections with curl: median of (appconnect - connect) over 15 handshakes.
hs_ms() { tools sh -c 'for i in $(seq 1 15); do curl -s -o /dev/null --cacert /tls/ca.crt "$@" -w "%{time_connect} %{time_appconnect}\n" https://localhost:8443/api/healthz; done' _ "$@" \
  | awk '{printf "%.1f\n", ($2-$1)*1000}' | sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
server_hellos() { tools sh -c 'timeout 10 openssl s_client -msg -connect localhost:8443 -servername localhost "$@" </dev/null 2>&1' _ "$@" | grep -c "Handshake.*ServerHello" || true; }
NETEM=0
netem_on() { sudo -n modprobe sch_netem 2>/dev/null || true
  if tools tc qdisc add dev lo root netem delay 25ms 2>/dev/null; then NETEM=1; else NETEM=0; fi; }
netem_off() { tools tc qdisc del dev lo root >/dev/null 2>&1 || true; }
lat=()

log "4. k6: handshake cost, Traefik defaults (post-quantum on)"
cap_start k6-default-client; r=$(k6run A ""); cap_stop
cap_start k6-classic-client; r2=$(k6run B "tlsmlkem=0"); cap_stop
note "k6 client offers (Go default)" "$(offered k6-default-client.pcap)"
note "k6 client offers (GODEBUG=tlsmlkem=0)" "$(offered k6-classic-client.pcap)"
perfrow "Traefik defaults" "k6 default (hybrid)" "X25519MLKEM768" "$r"
perfrow "Traefik defaults" "k6 tlsmlkem=0" "X25519" "$r2"

log "5. Handshake time with 50 ms RTT (netem on loopback)"
netem_on
if [ "$NETEM" = 1 ]; then
  lat+=("| Traefik defaults | OpenSSL 3.5 defaults (hybrid + X25519 shares) | X25519MLKEM768 | $(hs_ms) ms |")
  lat+=("| Traefik defaults | X25519 only | X25519 | $(hs_ms --curves X25519) ms |")
fi
netem_off

log "6. Same measurements with the classic-only TLSOption (the downgrade)"
server_classic
r3=$(k6run C ""); r4=$(k6run D "tlsmlkem=0")
perfrow "classic-only TLSOption" "k6 default (hybrid)" "X25519" "$r3"
perfrow "classic-only TLSOption" "k6 tlsmlkem=0" "X25519" "$r4"
hrr=$(server_hellos -groups X25519MLKEM768:X25519)
if [ "$hrr" -ge 2 ]; then
  note "HelloRetryRequest" "a client sending only the hybrid key share to a classic-only server gets a HelloRetryRequest (2 ServerHello messages): one extra round trip"
else
  note "HelloRetryRequest" "not triggered ($hrr ServerHello): the client sent a usable classical key share"
fi
netem_on
if [ "$NETEM" = 1 ]; then
  lat+=("| classic-only TLSOption | OpenSSL 3.5 defaults (hybrid + X25519 shares) | X25519 | $(hs_ms) ms |")
  lat+=("| classic-only TLSOption | hybrid key share only (X25519MLKEM768:X25519) | X25519 after HRR | $(hs_ms --curves X25519MLKEM768:X25519) ms |")
else
  note "Latency with netem" "skipped: the runner kernel has no sch_netem"
fi
netem_off
traefik_warn=$(kubectl -n kube-system logs deploy/traefik --since=5m 2>/dev/null | grep -i -m1 -E "post-quantum|curvePreferences|curve" | cut -c1-200 || true)
[ -n "$traefik_warn" ] && note "Traefik's own warning" "\`$traefik_warn\`"
server_default

log "7. Monitoring: the probe metric and the downgrade alert"
kubectl -n monitoring port-forward svc/kps-prometheus 9090:9090 >/dev/null 2>&1 & PF=$!
retry 30 1 curl -fsS http://localhost:9090/-/ready >/dev/null || fail "Prometheus not ready"
q() { curl -fsG http://localhost:9090/api/v1/query --data-urlencode "query=$1" | jq -r '.data.result[0].value[1] // "0"'; }
alert_count() { q 'count(ALERTS{alertname="PostQuantumDowngrade",alertstate="firing"}) or vector(0)'; }
export -f q alert_count
retry 40 5 bash -c '[ "$(q "max(tls_kex_post_quantum)")" = "1" ]' || fail "tls_kex_post_quantum is not 1 in Prometheus"
note "Probe" "Prometheus scrapes tls_kex_post_quantum = 1 from the in-cluster probe"
retry 30 3 bash -c '[ "$(alert_count)" = "0" ]' || fail "PostQuantumDowngrade already firing before the downgrade"
t0=$(date +%s); server_classic
retry 60 3 bash -c '[ "$(alert_count)" != "0" ]' || fail "PostQuantumDowngrade did not fire"
note "Downgrade detected" "PostQuantumDowngrade firing $(( $(date +%s) - t0 )) s after the classic-only TLSOption was applied (probe every 15 s, for: 30s)"
server_default
retry 60 3 bash -c '[ "$(alert_count)" = "0" ]' || fail "PostQuantumDowngrade did not resolve"
note "Recovery" "defaults restored, alert resolved"

fails=$(grep -c '^=== ' "$OUT/handshake-failures.log" 2>/dev/null || true)
note "Single-handshake retries" "${fails:-0} failed attempt(s) retried over the whole test (OpenSSL output in handshake-failures.log)"

{
  echo "## Slice 10: post-quantum TLS on the entry point"
  echo "| Check | Result |"; echo "|---|---|"; printf '%s\n' "${results[@]}"
  echo; echo "### k6: 100 new TLS connections per second for 20 s (no delay added)"
  echo "| Server | Client | Group | TLS handshake median | p95 | requests | failed |"
  echo "|---|---|---|---|---|---|---|"; printf '%s\n' "${perf[@]}"
  if [ ${#lat[@]} -gt 0 ]; then
    echo; echo "### Handshake time with 50 ms RTT added (curl, median of 15 new connections)"
    echo "| Server | Client key shares | Result | Handshake |"; echo "|---|---|---|---|"; printf '%s\n' "${lat[@]}"
  fi
} | tee "$OUT/results.md" >> "$SUMMARY"
cat "$OUT/results.md"
log "POST-QUANTUM TLS TEST PASSED"
