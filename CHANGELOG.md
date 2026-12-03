# Changelog

## Unreleased

- Initial Swift 6.3 SDK for ACP v1, with stable and experimental wire types,
  typed client and agent connections, and stdio transports.
- Request and notification envelopes select typed parameters by method.
  Compaction updates preserve omitted, cleared, and replacement values.
- The client checks session prompt and initial configuration capabilities before
  writing. Agents enforce subagent capability checks for session messages and
  tool call session references.
- Responses with unrepresentable payloads fail their matching requests. Linux
  subprocess shutdown skips the grace period when the group has no live members.
