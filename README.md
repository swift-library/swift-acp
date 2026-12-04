<div align="center">

<p align="center">
  <a href="https://github.com/swift-library/swift-acp"><img src="Documentation/Assets/Logo.svg" width="160" alt="swift-acp logo"></a>
</p>

<h1 align="center">swift-acp</h1>

<p align="center">
  Build Agent Client Protocol clients and agents in Swift with typed v1 JSON-RPC and stdio transports.
</p>

<p align="center">
  <a href="https://github.com/swift-library/swift-acp/actions/workflows/ci.yml"><img src="https://github.com/swift-library/swift-acp/actions/workflows/ci.yml/badge.svg?branch=master" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-6.3%2B-F05138?style=flat" alt="Swift 6.3+">
  <img src="https://img.shields.io/badge/platforms-iOS%2018%2B%20%7C%20macOS%2015%2B%20%7C%20Linux-lightgrey?style=flat" alt="Platforms: iOS 18+ | macOS 15+ | Linux">
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-Apache--2.0-blue?style=flat" alt="License: Apache-2.0 WITH Swift-exception"></a>
</p>

<p align="center">
  <a href="#overview">Overview</a> ·
  <a href="#quick-look">Quick look</a> ·
  <a href="#install">Install</a> ·
  <a href="#usage">Usage</a> ·
  <a href="#requirements">Requirements</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="#contributing">Contributing</a> ·
  <a href="#license">License</a>
</p>

</div>

## Overview

Generate stable and experimental Swift wire models from vendored Agent Client Protocol `schema-v1.35.0` snapshots with no third-party runtime dependencies. Import only the layer your app or service needs: JSON-RPC connections, generated protocol types, typed client or agent endpoints, stdio transports, or scripted test peers; see [Architecture](Documentation/Architecture/README.md) for generation, dispatch, and transport ownership.

## Quick look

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

## Install

Add the package and the products you use to `Package.swift`:

```swift
dependencies: [
  .package(
    url: "https://github.com/swift-library/swift-acp.git",
    .upToNextMinor(from: "0.1.1")
  ),
],
targets: [
  .target(
    name: "YourTarget",
    dependencies: [
      .product(name: "ACPClient", package: "swift-acp"),
      .product(name: "ACPStdio", package: "swift-acp"),
    ]
  ),
]
```

| Product | Provides |
| --- | --- |
| `ACPRuntime` | JSON-RPC connections, cancellation, framing, and transport interfaces |
| `ACPProtocol` | Stable and experimental schema types and operation descriptors |
| `ACPClient` | Client negotiation, typed requests, session updates, and callback routing |
| `ACPAgent` | Agent dispatch, session cancellation, and typed client callbacks |
| `ACPStdio` | Subprocess and standard I/O transports on macOS and Linux |
| `ACPTestingSupport` | In-memory peers and wire assertions for tests |

`ACPProtocol`, `ACPClient`, and `ACPAgent` use a SwiftPM build tool plugin
during builds to generate their Swift bindings from the vendored schemas.

> [!NOTE]
> swift-acp is pre-1.0. Minor releases may include source-breaking changes,
> so depend on it with `.upToNextMinor(from:)`.

## Usage

Subscribe to `sessionUpdates()` before sending a session request when you need
updates emitted before its response returns. Use `client.experimental` to send
experimental payloads and configure `schemaSurface: .experimental` when the
experimental schema should decode incoming operations.

Implement `ACPAgentHandler` with `ACPAgentServer` to serve incoming client
operations and issue typed callbacks through `ACPAgentContext`. On macOS and
Linux, launch a child agent over NDJSON pipes with `ACPSubprocessTransport` or
serve over standard I/O with `ACPStandardIOTransport`; use `ACPScriptedPeer`
from `ACPTestingSupport` for deterministic wire-level tests.

## Requirements

- Swift 6.3 or later (Xcode 26.6 or later on Apple platforms)
- iOS 18+, macOS 15+, or Linux (Swift 6.3); stdio APIs in `ACPStdio` compile
  on macOS and Linux
- No third-party runtime package dependencies (`swift-docc-plugin` is used only
  for documentation builds)

## Documentation

- [Documentation index](Documentation/README.md): architecture, verification,
  and vendored schema guides.
- [Architecture](Documentation/Architecture/README.md): generation, dispatch,
  and transport ownership.
- [Release and verification](Documentation/Reference/Release.md): build, test,
  DocC, and schema checks.
- [Vendored schema](Vendor/ACPProtocolSchema/README.md): upstream snapshot lock
  and method adoption table.
- [Changelog](CHANGELOG.md)

Each public library also ships a DocC catalog under
`Sources/<Target>/<Target>.docc`.

## Contributing

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request, and
run the local checks in [Release and verification](Documentation/Reference/Release.md).
[Support](https://github.com/swift-library/.github/blob/master/SUPPORT.md)
covers questions and bug reports. Report vulnerabilities through the private
route in [SECURITY.md](SECURITY.md). Participation follows the
[Code of Conduct](https://github.com/swift-library/.github/blob/master/CODE_OF_CONDUCT.md).

## License

[Apache-2.0 WITH Swift-exception](LICENSE.txt). See [NOTICE](NOTICE) for source
ownership and attribution.

Vendored Agent Client Protocol JSON Schema snapshots under
`Vendor/ACPProtocolSchema/` are licensed under the Apache License 2.0. See
[Vendor/ACPProtocolSchema/LICENSE](Vendor/ACPProtocolSchema/LICENSE).
