# Changelog

## Unreleased

## 0.1.1

- Give each library module's DocC catalog a unique icon resource name so
  multi-module `docc merge` builds succeed without image reference collisions.

## 0.1.0

- Initial Swift 6.3 SDK for Agent Client Protocol (ACP) v1, with generated
  stable and experimental wire types (`ACPProtocol`), JSON-RPC runtime
  (`ACPRuntime`), typed client (`ACPClient`) and agent (`ACPAgent`)
  connections, macOS/Linux stdio transports (`ACPStdio`), and in-memory test
  peers (`ACPTestingSupport`).
- Request and notification envelopes select typed parameters by method, and
  compaction updates preserve omitted, cleared, and replacement values.
- Client connections validate session prompt and initial configuration
  capabilities before writing; agents enforce subagent capability checks for
  session messages and tool call session references.
- Responses with unrepresentable payloads fail their matching requests, and
  Linux subprocess shutdown skips the grace period when no group members remain
  alive.
