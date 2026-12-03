// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime

/// Controls how incoming client operations are dispatched.
public enum ACPInboundMessageMode: Sendable, Hashable {
  /// Dispatch known operations through the selected typed schema first.
  case typed
  /// Deliver raw requests and dispatch raw notifications asynchronously.
  case raw
  /// Deliver raw requests and invoke raw notification callbacks synchronously in wire order.
  case rawOrdered
}

/// Negotiation, dispatch, and request defaults for a client connection.
public struct ACPClientConfiguration: Sendable {
  /// The schema that owns incoming typed operations.
  public var schemaSurface: ACPSchemaSurface
  /// The dispatch mode for incoming operations.
  public var inboundMessageMode: ACPInboundMessageMode
  /// Whether supported peer capabilities are checked before sending.
  public var enforceCapabilities: Bool
  /// The timeout used when an operation does not supply one.
  public var defaultRequestTimeout: Duration?
  /// An optional observer for raw wire messages in either direction.
  public var wireTap: ACPConnection.WireTap?
  /// An optional observer for nonfatal protocol events.
  public var diagnosticHandler: ACPConnection.DiagnosticHandler?
  /// Handles file-independent terminal RPCs for both schema surfaces.
  public var terminalHandler: ACPConnection.RawRequestHandler?
  /// Handles custom requests, or all incoming requests in raw modes.
  public var fallbackRequestHandler: ACPConnection.RawRequestHandler?
  /// Handles custom notifications, or all incoming notifications in raw modes.
  public var fallbackNotificationHandler: ACPConnection.RawNotificationHandler?

  /// Configures the client and any raw or terminal RPC handlers.
  public init(
    schemaSurface: ACPSchemaSurface = .stable,
    inboundMessageMode: ACPInboundMessageMode = .typed,
    enforceCapabilities: Bool = true,
    defaultRequestTimeout: Duration? = nil,
    wireTap: ACPConnection.WireTap? = nil,
    diagnosticHandler: ACPConnection.DiagnosticHandler? = nil,
    terminalHandler: ACPConnection.RawRequestHandler? = nil,
    fallbackRequestHandler: ACPConnection.RawRequestHandler? = nil,
    fallbackNotificationHandler: ACPConnection.RawNotificationHandler? = nil
  ) {
    self.schemaSurface = schemaSurface
    self.inboundMessageMode = inboundMessageMode
    self.enforceCapabilities = enforceCapabilities
    self.defaultRequestTimeout = defaultRequestTimeout
    self.wireTap = wireTap
    self.diagnosticHandler = diagnosticHandler
    self.terminalHandler = terminalHandler
    self.fallbackRequestHandler = fallbackRequestHandler
    self.fallbackNotificationHandler = fallbackNotificationHandler
  }
}

/// Typed callback registrations for the stable client schema.
public struct ACPClientHandlers: Sendable {
  /// Resolves a permission request. Calls for one session are serialized.
  public var permissionHandler:
    (@Sendable (Stable.RequestPermissionRequest) async throws -> Stable.RequestPermissionResponse)?
  /// Handles the read-text-file operation.
  public var readTextFileHandler:
    (@Sendable (Stable.ReadTextFileRequest) async throws -> Stable.ReadTextFileResponse)?
  /// Handles the write-text-file operation.
  public var writeTextFileHandler:
    (@Sendable (Stable.WriteTextFileRequest) async throws -> Stable.WriteTextFileResponse)?
  /// Handles form-based elicitation.
  public var formElicitationHandler:
    (
      @Sendable (Stable.CreateElicitationRequestFormPayload) async throws ->
        Stable.CreateElicitationResponse
    )?
  /// Handles URL-based elicitation.
  public var urlElicitationHandler:
    (
      @Sendable (Stable.CreateElicitationRequestUrlPayload) async throws ->
        Stable.CreateElicitationResponse
    )?
  /// Receives an elicitation completion notification.
  public var completeElicitationHandler:
    (@Sendable (Stable.CompleteElicitationNotification) async -> Void)?

  /// Configures the handlers for this schema.
  public init(
    permissionHandler: (
      @Sendable (Stable.RequestPermissionRequest) async throws -> Stable.RequestPermissionResponse
    )? = nil,
    readTextFileHandler: (
      @Sendable (Stable.ReadTextFileRequest) async throws -> Stable.ReadTextFileResponse
    )? = nil,
    writeTextFileHandler: (
      @Sendable (Stable.WriteTextFileRequest) async throws -> Stable.WriteTextFileResponse
    )? = nil,
    formElicitationHandler: (
      @Sendable (Stable.CreateElicitationRequestFormPayload) async throws ->
        Stable.CreateElicitationResponse
    )? = nil,
    urlElicitationHandler: (
      @Sendable (Stable.CreateElicitationRequestUrlPayload) async throws ->
        Stable.CreateElicitationResponse
    )? = nil,
    completeElicitationHandler: (
      @Sendable (Stable.CompleteElicitationNotification) async -> Void
    )? = nil
  ) {
    self.permissionHandler = permissionHandler
    self.readTextFileHandler = readTextFileHandler
    self.writeTextFileHandler = writeTextFileHandler
    self.formElicitationHandler = formElicitationHandler
    self.urlElicitationHandler = urlElicitationHandler
    self.completeElicitationHandler = completeElicitationHandler
  }
}

/// Typed callback registrations for the experimental client schema.
public struct ACPExperimentalClientHandlers: Sendable {
  /// Resolves a permission request. Calls for one session are serialized.
  public var permissionHandler:
    (
      @Sendable (Experimental.RequestPermissionRequest) async throws ->
        Experimental.RequestPermissionResponse
    )?
  /// Handles the read-text-file operation.
  public var readTextFileHandler:
    (
      @Sendable (Experimental.ReadTextFileRequest) async throws -> Experimental.ReadTextFileResponse
    )?
  /// Handles the write-text-file operation.
  public var writeTextFileHandler:
    (
      @Sendable (Experimental.WriteTextFileRequest) async throws ->
        Experimental.WriteTextFileResponse
    )?
  /// Handles form-based elicitation.
  public var formElicitationHandler:
    (
      @Sendable (Experimental.CreateElicitationRequestFormPayload) async throws ->
        Experimental.CreateElicitationResponse
    )?
  /// Handles URL-based elicitation.
  public var urlElicitationHandler:
    (
      @Sendable (Experimental.CreateElicitationRequestUrlPayload) async throws ->
        Experimental.CreateElicitationResponse
    )?
  /// Receives an elicitation completion notification.
  public var completeElicitationHandler:
    (@Sendable (Experimental.CompleteElicitationNotification) async -> Void)?
  /// Handles an ACP-mediated MCP request.
  public var messageMcpHandler:
    (@Sendable (Experimental.MessageMcpRequest) async throws -> Experimental.MessageMcpResponse)?
  /// Receives an authentication status update.
  public var authStatusUpdateHandler:
    (@Sendable (Experimental.AuthStatusUpdateNotification) async -> Void)?

  /// Configures the handlers for this schema.
  public init(
    permissionHandler: (
      @Sendable (Experimental.RequestPermissionRequest) async throws ->
        Experimental.RequestPermissionResponse
    )? = nil,
    readTextFileHandler: (
      @Sendable (Experimental.ReadTextFileRequest) async throws -> Experimental.ReadTextFileResponse
    )? = nil,
    writeTextFileHandler: (
      @Sendable (Experimental.WriteTextFileRequest) async throws ->
        Experimental.WriteTextFileResponse
    )? = nil,
    formElicitationHandler: (
      @Sendable (Experimental.CreateElicitationRequestFormPayload) async throws ->
        Experimental.CreateElicitationResponse
    )? = nil,
    urlElicitationHandler: (
      @Sendable (Experimental.CreateElicitationRequestUrlPayload) async throws ->
        Experimental.CreateElicitationResponse
    )? = nil,
    completeElicitationHandler: (
      @Sendable (Experimental.CompleteElicitationNotification) async -> Void
    )? = nil,
    messageMcpHandler: (
      @Sendable (Experimental.MessageMcpRequest) async throws -> Experimental.MessageMcpResponse
    )? = nil,
    authStatusUpdateHandler: (
      @Sendable (Experimental.AuthStatusUpdateNotification) async -> Void
    )? = nil
  ) {
    self.permissionHandler = permissionHandler
    self.readTextFileHandler = readTextFileHandler
    self.writeTextFileHandler = writeTextFileHandler
    self.formElicitationHandler = formElicitationHandler
    self.urlElicitationHandler = urlElicitationHandler
    self.completeElicitationHandler = completeElicitationHandler
    self.messageMcpHandler = messageMcpHandler
    self.authStatusUpdateHandler = authStatusUpdateHandler
  }
}
