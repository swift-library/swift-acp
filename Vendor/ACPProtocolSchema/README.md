# Vendored ACP Protocol Schema

This directory holds the exact, unmodified upstream JSON Schema and method
metadata snapshots for the Agent Client Protocol (`schema/v1`), locked by
`upstream.lock.json` and SHA-256 manifests.

- `stable/`: `meta.json` and `schema.json`
- `experimental/`: `meta.unstable.json` and `schema.unstable.json`
- `method-adoption.json`: explicit 4-tuple classification (`surface`,
  `receivingSide`, `method`, `kind`) governing generated `ACPProtocol`,
  `ACPClient`, and `ACPAgent` bindings.
- `api-inventory.json`: sorted public API inventory for schema-refresh diffs.

Run `scripts/check-spec` to verify lockfile integrity, SHA-256 digests, and
method adoption coverage. Never hand-edit files under `stable/` or
`experimental/`.
