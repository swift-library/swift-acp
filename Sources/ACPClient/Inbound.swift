// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime

extension ACPClientConnection {
  func installInbound() async {
    guard prepareInbound() else { return }
    await connection.observeClose { [weak self] error in
      Task { await self?.connectionClosed(error) }
    }
    await connection.setUnknownRequestHandler(configuration.fallbackRequestHandler)
    if configuration.inboundMessageMode == .raw,
      let handler = configuration.fallbackNotificationHandler
    {
      await connection.setUnknownNotificationHandler { notification in
        Task.detached { handler(notification) }
      }
    } else {
      await connection.setUnknownNotificationHandler(configuration.fallbackNotificationHandler)
    }
    guard configuration.inboundMessageMode == .typed else {
      await bindFallbackPermission()
      return
    }
    switch configuration.schemaSurface {
    case .stable: await installStableBindings()
    case .experimental: await installExperimentalBindings()
    }
  }

  private func bindFallbackPermission() async {
    guard let handler = configuration.fallbackRequestHandler else { return }
    let queue = permissions
    await connection.registerPreparedRequest("session/request_permission") { raw in
      guard case .object(let params) = raw.params, case .string(let sessionID) = params["sessionId"]
      else { return { try await handler(raw) } }
      return queue.enqueue(
        sessionID: ACPSessionID(rawValue: sessionID), requestID: raw.id,
        cancelled: .object(["outcome": .object(["outcome": .string("cancelled")])])
      ) { try await handler(raw) }
    }
  }

  func bindStablePermission() async {
    await routePermission(
      Stable.RequestPermissionRequest.self, sessionID: { $0.sessionId },
      cancelled: Stable.RequestPermissionResponse(outcome: .cancelled(.init())),
      handler: handlers.permissionHandler)
  }

  func bindStableElicitation() async {
    let handlers = self.handlers
    if handlers.formElicitationHandler != nil || handlers.urlElicitationHandler != nil {
      let fallback = configuration.fallbackRequestHandler
      await routeElicitation(Stable.CreateElicitationRequest.self) { payload, raw in
        switch payload {
        case .form(let form):
          if let handler = handlers.formElicitationHandler {
            return try ACPWire.encode(await handler(form))
          }
        case .url(let url):
          if let handler = handlers.urlElicitationHandler {
            return try ACPWire.encode(await handler(url))
          }
        case .unknown: break
        }
        if let fallback { return try await fallback(raw) }
        throw ACPRPCError(code: .methodNotFound, message: "Method not found")
      }
    }
  }

  func bindStableUpdates() async {
    let diagnostic = configuration.diagnosticHandler
    let updates = stableUpdates
    await connection.registerSizedNotification(Stable.SessionNotification.method) { raw, bytes in
      Self.receiveUpdate(Stable.SessionNotification.self, raw, diagnostic: diagnostic) {
        updates.publish($0, sessionID: $0.sessionId, bytes: bytes)
      }
    }
  }

  func bindExperimentalPermission() async {
    let handlers = experimentalHandlers
    await routePermission(
      Experimental.RequestPermissionRequest.self, sessionID: { $0.sessionId },
      cancelled: Experimental.RequestPermissionResponse(outcome: .cancelled(.init())),
      handler: handlers.permissionHandler)
  }

  func bindExperimentalElicitation() async {
    let handlers = experimentalHandlers
    if handlers.formElicitationHandler != nil || handlers.urlElicitationHandler != nil {
      let fallback = configuration.fallbackRequestHandler
      await routeElicitation(Experimental.CreateElicitationRequest.self) { payload, raw in
        switch payload {
        case .form(let form):
          if let handler = handlers.formElicitationHandler {
            return try ACPWire.encode(await handler(form))
          }
        case .url(let url):
          if let handler = handlers.urlElicitationHandler {
            return try ACPWire.encode(await handler(url))
          }
        case .unknown: break
        }
        if let fallback { return try await fallback(raw) }
        throw ACPRPCError(code: .methodNotFound, message: "Method not found")
      }
    }
  }

  func bindExperimentalUpdates() async {
    let diagnostic = configuration.diagnosticHandler
    let updates = unstableUpdates
    await connection.registerSizedNotification(Experimental.SessionNotification.method) {
      raw, bytes in
      Self.receiveUpdate(Experimental.SessionNotification.self, raw, diagnostic: diagnostic) {
        updates.publish($0, sessionID: $0.sessionId, bytes: bytes)
      }
    }
  }

  func bindTerminal<R: ACPRequest & Decodable>(_ type: R.Type) async {
    await routeFallback(type, handler: configuration.terminalHandler)
  }

  func routeFallback<R: ACPRequest & Decodable>(_ type: R.Type) async {
    await routeFallback(type, handler: configuration.fallbackRequestHandler)
  }

  func routeFallback<N: ACPNotification & Decodable>(_ type: N.Type) async {
    guard let handler = configuration.fallbackNotificationHandler else { return }
    let diagnostic = configuration.diagnosticHandler
    await connection.registerRawNotification(type.method) { raw in
      Self.receiveUpdate(type, raw, diagnostic: diagnostic) { _ in handler(raw) }
    }
  }

  private func routeFallback<R: ACPRequest & Decodable>(
    _ type: R.Type, handler: ACPConnection.RawRequestHandler?
  ) async {
    guard let handler else { return }
    let diagnostic = configuration.diagnosticHandler
    await connection.registerPreparedRequest(type.method) { raw in
      _ = try ACPWire.request(type, raw, diagnostic: diagnostic)
      return { try await handler(raw) }
    }
  }

  func route<R: ACPRequest & Decodable>(
    _ type: R.Type, _ handler: (@Sendable (R) async throws -> R.Response)?
  ) async where R.Response: Encodable {
    if let handler { await connection.registerRequest(type, handler: handler) }
  }

  func route<N: ACPNotification & Decodable>(
    _ type: N.Type, _ handler: (@Sendable (N) async -> Void)?
  ) async {
    if let handler {
      await connection.registerNotification(type) { value in Task { await handler(value) } }
    }
  }

  private func routePermission<R: ACPRequest & Decodable>(
    _ type: R.Type, sessionID: @escaping @Sendable (R) -> ACPSessionID,
    cancelled: R.Response, handler: (@Sendable (R) async throws -> R.Response)?
  ) async where R.Response: Encodable {
    guard let handler else {
      await bindFallbackPermission()
      return
    }
    let queue = permissions
    let diagnostic = configuration.diagnosticHandler
    await connection.registerPreparedRequest(type.method) { raw in
      let request = try ACPWire.request(type, raw, diagnostic: diagnostic)
      return queue.enqueue(
        sessionID: sessionID(request), requestID: raw.id, cancelled: try ACPWire.encode(cancelled)
      ) {
        try ACPWire.encode(await handler(request))
      }
    }
  }

  private func routeElicitation<R: ACPRequest & Decodable>(
    _ type: R.Type, handle: @escaping @Sendable (R, ACPJSONRPCRequest) async throws -> ACPJSONValue
  ) async {
    let diagnostic = configuration.diagnosticHandler
    await connection.registerPreparedRequest(type.method) { raw in
      let payload = try ACPWire.request(type, raw, diagnostic: diagnostic)
      return { try await handle(payload, raw) }
    }
  }

  private nonisolated static func receiveUpdate<N: ACPNotification & Decodable>(
    _ type: N.Type, _ raw: ACPJSONRPCNotification,
    diagnostic: ACPConnection.DiagnosticHandler?, publish: (N) -> Void
  ) {
    do {
      publish(try ACPWire.decode(type, from: raw.params ?? .object([:]), diagnostic: diagnostic))
    } catch {
      diagnostic?(.invalidParameters(method: type.method, reason: String(describing: error)))
    }
  }

  func capabilities(_ proposed: ACPJSONValue, overriding: Bool) throws -> ACPJSONValue {
    guard case .object(var capabilities) = proposed else { return proposed }
    let typed = configuration.inboundMessageMode == .typed
    let experimental = configuration.schemaSurface == .experimental
    let read =
      typed
      && (experimental
        ? experimentalHandlers.readTextFileHandler != nil : handlers.readTextFileHandler != nil)
    let write =
      typed
      && (experimental
        ? experimentalHandlers.writeTextFileHandler != nil : handlers.writeTextFileHandler != nil)
    let form =
      typed
      && (experimental
        ? experimentalHandlers.formElicitationHandler != nil
        : handlers.formElicitationHandler != nil)
    let url =
      typed
      && (experimental
        ? experimentalHandlers.urlElicitationHandler != nil : handlers.urlElicitationHandler != nil)
    let terminal = typed && configuration.terminalHandler != nil
    let raw = !typed && configuration.fallbackRequestHandler != nil
    for (path, handler) in [
      ("fs.readTextFile", read), ("fs.writeTextFile", write), ("terminal", terminal),
      ("elicitation.form", form), ("elicitation.url", url),
    ] where ACPWire.supports(proposed, path) && !handler && !raw {
      throw ACPError.capabilityUnsupported(path)
    }
    guard !overriding else { return proposed }
    var fs: ACPJSONObject = [:]
    if case .object(let object) = capabilities["fs"] { fs = object }
    if read { fs["readTextFile"] = .bool(true) }
    if write { fs["writeTextFile"] = .bool(true) }
    capabilities["fs"] = .object(fs)
    if terminal { capabilities["terminal"] = .bool(true) }
    if form || url {
      var elicitation: ACPJSONObject = [:]
      if case .object(let object) = capabilities["elicitation"] { elicitation = object }
      if form { elicitation["form"] = .object([:]) }
      if url { elicitation["url"] = .object([:]) }
      capabilities["elicitation"] = .object(elicitation)
    }
    return .object(capabilities)
  }
}
