# Microservices (`--split`), ServiceAuth & Mesh

## Declaring Services in `.lynx`

Tag server functions with `@service "name"` to group them into deployable services while calling them transparently like local functions:

```elixir
@service "billing"
def charge_invoice(invoice_id :: integer) do
  # Runs locally in monolith mode, or over authenticated RPC in --split mode
  %{"charged" => invoice_id}
end
```

Inspect your service graph with `./bin/lynx split:plan`.

## Cryptographic ServiceAuth (H-21)

Inter-service RPC calls are signed and verified via `Lyn.Service.ServiceAuth`:

- **HMAC-SHA256** (`INTERNAL_SERVICE_KEY`, ≥ 32 bytes in production) OR **Ed25519 asymmetric keypairs** (`LYN_SERVICE_SIGNING_KEY` + `LYN_SERVICE_PUBLIC_KEYS`, generated via `./bin/lynx service:keygen`).
- When Ed25519 public keys are configured, HMAC tokens are strictly rejected.
- Every token binds `typ: "service"`, `aud` (target service), `svc` (caller), `bh` (SHA-256 of request body), `jti` (unique nonce), and `exp` (60s TTL).
- Single-use replay protection rejects duplicate `jti` values automatically; `Lyn.Service.Mesh` issues a fresh token on every round-robin failover retry.
