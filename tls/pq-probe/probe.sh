#!/bin/sh
# Post-quantum TLS probe. Every $INTERVAL seconds: one TLS handshake with the entry point using OpenSSL 3.5
# defaults (offers X25519MLKEM768 and X25519 key shares, like current browsers), then publish what was negotiated
# as Prometheus metrics on :9101/metrics.prom (busybox httpd, text/plain).
set -u
TARGET=${TARGET:-traefik.kube-system.svc.cluster.local:443}
SNI=${SNI:-localhost}
INTERVAL=${INTERVAL:-15}
WWW=/tmp/www
mkdir -p "$WWW"
busybox-extras httpd -f -p 9101 -h "$WWW" -c /etc/httpd.conf &

while true; do
  out=$(timeout 10 openssl s_client -brief -connect "$TARGET" -servername "$SNI" </dev/null 2>&1)
  proto=$(echo "$out" | sed -n 's/.*Protocol version: *\(TLSv[0-9.]*\).*/\1/p' | head -1)
  group=$(echo "$out" | sed -n -e 's/.*Negotiated TLS1.3 group: *\([A-Za-z0-9]*\).*/\1/p' \
                               -e 's/.*Peer Temp Key: *\([A-Za-z0-9]*\).*/\1/p' | head -1)
  ok=0; [ -n "$proto" ] && ok=1
  pq=0; case "$group" in *MLKEM*) pq=1 ;; esac
  cat > "$WWW/metrics.tmp" <<EOF
# HELP tls_probe_success 1 if the last TLS handshake with the entry point succeeded.
# TYPE tls_probe_success gauge
tls_probe_success{endpoint="$TARGET"} $ok
# HELP tls_kex_post_quantum 1 if the negotiated key exchange is a post-quantum hybrid (ML-KEM).
# TYPE tls_kex_post_quantum gauge
tls_kex_post_quantum{endpoint="$TARGET"} $pq
# HELP tls_probe_info Protocol and key-exchange group negotiated by the last handshake.
# TYPE tls_probe_info gauge
tls_probe_info{endpoint="$TARGET",protocol="${proto:-none}",group="${group:-none}"} 1
# HELP tls_probe_last_run_timestamp_seconds Unix time of the last probe.
# TYPE tls_probe_last_run_timestamp_seconds gauge
tls_probe_last_run_timestamp_seconds $(date +%s)
EOF
  mv "$WWW/metrics.tmp" "$WWW/metrics.prom"
  sleep "$INTERVAL"
done
