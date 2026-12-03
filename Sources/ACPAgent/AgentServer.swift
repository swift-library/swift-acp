// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime

/// Negotiation and session cancellation callbacks implemented by an agent.
public protocol ACPAgentLifecycleHandler: Sendable {
  /// Negotiates a stable client connection.
  func initialize(_ request: Stable.InitializeRequest, context: ACPAgentContext) async throws
    -> Stable.InitializeResponse

  /// Negotiates an experimental client connection.
  func initialize(_ request: Experimental.InitializeRequest, context: ACPAgentContext) async throws
    -> Experimental.InitializeResponse

  /// Receives a session cancellation after the active prompt has been signaled.
  func cancelSession(_ sessionID: ACPSessionID, context: ACPAgentContext) async
}

extension ACPAgentLifecycleHandler {
  /// Returns method not found unless the handler supports experimental negotiation.
  public func initialize(
    _ request: Experimental.InitializeRequest, context: ACPAgentContext
  ) async throws -> Experimental.InitializeResponse {
    throw ACPRPCError(code: .methodNotFound, message: "Method not found")
  }
}

/// Selects the agent's inbound schema, request defaults, and diagnostic observers.
public struct ACPAgentConfiguration: Sendable {
  /// The schema that owns incoming operations.
  public var schemaSurface: ACPSchemaSurface
  /// Whether outgoing operations check the client's advertised capabilities.
  public var enforceCapabilities: Bool
  /// The default timeout for requests sent to the client.
  public var defaultRequestTimeout: Duration?
  /// An optional observer for payloads in both wire directions.
  public var wireTap: ACPConnection.WireTap?
  /// An optional observer for nonfatal protocol events.
  public var diagnosticHandler: ACPConnection.DiagnosticHandler?
  /// An optional handler for custom request methods.
  public var fallbackRequestHandler: ACPConnection.RawRequestHandler?
  /// An optional handler for custom notification methods.
  public var fallbackNotificationHandler: ACPConnection.RawNotificationHandler?

  /// Creates the agent policy for one connection.
  public init(
    schemaSurface: ACPSchemaSurface = .stable, enforceCapabilities: Bool = true,
    defaultRequestTimeout: Duration? = nil, wireTap: ACPConnection.WireTap? = nil,
    diagnosticHandler: ACPConnection.DiagnosticHandler? = nil,
    fallbackRequestHandler: ACPConnection.RawRequestHandler? = nil,
    fallbackNotificationHandler: ACPConnection.RawNotificationHandler? = nil
  ) {
    self.schemaSurface = schemaSurface
    self.enforceCapabilities = enforceCapabilities
    self.defaultRequestTimeout = defaultRequestTimeout
    self.wireTap = wireTap
    self.diagnosticHandler = diagnosticHandler
    self.fallbackRequestHandler = fallbackRequestHandler
    self.fallbackNotificationHandler = fallbackNotificationHandler
  }
}

/// Serves a single ACP connection with typed agent callbacks.
public actor ACPAgentServer {
  private let connection: ACPConnection
  private let state = AgentState()
  private let handler: any ACPAgentHandler
  private let configuration: ACPAgentConfiguration
  private var startup: Task<Void, Never>?
  private var closed = false

  /// Creates a server with the agent's handler and one bidirectional transport.
  public init(
    transport: any ACPMessageTransport, handler: any ACPAgentHandler,
    configuration: ACPAgentConfiguration = .init()
  ) {
    self.handler = handler
    self.configuration = configuration
    connection = ACPConnection(
      transport: transport, wireTap: configuration.wireTap,
      diagnostic: configuration.diagnosticHandler)
  }

  /// The outbound client operations of this connection.
  public nonisolated var context: ACPAgentContext {
    .init(
      connection: connection, state: state, enforceCapabilities: configuration.enforceCapabilities,
      defaultRequestTimeout: configuration.defaultRequestTimeout)
  }

  /// Installs the handlers and starts the reader. Concurrent calls share the same setup.
  public func start() async {
    guard !closed else { return }
    if startup == nil {
      startup = Task { await self.install() }
    }
    await startup?.value
  }

  /// Closes the connection and signals cancellation of its active turns.
  public func close() async {
    closed = true
    state.close()
    await connection.close()
  }

  private func install() async {
    let state = self.state
    await connection.observeClose { _ in state.close() }
    await connection.setUnknownRequestHandler(configuration.fallbackRequestHandler)
    await connection.setUnknownNotificationHandler(configuration.fallbackNotificationHandler)
    switch configuration.schemaSurface {
    case .stable:
      await bindInitialize(
        Stable.InitializeRequest.self,
        capabilities: { try ACPWire.encode($0.clientCapabilities) },
        run: { try await $0.initialize($1, context: $2) })
      await bindCancel(Stable.CancelNotification.self, sessionID: { $0.sessionId })
      await bindStable()
    case .experimental:
      await bindInitialize(
        Experimental.InitializeRequest.self,
        capabilities: { try ACPWire.encode($0.clientCapabilities) },
        run: { try await $0.initialize($1, context: $2) })
      await bindCancel(Experimental.CancelNotification.self, sessionID: { $0.sessionId })
      await bindExperimental()
    }
    guard !closed else { return }
    await connection.start()
  }

  private func bindInitialize<R: ACPRequest & Decodable>(
    _ type: R.Type, capabilities: @escaping @Sendable (R) throws -> ACPJSONValue,
    run: @escaping @Sendable (any ACPAgentHandler, R, ACPAgentContext) async throws -> R.Response
  ) async where R.Response: Encodable {
    let handler = self.handler
    let context = self.context
    let state = self.state
    let diagnostic = configuration.diagnosticHandler
    await connection.registerPreparedRequest(type.method) { raw in
      let request = try ACPWire.request(type, raw, diagnostic: diagnostic)
      let clientCapabilities = try capabilities(request)
      try state.beginInitialization()
      return {
        do {
          let response = try await run(handler, request, context)
          let wire = try ACPWire.encode(response)
          try Task.checkCancellation()
          try state.initialized(clientCapabilities)
          return wire
        } catch {
          state.resetInitialization()
          throw error
        }
      }
    }
  }

  private func bindCancel<N: ACPNotification & Decodable>(
    _ type: N.Type, sessionID: @escaping @Sendable (N) -> ACPSessionID
  ) async {
    let handler = self.handler
    let context = self.context
    let state = self.state
    await connection.registerNotification(type) { notification in
      let id = sessionID(notification)
      state.cancelTurn(id)
      Task.detached { await handler.cancelSession(id, context: context) }
    }
  }

  func bindRequest<R: ACPRequest & Decodable>(
    _ type: R.Type,
    run: @escaping @Sendable (any ACPAgentHandler, R, ACPAgentContext) async throws -> R.Response
  ) async where R.Response: Encodable {
    let handler = self.handler
    let context = self.context
    let state = self.state
    await connection.registerRequest(type) { request in
      do { _ = try state.capabilities() } catch {
        throw ACPRPCError(code: .invalidRequest, message: "Initialize first")
      }
      return try await run(handler, request, context)
    }
  }

  func bindNotification<N: ACPNotification & Decodable>(
    _ type: N.Type,
    run: @escaping @Sendable (any ACPAgentHandler, N, ACPAgentContext) async throws -> Void
  ) async {
    let handler = self.handler
    let context = self.context
    let diagnostic = configuration.diagnosticHandler
    await connection.registerNotification(type) { notification in
      Task.detached {
        do {
          _ = try context.state.capabilities()
          try await run(handler, notification, context)
        } catch {
          diagnostic?(.invalidMessage(String(describing: error)))
        }
      }
    }
  }

  func bindPrompt<R: ACPRequest & Decodable>(
    _ type: R.Type, sessionID: @escaping @Sendable (R) -> ACPSessionID,
    cancelled: @escaping @Sendable () -> R.Response,
    run: @escaping @Sendable (any ACPAgentHandler, R, ACPAgentContext) async throws -> R.Response
  ) async where R.Response: Encodable {
    let handler = self.handler
    let context = self.context
    let state = self.state
    let diagnostic = configuration.diagnosticHandler
    await connection.registerPreparedRequest(type.method) { raw in
      let request = try ACPWire.request(type, raw, diagnostic: diagnostic)
      let session = sessionID(request)
      let turn = try state.beginTurn(session)
      return {
        defer { state.finishTurn(session, turn) }
        return try await ACPWire.encode(
          turn.run(cancelled: cancelled) {
            try await run(handler, request, context)
          })
      }
    }
  }
}
