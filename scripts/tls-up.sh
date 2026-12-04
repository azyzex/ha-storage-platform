#!/usr/bin/env bash
# Slice 10: HTTPS on the entry point (Traefik, localhost:8443) + the post-quantum probe.
# Needs cluster-up.sh (k3s v1.36+ for Traefik 3.7) and observability-up.sh (for the ServiceMonitor / alert CRDs).
source "$(dirname "$0")/lib.sh"
CERTS="$REPO_ROOT/.tls"     # git-ignored: private keys never enter the repository
mkdir -p "$CERTS"

if [ ! -s "$CERTS/ca.key" ]; then
  log "Creating the lab CA (ECDSA P-256)"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 \
    -keyout "$CERTS/ca.key" -out "$CERTS/ca.crt" -subj "/CN=HA Storage lab CA" 2>/dev/null
fi
if [ ! -s "$CERTS/tls.key" ]; then
  log "Issuing the entry-point certificate (localhost, ha.local, 127.0.0.1)"
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$CERTS/tls.key" -out "$CERTS/tls.csr" -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost,DNS:ha.local,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n' > "$CERTS/ext.cnf"
  openssl x509 -req -in "$CERTS/tls.csr" -CA "$CERTS/ca.crt" -CAkey "$CERTS/ca.key" -CAcreateserial \
    -days 397 -extfile "$CERTS/ext.cnf" -out "$CERTS/tls.crt" 2>/dev/null
fi
chmod 600 "$CERTS"/*.key

log "Loading the certificate and the HTTPS routes"
kubectl -n ha create secret tls ha-tls --cert="$CERTS/tls.crt" --key="$CERTS/tls.key" --dry-run=client -o yaml \
  | kubectl apply -f - >/dev/null
kubectl apply -f "$REPO_ROOT/tls/ingress-tls.yaml"
kubectl delete -f "$REPO_ROOT/tls/classic-only-tlsoption.yaml" --ignore-not-found >/dev/null   # never left behind

https_ok() { curl -fsS --cacert "$CERTS/ca.crt" https://localhost:8443/api/readyz | jq -e '.status == "ready"' >/dev/null 2>&1; }
retry 40 3 https_ok || {
  curl -svk https://localhost:8443/api/readyz 2>&1 | tail -20
  kubectl -n kube-system logs deploy/traefik --tail=40; fail "API not reachable over HTTPS on :8443"; }
ok "HTTPS works: https://localhost:8443 (certificate verified against the lab CA $CERTS/ca.crt)"

log "Building and deploying the post-quantum TLS probe"
docker build -q -t ha-storage/pq-probe:local "$REPO_ROOT/tls/pq-probe" >/dev/null
k3d image import ha-storage/pq-probe:local -c ha
kubectl apply -f "$REPO_ROOT/tls/pq-probe.yaml"
kubectl -n monitoring rollout status deployment/pq-probe --timeout=120s
ok "probe running: tls_kex_post_quantum / PostQuantumDowngrade in Prometheus"
