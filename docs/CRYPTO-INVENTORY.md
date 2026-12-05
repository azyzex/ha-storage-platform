# Crypto inventory

Every network link and stored secret in the platform, what protects it today, and whether that protection
survives a future quantum computer. Making this list is the first step NIST (IR 8547) and the NSA ask for before
any post-quantum migration: you cannot migrate what you have not found.

**Why key exchange first.** Traffic recorded today can be decrypted later, once a large enough quantum computer
exists ("harvest now, decrypt later"). Key exchange (ECDH, RSA) is what that attack breaks, so it is the urgent
part, and TLS already has a deployed fix: the hybrid X25519MLKEM768 (classical X25519 + ML-KEM-768, FIPS 203).
Signatures and certificates matter only at connection time, so a future quantum computer cannot forge them
retroactively; post-quantum certificates (ML-DSA) are not yet supported by browsers and public CAs.

Symmetric crypto (AES-256, ChaCha20) and hashes (SHA-256) are not broken by quantum computers; Grover's algorithm
at most halves their effective strength, so AES-256 keeps a ~128-bit margin.

| Link / data | Protection today | Key exchange | Authentication | Post-quantum? | Status |
|---|---|---|---|---|---|
| Client → Traefik, HTTPS `:8443` | TLS 1.3 | **X25519MLKEM768** for capable clients, X25519 / P-256 fallback | ECDSA P-256 certificate (lab CA) | **Yes (key exchange)** | Slice 10, gated in CI, alert on downgrade |
| Client → Traefik, HTTP `:8080` | none | none | none | No | Lab only, kept so the earlier slices' tests run unchanged; a production setup redirects to HTTPS |
| Traefik → API / frontend pods | plain HTTP inside the cluster | none | NetworkPolicy (only Traefik may connect) | No | Would need a service mesh (mTLS) |
| API → PostgreSQL 16 | plain TCP inside the cluster | none | password + NetworkPolicy (only API and backup pods) | No | PostgreSQL 18 `ssl_groups = 'X25519MLKEM768:X25519'` would make it hybrid |
| GlusterFS node ↔ node, client ↔ bricks | plain TCP on the storage network | none | none | No | GlusterFS supports TLS (OpenSSL); not enabled in the lab |
| Backups: restic repository on Garage S3 | restic encrypts and authenticates every blob client-side | n/a | AES-256-CTR + Poly1305-AES, key from scrypt | **Yes** (symmetric) | Safe even if the storage or the network is read |
| restic → Garage S3 API (in cluster) | plain HTTP | none | S3 access key | Data already encrypted | Transport not protected; content is |
| Kubernetes API (kubectl, kubelets) | TLS (k3s-generated ECDSA certificates) | Go TLS defaults | ECDSA certificates | Not measured | Kubernetes 1.36 is built with a Go release that offers X25519MLKEM768 by default; to verify with a capture |
| Kubernetes Secrets at rest | stored unencrypted in the k3s datastore (k3s default) | n/a | n/a | No | `k3s --secrets-encryption` (AES) would fix it |
| Argo CD → GitHub (HTTPS) | TLS 1.3 | X25519 (github.com negotiated classical X25519 on 4 Dec 2026) | ECDSA | No, server side | Depends on GitHub |
| Ansible → storage nodes | `docker exec` (no network) in the lab | n/a | n/a | n/a | On real servers over SSH: OpenSSH 10 uses `mlkem768x25519-sha256` by default |

## Measured on the entry point (CI, `scripts/pq-tls-test.sh`)

| | Hybrid (X25519MLKEM768) | Classical (X25519) |
|---|---|---|
| ClientHello size | **1,533 bytes** (key shares 1,216 + 32 bytes) | **299 bytes** (key share 32 bytes) |
| TCP segments on a 1500-byte MTU link | 2 (computed: larger than the 1460-byte MSS) | 1 |
| Handshake time, 50 ms RTT added (curl, median) | 52.8 ms | 52.5 ms |
| Handshake time, no delay (k6, 2,000 new connections, median / p95) | 0.91 / 1.39 ms | 0.78 / 1.09 ms |

- **The cost is CPU, and it is small:** about **0.13 ms more per handshake** (0.91 vs 0.78 ms median) for the
  ML-KEM computation. Over a real network that disappears in the round trip: 52.8 vs 52.5 ms with a 50 ms RTT.
- **The real risk is a HelloRetryRequest:** a client that sends only the hybrid key share to a server that
  doesn't support it gets a HelloRetryRequest and pays a full extra round trip (**103.3 ms vs 52.7 ms** with a
  50 ms RTT). That is why browsers and OpenSSL 3.5 send two key shares (hybrid + X25519).
- **The bigger ClientHello** (5× larger, 2 TCP segments) is what breaks badly written middleboxes that expect the
  whole ClientHello in one packet. The test's classical-only clients prove the fallback path still works.

## What a real migration would do next, in order
1. Redirect HTTP to HTTPS and drop `:8080`.
2. PostgreSQL 18 with `ssl=on` and `ssl_groups` including X25519MLKEM768 (API → database).
3. TLS on GlusterFS (management and I/O).
4. mTLS between pods (service mesh) and encryption of Secrets at rest.
5. ML-DSA certificates once browsers and CAs support them.
