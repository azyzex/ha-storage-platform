// k6: cost of the TLS handshake on the entry point. Every request opens a NEW connection (noConnectionReuse),
// so each one pays a full TLS 1.3 handshake. scripts/pq-tls-test.sh runs it with the k6 client offering the
// hybrid group (Go default) or classical only (GODEBUG=tlsmlkem=0), against Traefik with and without it.
// The lab certificate comes from a private CA that k6 cannot be given, hence insecureSkipTLSVerify; the
// certificate itself is verified separately by the test with OpenSSL.
import http from "k6/http";
import { check } from "k6";

const BASE = __ENV.BASE_URL || "https://localhost:8443";

// Fixed arrival rate (100 new connections/s) instead of "as fast as possible": we measure handshake latency, not
// throughput. Unthrottled runs (~500 new connections/s, four in a row) once ended in waves of connection resets
// with nothing in Traefik's logs, most likely the k3d load balancer running out of ephemeral ports (TIME_WAIT).
export const options = {
  scenarios: {
    handshakes: { executor: "constant-arrival-rate", rate: 100, timeUnit: "1s", duration: "20s", preAllocatedVUs: 20, maxVUs: 50 },
  },
  noConnectionReuse: true,
  insecureSkipTLSVerify: true,
  summaryTrendStats: ["avg", "med", "p(95)", "max"],
  thresholds: { http_req_failed: ["rate<0.01"] },
};

export default function () {
  const r = http.get(`${BASE}/api/healthz`);
  check(r, { "200": (res) => res.status === 200 });
}

export function handleSummary(data) {
  return { [`/out/${__ENV.RUN || "run"}.json`]: JSON.stringify(data) };
}
