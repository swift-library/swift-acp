// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime
import Foundation

/// A client-side ACP connection with typed request methods and session update streams.
public actor ACPClientConnection {
  private enum State {
    case uninitialized
    case initializing
    case initialized(ACPJSONValue)
    case closed
  }

  let connection: ACPConnection
  let configuration: ACPClientConfiguration
  let handlers: ACPClientHandlers
  let experimentalHandlers: ACPExperimentalClientHandlers
  let permissions = PermissionQueue()
  let stableUpdates = SessionUpdates<Stable.SessionNotification>()
  let unstableUpdates = SessionUpdates<Experimental.SessionNotification>()
  private var state: State = .uninitialized
  private var registered = false

  /// Creates a client. Initialization installs the configured handlers before sending any request.
  public init(
    transport: any ACPMessageTransport, configuration: ACPClientConfiguration = .init(),
    handlers: ACPClientHandlers = .init(),
    experimentalHandlers: ACPExperimentalClientHandlers = .init()
  ) {
    self.configuration = configuration
    self.handlers = handlers
    self.experimentalHandlers = experimentalHandlers
    connection = ACPConnection(
      transport: transport, wireTap: configuration.wireTap,
      diagnostic: configuration.diagnosticHandler)
  }

  /// A view that sends experimental request and notification payloads without projecting them to stable types.
  public nonisolated var experimental: ACPExperimentalClientConnection { .init(client: self) }

  /// Negotiates the stable wire version and derives capability flags from installed handlers.
  ///
  /// An explicit override may suppress a derived flag. Advertising a flag requires a matching handler.
  public func initialize(
    _ request: Stable.InitializeRequest, capabilitiesOverride: Stable.ClientCapabilities? = nil,
    timeout: Duration? = nil
  ) async throws -> Stable.InitializeResponse {
    try requireUninitialized()
    var request = request
    let capabilities = try capabilities(
      ACPWire.encode(capabilitiesOverride ?? request.clientCapabilities),
      overriding: capabilitiesOverride != nil)
    request.clientCapabilities = try ACPWire.decode(
      Stable.ClientCapabilities.self, from: capabilities)
    return try await initialize(request, version: request.protocolVersion, timeout: timeout) {
      ($0.protocolVersion, try ACPWire.encode($0.agentCapabilities))
    }
  }

  func initializeExperimental(
    _ request: Experimental.InitializeRequest,
    capabilitiesOverride: Experimental.ClientCapabilities?, timeout: Duration?
  ) async throws -> Experimental.InitializeResponse {
    try requireUninitialized()
    var request = request
    let capabilities = try capabilities(
      ACPWire.encode(capabilitiesOverride ?? request.clientCapabilities),
      overriding: capabilitiesOverride != nil)
    request.clientCapabilities = try ACPWire.decode(
      Experimental.ClientCapabilities.self, from: capabilities)
    return try await initialize(request, version: request.protocolVersion, timeout: timeout) {
      ($0.protocolVersion, try ACPWire.encode($0.agentCapabilities))
    }
  }

  private func initialize<Request: ACPRequest>(
    _ request: Request, version: ACPProtocolVersion, timeout: Duration?,
    negotiated: (Request.Response) throws -> (ACPProtocolVersion, ACPJSONValue)
  ) async throws -> Request.Response {
    state = .initializing
    do {
      await installInbound()
      guard case .initializing = state else { throw ACPWire.closed }
      let response = try await connection.send(
        request, timeout: timeout ?? configuration.defaultRequestTimeout)
      guard case .initializing = state else { throw ACPWire.closed }
      let (peerVersion, peerCapabilities) = try negotiated(response)
      guard version == peerVersion else {
        throw ACPError.unsupportedProtocolVersion(requested: version, negotiated: peerVersion)
      }
      state = .initialized(peerCapabilities)
      return response
    } catch {
      if case .initializing = state { state = .uninitialized }
      throw error
    }
  }

  /// Subscribes to stable session updates. Pass nil to subscribe to all sessions.
  ///
  /// Subscribe before issuing a session request to receive updates sent before its response.
  public nonisolated func sessionUpdates(
    sessionID: ACPSessionID? = nil, buffering: ACPNotificationBuffering = .init()
  ) -> AsyncThrowingStream<Stable.SessionNotification, any Error> {
    stableUpdates.subscribe(sessionID, buffering: buffering)
  }

  /// Subscribes to experimental session updates from the experimental inbound schema.
  public nonisolated func experimentalSessionUpdates(
    sessionID: ACPSessionID? = nil, buffering: ACPNotificationBuffering = .init()
  ) -> AsyncThrowingStream<Experimental.SessionNotification, any Error> {
    unstableUpdates.subscribe(sessionID, buffering: buffering)
  }

  /// Cancels pending permission decisions for this session and sends its cancellation notification.
  ///
  /// The session update stream stays open for final and unsolicited updates.
  public func cancelSession(_ sessionID: ACPSessionID) async throws {
    _ = try peerCapabilities()
    let cancelled = permissions.cancel(sessionID: sessionID)
    await connection.completePendingRequests(cancelled)
    switch configuration.schemaSurface {
    case .stable: try await connection.send(Stable.CancelNotification(sessionId: sessionID))
    case .experimental:
      try await connection.send(Experimental.CancelNotification(sessionId: sessionID))
    }
  }

  /// Sends a raw request on an initialized connection using the configured timeout when omitted.
  public func sendRawRequest(
    _ method: ACPMethod, params: ACPJSONValue? = nil, timeout: Duration? = nil
  ) async throws -> ACPJSONValue {
    _ = try peerCapabilities()
    return try await connection.sendRawRequest(
      method, params: params, timeout: timeout ?? configuration.defaultRequestTimeout)
  }

  /// Sends a raw notification on an initialized connection.
  public func sendRawNotification(_ method: ACPMethod, params: ACPJSONValue? = nil) async throws {
    _ = try peerCapabilities()
    try await connection.sendRawNotification(method, params: params)
  }

  /// Closes the connection, resolves pending permissions, and terminates update subscriptions.
  public func close() async {
    connectionClosed(ACPWire.closed)
    await connection.close()
  }

  func send<Request: ACPRequest>(
    _ request: Request, surface: ACPSchemaSurface, timeout: Duration?
  ) async throws -> Request.Response {
    let capabilities = try peerCapabilities()
    let payload = try payloadCapabilities(Request.method, request)
    if configuration.enforceCapabilities {
      let required = _ACPClientMethodPolicy.capabilities(surface, .agent, Request.method, .request)
      try check(required + payload, against: capabilities)
    }
    return try await connection.send(
      request, timeout: timeout ?? configuration.defaultRequestTimeout)
  }

  func send<Notification: ACPNotification>(
    _ notification: Notification, surface: ACPSchemaSurface
  ) async throws {
    let capabilities = try peerCapabilities()
    if configuration.enforceCapabilities {
      try check(
        _ACPClientMethodPolicy.capabilities(surface, .agent, Notification.method, .notification),
        against: capabilities)
    }
    try await connection.send(notification)
  }

  private func check(_ paths: [String], against capabilities: ACPJSONValue) throws {
    if let missing = paths.first(where: { !ACPWire.supports(capabilities, $0) }) {
      throw ACPError.capabilityUnsupported(missing)
    }
  }

  private func payloadCapabilities(
    _ method: ACPMethod, _ request: some Encodable
  ) throws -> [String] {
    guard
      [
        "session/new", "session/load", "session/resume", "session/fork", "session/options",
        "session/prompt",
      ].contains(method.rawValue),
      case .object(let payload) = try ACPWire.encode(request)
    else { return [] }
    var paths: [String] = []
    if case .array(let directories) = payload["additionalDirectories"], !directories.isEmpty {
      paths.append("sessionCapabilities.additionalDirectories")
    }
    if case .object(let systemPrompt) = payload["systemPrompt"] {
      guard case .array(let content) = systemPrompt["content"], !content.isEmpty,
        content.allSatisfy({ block in
          if case .object(let fields) = block { return fields["type"] == .string("text") }
          return false
        })
      else {
        throw EncodingError.invalidValue(
          request,
          .init(
            codingPath: [ACPJSONKey("systemPrompt"), ACPJSONKey("content")],
            debugDescription: "A system prompt requires at least one text block"))
      }
      paths.append("sessionCapabilities.systemPrompt")
      switch systemPrompt["mode"] {
      case .string("override"):
        paths.append("sessionCapabilities.systemPrompt.mode.override")
      case .string(let mode) where mode != "append" && configuration.enforceCapabilities:
        throw ACPError.capabilityUnsupported("sessionCapabilities.systemPrompt.mode.\(mode)")
      default: break
      }
    }
    if case .array = payload["configOptions"] {
      paths.append("sessionCapabilities.options")
    }
    if case .array(let servers) = payload["mcpServers"] {
      for server in servers {
        if case .object(let fields) = server, case .string(let tag) = fields["type"],
          ["http", "sse", "acp"].contains(tag)
        {
          paths.append("mcpCapabilities.\(tag)")
        }
      }
    }
    if case .array(let prompt) = payload["prompt"] {
      for block in prompt {
        guard case .object(let value) = block else { continue }
        switch value["type"] {
        case .string("image"): paths.append("promptCapabilities.image")
        case .string("audio"): paths.append("promptCapabilities.audio")
        case .string("resource"): paths.append("promptCapabilities.embeddedContext")
        default: break
        }
      }
    }
    return paths
  }

  private func requireUninitialized() throws {
    switch state {
    case .uninitialized: return
    case .initializing, .initialized: throw ACPError.alreadyInitialized
    case .closed: throw ACPWire.closed
    }
  }

  private func peerCapabilities() throws -> ACPJSONValue {
    switch state {
    case .initialized(let capabilities): return capabilities
    case .closed: throw ACPWire.closed
    default: throw ACPError.notInitialized
    }
  }

  func prepareInbound() -> Bool {
    guard !registered else { return false }
    registered = true
    return true
  }

  func connectionClosed(_ error: any Error) {
    state = .closed
    permissions.close()
    stableUpdates.finish(error)
    unstableUpdates.finish(error)
  }
}

/// The experimental operation view of an ACP client.
public struct ACPExperimentalClientConnection: Sendable {
  let client: ACPClientConnection

  /// Cancels a session while keeping its update subscription open.
  public func cancelSession(_ sessionID: ACPSessionID) async throws {
    try await client.cancelSession(sessionID)
  }

  /// Negotiates the wire version using the experimental initialization schema.
  public func initialize(
    _ request: Experimental.InitializeRequest,
    capabilitiesOverride: Experimental.ClientCapabilities? = nil, timeout: Duration? = nil
  ) async throws -> Experimental.InitializeResponse {
    try await client.initializeExperimental(
      request, capabilitiesOverride: capabilitiesOverride, timeout: timeout)
  }
}
