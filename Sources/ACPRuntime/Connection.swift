// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import Synchronization

/// The direction of a payload observed by a connection wire tap.
public enum ACPWireDirection: Sendable, Equatable {
  /// The transport delivered the payload to the connection.
  case incoming
  /// The connection handed the payload to the transport.
  case outgoing
}

/// Nonfatal events observable at the connection boundary.
public enum ACPConnectionDiagnostic: Sendable {
  /// An incoming message could not be decoded.
  case invalidMessage(String)
  /// A response arrived for a request which is no longer pending.
  case unknownResponseID(ACPRequestID)
  /// The payload of the given method could not be decoded.
  case invalidParameters(method: ACPMethod, reason: String)
  /// A schema decoder recovered a field or array item.
  case decodeRecovery(ACPDecodeDiagnostic)
}

/// A full-duplex ACP connection with one reader and an ordered transport writer.
public actor ACPConnection {
  /// A raw request handler. Throw an RPC error to return its code, message, and data.
  public typealias RawRequestHandler = @Sendable (ACPJSONRPCRequest) async throws -> ACPJSONValue
  /// A synchronous raw notification handler invoked in incoming wire order.
  public typealias RawNotificationHandler = @Sendable (ACPJSONRPCNotification) -> Void
  /// An observer for complete transport payloads.
  public typealias WireTap = @Sendable (ACPWireDirection, Data) -> Void
  /// An observer for nonfatal connection events.
  public typealias DiagnosticHandler = @Sendable (ACPConnectionDiagnostic) -> Void

  private final class Cancellation: Sendable {
    let cancelled = Mutex(false)
  }

  private struct Pending {
    let method: ACPMethod
    let continuation: CheckedContinuation<ACPJSONValue, any Error>
    let cancellation: Cancellation
    let timer: Task<Void, Never>?
    var started = false
  }

  private struct Inbound {
    let token: UUID
    let task: Task<Void, Never>
  }

  private enum Write {
    case request(ACPRequestID, Data)
    case message(Data, CheckedContinuation<Void, any Error>?)
  }

  private static let cancelMethod: ACPMethod = "$/cancel_request"

  private let transport: any ACPMessageTransport
  private let wireTap: WireTap?
  private let diagnostic: DiagnosticHandler?
  package typealias PreparedRequest = @Sendable () async throws -> ACPJSONValue
  package typealias PrepareRequest = @Sendable (ACPJSONRPCRequest) throws -> PreparedRequest
  package typealias SizedNotificationHandler = @Sendable (ACPJSONRPCNotification, Int) -> Void

  private var requests: [ACPMethod: PrepareRequest] = [:]
  private var notificationHandlers: [ACPMethod: SizedNotificationHandler] = [:]
  private var closeHandlers: [@Sendable (any Error) -> Void] = []
  private var unknownRequest: RawRequestHandler?
  private var unknownNotification: RawNotificationHandler?
  private var pending: [ACPRequestID: Pending] = [:]
  private var inbound: [ACPRequestID: Inbound] = [:]
  private var subscribers: [UUID: ACPAsyncThrowingChannel<ACPJSONRPCNotification>] = [:]
  private var nextRequestID: Int64 = 0
  private var reader: Task<Void, Never>?
  private var writer: Task<Void, Never>?
  private var writes: ArraySlice<Write> = []
  private var writingNotification: CheckedContinuation<Void, any Error>?
  private var reason: (any Error)?
  private var closing: Task<ACPTransportCloseInfo, Never>?

  /// Creates a connection for a transport. Call `start()` to begin receiving unsolicited messages.
  public init(
    transport: any ACPMessageTransport,
    wireTap: WireTap? = nil,
    diagnostic: DiagnosticHandler? = nil
  ) {
    self.transport = transport
    self.wireTap = wireTap
    self.diagnostic = diagnostic
  }

  /// Starts the reader if needed. Register unsolicited handlers before starting the reader.
  public func start() {
    guard reader == nil, reason == nil else { return }
    let stream = transport.makeIncoming()
    reader = Task { [weak self] in
      do {
        for try await frame in stream {
          guard !Task.isCancelled else { return }
          await self?.receive(frame)
        }
        await self?.transportEnded()
      } catch {
        await self?.transportEnded(error)
      }
    }
  }

  /// Registers a handler for a typed request and replaces any prior handler for its method.
  public func registerRequest<Request: ACPRequest & Decodable>(
    _ type: Request.Type,
    handler: @escaping @Sendable (Request) async throws -> Request.Response
  ) where Request.Response: Encodable {
    guard reason == nil else { return }
    let diagnostic = self.diagnostic
    requests[type.method] = { request in
      let payload = try ACPWire.request(type, request, diagnostic: diagnostic)
      return { try await ACPWire.encode(handler(payload)) }
    }
  }

  package func registerPreparedRequest(_ method: ACPMethod, prepare: @escaping PrepareRequest) {
    guard reason == nil else { return }
    requests[method] = prepare
  }

  package func registerSizedNotification(
    _ method: ACPMethod, handler: @escaping SizedNotificationHandler
  ) {
    guard reason == nil else { return }
    notificationHandlers[method] = handler
  }

  package func observeClose(_ handler: @escaping @Sendable (any Error) -> Void) {
    if let reason { handler(reason) } else { closeHandlers.append(handler) }
  }

  /// Registers a synchronous typed handler invoked by the reader in wire order.
  public func registerNotification<Notification: ACPNotification & Decodable>(
    _ type: Notification.Type,
    handler: @escaping @Sendable (Notification) -> Void
  ) {
    guard reason == nil else { return }
    let diagnostic = self.diagnostic
    notificationHandlers[type.method] = { notification, _ in
      do {
        let value = try ACPWire.decode(
          type, from: notification.params ?? .object([:]), diagnostic: diagnostic)
        handler(value)
      } catch {
        diagnostic?(.invalidParameters(method: type.method, reason: String(describing: error)))
      }
    }
  }

  /// Registers a raw request handler, or removes it by passing nil.
  public func registerRawRequest(_ method: ACPMethod, handler: RawRequestHandler?) {
    guard reason == nil else { return }
    if let handler {
      requests[method] = { request in { try await handler(request) } }
    } else {
      requests[method] = nil
    }
  }

  /// Registers a raw notification handler, or removes it by passing nil.
  public func registerRawNotification(_ method: ACPMethod, handler: RawNotificationHandler?) {
    guard reason == nil else { return }
    if let handler {
      notificationHandlers[method] = { notification, _ in handler(notification) }
    } else {
      notificationHandlers[method] = nil
    }
  }

  /// Sets the handler used for request methods without a registration.
  public func setUnknownRequestHandler(_ handler: RawRequestHandler?) {
    guard reason == nil else { return }
    unknownRequest = handler
  }

  /// Sets the handler used for notification methods without a registration.
  public func setUnknownNotificationHandler(_ handler: RawNotificationHandler?) {
    guard reason == nil else { return }
    unknownNotification = handler
  }

  /// Sends a typed request and decodes its response, optionally within a time limit.
  public func send<Request: ACPRequest>(
    _ request: Request, timeout: Duration? = nil
  ) async throws -> Request.Response {
    try checkOpen()
    let raw = try await sendRawRequest(
      Request.method, params: ACPWire.encode(request), timeout: timeout)
    do {
      return try ACPWire.decode(Request.Response.self, from: raw, diagnostic: diagnostic)
    } catch {
      throw ACPError.invalidResponse(
        method: Request.method, raw: raw, underlying: String(describing: error))
    }
  }

  /// Sends a typed notification and waits for its transport write.
  public func send<Notification: ACPNotification>(_ notification: Notification) async throws {
    try checkOpen()
    try await sendRawNotification(Notification.method, params: ACPWire.encode(notification))
  }

  /// Sends a request and returns its raw result. Throws on cancellation, timeout, or wire error.
  public func sendRawRequest(
    _ method: ACPMethod, params: ACPJSONValue? = nil, timeout: Duration? = nil
  ) async throws -> ACPJSONValue {
    nextRequestID &+= 1
    return try await sendRawRequest(
      ACPJSONRPCRequest(id: .integer(nextRequestID), method: method, params: params),
      timeout: timeout)
  }

  func sendRawRequest(_ request: ACPJSONRPCRequest, timeout: Duration?) async throws -> ACPJSONValue
  {
    try checkOpen()
    try Task.checkCancellation()
    let id = request.id
    let method = request.method
    guard pending[id] == nil else {
      throw ACPError.rpc(ACPRPCError(code: .invalidRequest, message: "Duplicate request ID"))
    }
    start()
    let cancellation = Cancellation()
    let frame = try JSONEncoder().encode(request)
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let timer = timeout.map { duration in
          let clock = ContinuousClock()
          let deadline = clock.now.advanced(by: duration)
          return Task { [weak self] in
            do {
              try await clock.sleep(until: deadline)
              await self?.cancel(id, error: ACPError.requestTimedOut(method: method, requestID: id))
            } catch {}
          }
        }
        pending[id] = Pending(
          method: method, continuation: continuation, cancellation: cancellation, timer: timer)
        enqueue(.request(id, frame))
      }
    } onCancel: {
      cancellation.cancelled.withLock { $0 = true }
      Task { await self.cancel(id, error: CancellationError()) }
    }
  }

  /// Sends raw notification parameters and waits for their transport write.
  public func sendRawNotification(
    _ method: ACPMethod, params: ACPJSONValue? = nil
  ) async throws {
    try checkOpen()
    start()
    let frame = try JSONEncoder().encode(ACPJSONRPCNotification(method: method, params: params))
    try await withCheckedThrowingContinuation { continuation in
      enqueue(.message(frame, continuation))
    }
  }

  /// Subscribes to incoming notifications with an independent bounded backlog.
  public func notifications(
    buffering: ACPNotificationBuffering = .init()
  ) -> AsyncThrowingStream<ACPJSONRPCNotification, any Error> {
    let id = UUID()
    let channel = ACPAsyncThrowingChannel<ACPJSONRPCNotification>(buffering: buffering)
    if let reason {
      channel.finish(throwing: reason)
    } else {
      subscribers[id] = channel
      start()
    }
    return channel.stream { [weak self] in
      Task { await self?.removeSubscriber(id) }
    }
  }

  /// Ends the connection. Concurrent callers wait for the same transport close.
  public func close() async {
    if reason == nil { stop(with: ACPTransportCloseInfo().error) }
    beginClosing()
    if let closing { _ = await closing.value }
  }

  private func checkOpen() throws {
    if reason != nil || closing != nil { throw ACPTransportCloseInfo().error }
  }

  private func removeSubscriber(_ id: UUID) {
    subscribers.removeValue(forKey: id)
  }

  private func enqueue(_ write: Write) {
    writes.append(write)
    if writer == nil {
      writer = Task { [weak self] in await self?.drainWrites() }
    }
  }

  private func drainWrites() async {
    while reason == nil, let write = writes.popFirst() {
      if writes.isEmpty {
        writes = []
      } else if writes.startIndex >= writes.count {
        writes = ArraySlice(Array(writes))
      }

      let frame: Data
      switch write {
      case .request(let id, let payload):
        guard let entry = pending[id] else { continue }
        if entry.cancellation.cancelled.withLock({ $0 }) {
          cancel(id, error: CancellationError())
          continue
        }
        pending[id]?.started = true
        frame = payload
      case .message(let payload, let continuation):
        writingNotification = continuation
        frame = payload
      }
      wireTap?(.outgoing, frame)
      do {
        try await transport.send(frame)
        writingNotification?.resume()
        writingNotification = nil
      } catch {
        await transportEnded(error)
      }
    }
    writer = nil
  }

  private func cancel(_ id: ACPRequestID, error: any Error) {
    guard let entry = pending.removeValue(forKey: id) else { return }
    entry.timer?.cancel()
    if entry.started {
      let params: ACPJSONValue = .object(["requestId": Self.jsonID(id)])
      queueMessage(.notification(ACPJSONRPCNotification(method: Self.cancelMethod, params: params)))
    }
    entry.continuation.resume(throwing: error)
  }

  private func receive(_ frame: Data) {
    guard reason == nil else { return }
    wireTap?(.incoming, frame)
    let message: ACPJSONRPCMessage
    do {
      message = try JSONDecoder().decode(ACPJSONRPCMessage.self, from: frame)
    } catch {
      let explanation = String(describing: error)
      diagnostic?(.invalidMessage(explanation))
      if let id = (try? JSONDecoder().decode(ACPResponseHeader.self, from: frame))?.id,
        let entry = pending[id]
      {
        if entry.cancellation.cancelled.withLock({ $0 }) {
          cancel(id, error: CancellationError())
        } else {
          pending.removeValue(forKey: id)
          entry.timer?.cancel()
          let raw =
            (try? JSONDecoder().decode(ACPJSONValue.self, from: frame))
            ?? String(data: frame, encoding: .utf8).map(ACPJSONValue.string) ?? .null
          entry.continuation.resume(
            throwing: ACPError.invalidResponse(
              method: entry.method, raw: raw, underlying: explanation))
        }
        return
      }
      let validJSON =
        (try? JSONSerialization.jsonObject(with: frame, options: .fragmentsAllowed)) != nil
      reply(
        .init(
          id: .null,
          error: ACPRPCError(
            code: validJSON ? .invalidRequest : .parseError,
            message: validJSON ? "Invalid request" : "Parse error")))
      return
    }

    switch message {
    case .request(let request): receiveRequest(request)
    case .notification(let notification): receiveNotification(notification, bytes: frame.count)
    case .response(let response):
      guard let entry = pending[response.id] else {
        diagnostic?(.unknownResponseID(response.id))
        return
      }
      if entry.cancellation.cancelled.withLock({ $0 }) {
        cancel(response.id, error: CancellationError())
      } else {
        pending.removeValue(forKey: response.id)
        entry.timer?.cancel()
        entry.continuation.resume(with: response.outcome.mapError(ACPError.rpc))
      }
    }
  }

  private func receiveNotification(_ notification: ACPJSONRPCNotification, bytes: Int) {
    if notification.method == Self.cancelMethod {
      if case .object(let params) = notification.params,
        let rawID = params["requestId"], let id = Self.requestID(rawID)
      {
        if let entry = inbound.removeValue(forKey: id) {
          entry.task.cancel()
          reply(
            .init(id: id, error: ACPRPCError(code: .requestCancelled, message: "Request cancelled"))
          )
        }
      } else {
        diagnostic?(.invalidParameters(method: notification.method, reason: "Expected requestId"))
      }
    }
    if let handler = notificationHandlers[notification.method] {
      handler(notification, bytes)
    } else {
      unknownNotification?(notification)
    }
    for (id, subscriber) in subscribers {
      if !subscriber.yield(notification, wireBytes: bytes) { subscribers.removeValue(forKey: id) }
    }
  }

  private func receiveRequest(_ request: ACPJSONRPCRequest) {
    guard inbound[request.id] == nil else {
      reply(
        .init(id: .null, error: ACPRPCError(code: .invalidRequest, message: "Duplicate request ID"))
      )
      return
    }
    let work: PreparedRequest
    do {
      if let prepare = requests[request.method] {
        work = try prepare(request)
      } else if let unknownRequest {
        work = { try await unknownRequest(request) }
      } else {
        throw ACPRPCError(code: .methodNotFound, message: "Method not found")
      }
    } catch let error as ACPRPCError {
      reply(.init(id: request.id, error: error))
      return
    } catch {
      reply(
        .init(id: request.id, error: ACPRPCError(code: .internalError, message: "Internal error")))
      return
    }
    let token = UUID()
    let task = Task.detached(priority: Task.currentPriority) { [weak self] in
      let response: ACPJSONRPCResponse
      do {
        response = .init(id: request.id, result: try await work())
      } catch let error as ACPRPCError {
        response = .init(id: request.id, error: error)
      } catch ACPError.rpc(let error) {
        response = .init(id: request.id, error: error)
      } catch is CancellationError {
        response = .init(
          id: request.id,
          error: ACPRPCError(
            code: .requestCancelled, message: "Request cancelled"))
      } catch {
        response = .init(
          id: request.id,
          error: ACPRPCError(
            code: .internalError, message: "Internal error"))
      }
      await self?.completeInbound(response, token: token)
    }
    inbound[request.id] = Inbound(token: token, task: task)
  }

  package func completePendingRequests(_ responses: [ACPJSONRPCResponse]) {
    for response in responses {
      if let entry = inbound.removeValue(forKey: response.id) {
        reply(response)
        entry.task.cancel()
      }
    }
  }

  private func completeInbound(_ response: ACPJSONRPCResponse, token: UUID) {
    guard inbound[response.id]?.token == token else { return }
    inbound.removeValue(forKey: response.id)
    reply(response)
  }

  private func reply(_ response: ACPJSONRPCResponse) {
    queueMessage(.response(response))
  }

  private func queueMessage(_ message: ACPJSONRPCMessage) {
    guard reason == nil else { return }
    do {
      let frame = try JSONEncoder().encode(message)
      enqueue(.message(frame, nil))
    } catch {
      diagnostic?(.invalidMessage(String(describing: error)))
    }
  }

  private func beginClosing() {
    guard closing == nil else { return }
    let transport = self.transport
    closing = Task {
      await transport.close()
      return await transport.closeInfo()
    }
  }

  private func transportEnded(_ error: (any Error)? = nil) async {
    guard reason == nil else { return }
    beginClosing()
    guard let closing else { return }
    let info = await closing.value
    if reason == nil {
      let terminal: any Error
      if let error = error as? ACPFramingError {
        terminal = ACPError.framing(error)
      } else {
        terminal =
          ACPTransportCloseInfo(
            exitStatus: info.exitStatus, stderrTail: info.stderrTail,
            underlying: info.underlying ?? error.map { String(describing: $0) }
          ).error
      }
      stop(with: terminal)
    }
  }

  private func stop(with error: any Error) {
    reason = error
    requests.removeAll()
    notificationHandlers.removeAll()
    unknownRequest = nil
    unknownNotification = nil
    for handler in closeHandlers { handler(error) }
    closeHandlers.removeAll()
    reader?.cancel()
    reader = nil
    writer?.cancel()
    for entry in pending.values {
      entry.timer?.cancel()
      entry.continuation.resume(throwing: error)
    }
    pending.removeAll()
    for entry in inbound.values { entry.task.cancel() }
    inbound.removeAll()
    for subscriber in subscribers.values { subscriber.finish(throwing: error) }
    subscribers.removeAll()
    for write in writes {
      if case .message(_, let continuation) = write { continuation?.resume(throwing: error) }
    }
    writes = []
    writingNotification?.resume(throwing: error)
    writingNotification = nil
  }

  private static func jsonID(_ id: ACPRequestID) -> ACPJSONValue {
    switch id {
    case .integer(let value): return .int(value)
    case .string(let value): return .string(value)
    case .null: return .null
    }
  }

  private static func requestID(_ value: ACPJSONValue) -> ACPRequestID? {
    switch value {
    case .int(let value): return .integer(value)
    case .string(let value): return .string(value)
    case .null: return .null
    default: return nil
    }
  }

}
