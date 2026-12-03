# swift-acp

Swift SDK for the Agent Client Protocol (ACP). Use it to implement an ACP
client or agent and exchange JSON-RPC messages over a message transport. It
provides stable and experimental Swift types generated from the vendored
`schema-v1.35.0` snapshots.

| Product | Provides |
| --- | --- |
| `ACPRuntime` | JSON-RPC, cancellation, framing, and transport interfaces |
| `ACPProtocol` | Stable and experimental schema types and operation descriptors |
| `ACPClient` | Client negotiation, typed requests, session updates, and callback routing |
| `ACPAgent` | Agent dispatch, session cancellation, and typed client callbacks |
| `ACPStdio` | Subprocess and standard I/O transports on macOS and Linux |
| `ACPTestingSupport` | In-memory peers and wire assertions for tests |

The package uses Swift tools 6.3 and declares macOS 15 and iOS 18 minimums.
The stdio APIs are compiled on macOS and Linux.

```swift
import ACPClient
import ACPProtocol
import ACPRuntime

func connect(_ transport: any ACPMessageTransport) async throws -> ACPClientConnection {
  let client = ACPClientConnection(transport: transport)
  _ = try await client.initialize(Stable.InitializeRequest(protocolVersion: .v1))
  return client
}
```

Subscribe to `sessionUpdates()` before sending a session request when you
need updates emitted before its response. Use `client.experimental` to send
experimental payloads and configure `schemaSurface: .experimental` when the
experimental schema should decode incoming operations.

See the [documentation index](Documentation/README.md) for architecture,
verification, and release procedures.
