# Architecture

`ACPRuntime` owns the JSON-RPC connection. The reader dispatches notifications
in wire order. A single FIFO writer serializes outgoing messages, and request
handlers run asynchronously so either peer can issue a nested request.

`ACPProtocol` generates its stable and experimental declarations from the
vendored snapshots. The same generator uses the operation adoption table to
emit typed method surfaces for `ACPClient` and `ACPAgent`. Shared wire types and
opaque identifiers are defined in `ACPRuntime`.

`ACPClient` selects one schema for typed inbound operations. Stable and
experimental outbound methods preserve their respective payload types.
Session update subscriptions are live independently of prompt calls. Permission
decisions queue per session and session cancellation resolves that session's
pending decisions before sending the cancellation notification.

`ACPAgent` selects one inbound schema and records an active prompt before
dispatch. Session cancellation signals that prompt and returns a normal
cancelled prompt response when the handler returns. Agent handlers receive an
`ACPAgentContext` for operations sent back to the client.

`ACPStdio` owns framing and its pipe endpoints. On macOS and Linux it uses
dedicated blocking readers and a serial writer. Subprocess shutdown owns the
process group and reaps the direct child. Stderr draining is independent of the
optional asynchronous observer. `ACPTestingSupport` provides in-memory peers
that exercise the same wire format.
