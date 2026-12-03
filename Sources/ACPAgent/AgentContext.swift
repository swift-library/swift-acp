// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime

/// The client operations available to an agent request handler.
public struct ACPAgentContext: Sendable {
  let connection: ACPConnection
  let state: AgentState
  let enforceCapabilities: Bool
  let defaultRequestTimeout: Duration?

  /// The experimental client operations available to this handler.
  public var experimental: ACPExperimentalAgentContext { .init(context: self) }

  /// Sends a raw request to the client using the configured timeout when omitted.
  public func sendRawRequest(
    _ method: ACPMethod, params: ACPJSONValue? = nil, timeout: Duration? = nil
  ) async throws -> ACPJSONValue {
    _ = try state.capabilities()
    return try await connection.sendRawRequest(
      method, params: params, timeout: timeout ?? defaultRequestTimeout)
  }

  /// Sends a raw notification to the client.
  public func sendRawNotification(_ method: ACPMethod, params: ACPJSONValue? = nil) async throws {
    _ = try state.capabilities()
    try await connection.sendRawNotification(method, params: params)
  }

  func send<R: ACPRequest>(_ request: R, surface: ACPSchemaSurface, timeout: Duration?) async throws
    -> R.Response
  {
    let capabilities = try state.capabilities()
    if enforceCapabilities {
      let required = _ACPAgentMethodPolicy.capabilities(surface, .client, R.method, .request)
      try check(required + payloadCapabilities(R.method, request), against: capabilities)
    }
    return try await connection.send(request, timeout: timeout ?? defaultRequestTimeout)
  }

  func send<N: ACPNotification>(_ notification: N, surface: ACPSchemaSurface) async throws {
    let capabilities = try state.capabilities()
    if enforceCapabilities {
      let required = _ACPAgentMethodPolicy.capabilities(surface, .client, N.method, .notification)
      try check(required + payloadCapabilities(N.method, notification), against: capabilities)
    }
    try await connection.send(notification)
  }

  private func check(_ paths: [String], against capabilities: ACPJSONValue) throws {
    if let missing = paths.first(where: { !ACPWire.supports(capabilities, $0) }) {
      throw ACPError.capabilityUnsupported(missing)
    }
  }

  private func payloadCapabilities(_ method: ACPMethod, _ value: some Encodable) throws -> [String]
  {
    guard
      method == "session/update" || method == "elicitation/create"
        || method == "session/request_permission",
      case .object(let payload) = try ACPWire.encode(value)
    else { return [] }
    if method == "elicitation/create" {
      switch payload["mode"] {
      case .string("form"): return ["elicitation.form"]
      case .string("url"): return ["elicitation.url"]
      default: return []
      }
    }
    if method == "session/request_permission" {
      guard case .object(let toolCall) = payload["toolCall"] else { return [] }
      return toolCallCapabilities(toolCall)
    }
    guard case .object(let update) = payload["update"] else { return [] }
    switch update["sessionUpdate"] {
    case .string("plan_update"), .string("plan_removed"): return ["plan"]
    case .string("notice"): return ["session.notices"]
    case .string("compaction_update"), .string("compaction_summary_chunk"):
      return ["session.compaction"]
    case .string("subagent_update"), .string("session_message"), .string("session_message_chunk"):
      return ["subagents"]
    case .string("tool_call"), .string("tool_call_update"): return toolCallCapabilities(update)
    case .string("prompt_suggestions_update"): return ["session.promptSuggestions"]
    case .string("cursor_update"): return ["session.cursors"]
    default: return []
    }
  }

  private func toolCallCapabilities(_ toolCall: ACPJSONObject) -> [String] {
    guard case .array(let content) = toolCall["content"] else { return [] }
    let referencesSession = content.contains { block in
      if case .object(let fields) = block { return fields["type"] == .string("session") }
      return false
    }
    return referencesSession ? ["subagents"] : []
  }
}

/// The experimental outbound client operations of an agent handler.
public struct ACPExperimentalAgentContext: Sendable {
  let context: ACPAgentContext
}
