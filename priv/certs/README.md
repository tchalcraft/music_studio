# Database CA certificates

`supabase-prod-ca-2021.crt` is **Supabase Root 2021 CA**, a public certificate and not a
secret. Supabase's Supavisor pooler (`*.pooler.supabase.com`) presents a chain that ends in
this root, and no OS trust store includes it. `config/runtime.exs` and `config/dev.exs` add it
to the OS store, so the DB connection verifies the server (`verify_peer` plus a hostname
check).

- Source: Supabase dashboard → Database → SSL Configuration (downloaded 2026-12-08).
- SHA-256: `80:70:25:AD:50:D4:ED:21:9D:2C:9C:7D:29:9C:00:4F:82:4E:B0:0C:F7:F6:5A:FE:F6:07:D0:7B:72:E6:CA:FA`.
  It matched the root the pooler served on 2026-12-08.
- Expires 2031-04-26. Rotate it before then. The pooler leaf expires 2030-03-11.
