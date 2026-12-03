// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import Synchronization
import Testing

@testable import ACPRuntime

@Suite(.timeLimit(.minutes(1)))
struct ACPRuntimeTests {
  @Test func framingHandlesByteChunksAndLineEndings() throws {
    let source = Data("\r\né\r\n\n{}\n".utf8)
    var codec = ACPStdioFrameCodec(maximumFrameBytes: 2)
    var frames: [Data] = []
    for byte in source { frames += try codec.append(Data([byte])) }
    #expect(frames == [Data("é".utf8), Data("{}".utf8)])
    #expect(try codec.encode(Data("é".utf8)) == Data("é\n".utf8))
    try codec.finish()
    var tooLong = ACPStdioFrameCodec(maximumFrameBytes: 2)
    #expect(throws: ACPFramingError.frameTooLarge(maximumBytes: 2)) {
      try tooLong.append(Data("abc".utf8))
    }
    var invalid = ACPStdioFrameCodec()
    #expect(throws: ACPFramingError.invalidUTF8) {
      try invalid.append(Data([0xFF, 0x0A]))
    }
    #expect(throws: ACPFramingError.embeddedNewline) { try codec.encode(Data("a\r".utf8)) }
    _ = try codec.append(Data("{}".utf8))
    #expect(throws: ACPFramingError.incompleteFrame) { try codec.finish() }
  }

  @Test func requestIdentifiersDistinguishNullFromAbsent() throws {
    let request = try message(#"{"jsonrpc":"2.0","id":null,"method":"example"}"#)
    let notification = try message(#"{"jsonrpc":"2.0","method":"example"}"#)
    guard case .request(let payload) = request, case .notification = notification else {
      Issue.record("Expected explicit null to identify a request")
      return
    }
    #expect(payload.id == .null)
    let encoded = try JSONDecoder().decode(ACPJSONObject.self, from: JSONEncoder().encode(request))
    #expect(encoded["id"] == .null)
    #expect(throws: ACPRPCError.self) { try message("[]") }
  }

  @Test(arguments: [false, true])
  func malformedResponseCompletesUntimedRequest(_ hasBothOutcomes: Bool) async throws {
    let (endpoint, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: endpoint)
    var incoming = peer.makeIncoming().makeAsyncIterator()
    let pending = Task { try await connection.sendRawRequest("untimed", timeout: nil) }
    let request = try await nextRequest(&incoming)
    guard case .integer(let id) = request.id else {
      Issue.record("Expected an integer request ID")
      pending.cancel()
      await connection.close()
      return
    }
    var raw: ACPJSONObject = ["jsonrpc": .string("2.0"), "id": .int(id)]
    if hasBothOutcomes {
      raw["result"] = .bool(true)
      raw["error"] = .object(["code": .int(-1), "message": .string("both")])
    }
    let watchdog = Task {
      do {
        try await Task.sleep(for: .seconds(2))
        pending.cancel()
      } catch {}
    }
    defer { watchdog.cancel() }
    try await peer.send(JSONEncoder().encode(raw))
    do {
      _ = try await pending.value
      Issue.record("Expected invalidResponse")
    } catch ACPError.invalidResponse(let method, let response, _) {
      #expect(method == "untimed")
      #expect(response == .object(raw))
    }
    let following = Task { try await connection.sendRawRequest("next", timeout: .seconds(2)) }
    let next = try await nextRequest(&incoming)
    try await peer.send(
      JSONEncoder().encode(ACPJSONRPCResponse(id: next.id, result: .string("ok"))))
    #expect(try await following.value == .string("ok"))
    await connection.close()
  }

  @Test(arguments: [ACPRequestID.integer(1), .string("overflow")])
  func unrepresentableResultCompletesUntimedRequest(_ id: ACPRequestID) async throws {
    let (endpoint, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: endpoint)
    var incoming = peer.makeIncoming().makeAsyncIterator()
    let pending = Task {
      if case .integer = id {
        return try await connection.sendRawRequest("overflow", timeout: nil)
      }
      return try await connection.sendRawRequest(.init(id: id, method: "overflow"), timeout: nil)
    }
    let request = try await nextRequest(&incoming)
    #expect(request.id == id)
    let wireID = try String(decoding: JSONEncoder().encode(id), as: UTF8.self)
    let text = #"{"jsonrpc":"2.0","id":\#(wireID),"result":1e400}"#
    let frame = Data(text.utf8)
    let decoder = JSONDecoder()
    #expect(try decoder.decode(ACPResponseHeader.self, from: frame).id == id)
    #expect(throws: DecodingError.self) { try decoder.decode(ACPJSONValue.self, from: frame) }
    let hasMethod = Data(#"{"jsonrpc":"2.0","id":\#(wireID),"result":1e400,"method":null}"#.utf8)
    #expect(try decoder.decode(ACPResponseHeader.self, from: hasMethod).id == nil)

    let watchdog = Task {
      do {
        try await Task.sleep(for: .seconds(2))
        pending.cancel()
      } catch {}
    }
    defer { watchdog.cancel() }
    try await peer.send(frame)
    do {
      _ = try await pending.value
      Issue.record("Expected invalidResponse")
    } catch ACPError.invalidResponse(let method, let raw, _) {
      #expect(method == "overflow")
      #expect(raw == .string(text))
    }

    let following = Task { try await connection.sendRawRequest("next", timeout: .seconds(2)) }
    let next = try await nextRequest(&incoming)
    try await peer.send(
      JSONEncoder().encode(ACPJSONRPCResponse(id: next.id, result: .string("ok"))))
    #expect(try await following.value == .string("ok"))
    await connection.close()
  }

  @Test func malformedAndBatchMessagesReplyAndKeepReading() async throws {
    let (endpoint, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: endpoint)
    await connection.registerRawRequest("echo") { $0.params ?? .null }
    await connection.start()
    var incoming = peer.makeIncoming().makeAsyncIterator()
    for (json, code) in [("{", ACPErrorCode.parseError), ("[]", .invalidRequest)] {
      try await peer.send(Data(json.utf8))
      let response = try await nextResponse(&incoming)
      #expect(response.id == .null)
      guard case .failure(let error) = response.outcome else {
        Issue.record("Expected an error response")
        continue
      }
      #expect(error.code == code)
    }
    try await peer.send(
      Data(#"{"jsonrpc":"2.0","id":null,"method":"echo","params":{"ok":true}}"#.utf8))
    let response = try await nextResponse(&incoming)
    #expect(response.id == .null)
    #expect(try response.outcome.get() == .object(["ok": .bool(true)]))
    await connection.close()
  }

  @Test func reentrantCallsAndNotificationOrdering() async throws {
    let (local, remote) = ACPInMemoryTransport.makePair()
    let client = ACPConnection(transport: local)
    let server = ACPConnection(transport: remote)
    let notifications = Mutex<[ACPJSONValue]>([])
    await client.registerRawNotification("progress") { notice in
      notifications.withLock { $0.append(notice.params ?? .null) }
    }
    await client.registerRawRequest("reverse") { request in request.params ?? .null }
    await server.registerRawRequest("outer") { request in
      let inner = try await server.sendRawRequest(
        "reverse", params: request.params, timeout: .seconds(2))
      try await server.sendRawNotification("progress", params: .int(1))
      try await server.sendRawNotification("progress", params: .int(2))
      return inner
    }
    await server.start()
    let result = try await client.sendRawRequest(
      "outer", params: .string("payload"), timeout: .seconds(2))
    #expect(result == .string("payload"))
    #expect(notifications.withLock { $0 } == [.int(1), .int(2)])
    await client.close()
    await server.close()
  }

  @Test func cancelledQueuedRequestNeverWrites() async throws {
    let (local, peer) = ACPInMemoryTransport.makePair()
    let transport = GatedTransport(local)
    let connection = ACPConnection(transport: transport)
    var starts = transport.starts.stream.makeAsyncIterator()
    let first = Task { try await connection.sendRawNotification("blocking") }
    _ = await starts.next()

    let entered = AsyncStream<Void>.makeStream()
    var registration = entered.stream.makeAsyncIterator()
    let request = Task {
      try await connection.sendAfterSignalling("cancelled", entered.continuation)
    }
    _ = await registration.next()
    // The actor hop places cancellation after the request has registered behind the blocked write.
    await connection.start()
    request.cancel()
    await #expect(throws: CancellationError.self) { try await request.value }

    await transport.gate.open()
    try await first.value
    try await connection.sendRawNotification("following")
    var incoming = peer.makeIncoming().makeAsyncIterator()
    let firstFrame = try #require(try await incoming.next())
    let secondFrame = try #require(try await incoming.next())
    guard case .notification(let firstNotice) = try message(firstFrame),
      case .notification(let secondNotice) = try message(secondFrame)
    else {
      Issue.record("The cancelled request appeared on the wire")
      await connection.close()
      return
    }
    #expect(firstNotice.method == "blocking")
    #expect(secondNotice.method == "following")
    await connection.close()
  }

  @Test func cancellationAfterWriteNotifiesPeerOnce() async throws {
    let (local, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: local)
    var incoming = peer.makeIncoming().makeAsyncIterator()
    let work = Task { try await connection.sendRawRequest("wait") }
    let id = try await nextRequest(&incoming).id
    work.cancel()
    await #expect(throws: CancellationError.self) { try await work.value }
    let cancel = try await nextNotice(&incoming)
    #expect(cancel.method == "$/cancel_request")
    #expect(cancel.params == .object(["requestId": .int(try #require(integer(id)))]))
    try await connection.sendRawNotification("following")
    #expect(try await nextNotice(&incoming).method == "following")
    await connection.close()
  }

  @Test func peerCancellationReturnsErrorAndCancelsHandler() async throws {
    let (local, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: local)
    let ready = AsyncStream<Void>.makeStream()
    let cancelled = AsyncStream<Void>.makeStream()
    await connection.registerRawRequest("long-running") { _ in
      ready.continuation.yield(())
      do {
        try await Task.sleep(for: .seconds(30))
        return .null
      } catch {
        cancelled.continuation.yield(())
        throw error
      }
    }
    await connection.registerRawRequest("echo") { $0.params ?? .null }
    await connection.start()
    var incoming = peer.makeIncoming().makeAsyncIterator()
    var started = ready.stream.makeAsyncIterator()
    var observedCancellation = cancelled.stream.makeAsyncIterator()
    try await peer.send(Data(#"{"jsonrpc":"2.0","id":"r","method":"long-running"}"#.utf8))
    _ = await started.next()
    try await peer.send(
      Data(#"{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":"r"}}"#.utf8))
    let response = try await nextResponse(&incoming)
    _ = await observedCancellation.next()
    guard case .failure(let error) = response.outcome else {
      Issue.record("Expected a cancellation error")
      await connection.close()
      return
    }
    #expect(response.id == .string("r"))
    #expect(error.code == .requestCancelled)
    try await peer.send(
      Data(#"{"jsonrpc":"2.0","id":2,"method":"echo","params":{"value":true}}"#.utf8))
    #expect(try await nextResponse(&incoming).id == .integer(2))
    await connection.close()
  }

  @Test func timeoutCancelsTheWrittenRequest() async throws {
    let (local, peer) = ACPInMemoryTransport.makePair()
    let connection = ACPConnection(transport: local)
    var incoming = peer.makeIncoming().makeAsyncIterator()
    let work = Task { try await connection.sendRawRequest("slow", timeout: .milliseconds(150)) }
    let request = try await nextRequest(&incoming)
    do {
      _ = try await work.value
      Issue.record("Expected a request timeout")
    } catch ACPError.requestTimedOut(let method, let id) {
      #expect(method == "slow")
      #expect(id == request.id)
    }
    #expect(try await nextNotice(&incoming).method == "$/cancel_request")
    await connection.close()
  }

  @Test func subscribersHaveIndependentBacklogs() async throws {
    let (local, remote) = ACPInMemoryTransport.makePair()
    let client = ACPConnection(transport: local)
    let server = ACPConnection(transport: remote)
    let stalled = await client.notifications(
      buffering: .init(maximumMessages: 1, maximumBytes: 4_096))
    let healthy = await client.notifications(
      buffering: .init(maximumMessages: 8, maximumBytes: 4_096))
    await server.registerRawRequest("send-notifications") { _ in
      try await server.sendRawNotification("progress", params: .int(1))
      try await server.sendRawNotification("progress", params: .int(2))
      return .string("complete")
    }
    await server.start()
    let value = try await client.sendRawRequest("send-notifications", timeout: .seconds(2))
    #expect(value == .string("complete"))
    var stalledReader = stalled.makeAsyncIterator()
    do {
      _ = try await stalledReader.next()
      Issue.record("Expected a subscriber backlog error")
    } catch ACPError.subscriberOverflow {}
    var healthyReader = healthy.makeAsyncIterator()
    #expect(try await healthyReader.next()?.params == .int(1))
    #expect(try await healthyReader.next()?.params == .int(2))
    await client.close()
    await server.close()
  }

  @Test func channelEnforcesByteLimitAndPreservesOrderedHandoff() async throws {
    let limited = ACPAsyncThrowingChannel<Int>(
      buffering: .init(maximumMessages: 8, maximumBytes: 3))
    #expect(limited.yield(1, wireBytes: 2))
    #expect(!limited.yield(2, wireBytes: 2))
    var failed = limited.stream().makeAsyncIterator()
    do {
      _ = try await failed.next()
      Issue.record("Expected byte overflow")
    } catch ACPError.subscriberOverflow {}

    let channel = ACPAsyncThrowingChannel<Int>(
      buffering: .init(maximumMessages: 2, maximumBytes: 2))
    #expect(channel.yield(1, wireBytes: 1))
    #expect(channel.yield(2, wireBytes: 1))
    channel.finish()
    var reader = channel.stream().makeAsyncIterator()
    #expect(try await reader.next() == 1)
    #expect(try await reader.next() == 2)
    #expect(try await reader.next() == nil)
  }

  @Test func concurrentCloseIsIdempotentAndRejectsFutureWrites() async throws {
    let (local, _) = ACPInMemoryTransport.makePair()
    let transport = GatedTransport(local)
    let connection = ACPConnection(transport: transport)
    await withTaskGroup(of: Void.self) { tasks in
      for _ in 0..<8 { tasks.addTask { await connection.close() } }
    }
    #expect(transport.closeCount.withLock { $0 } == 1)
    do {
      try await connection.sendRawNotification("closed")
      Issue.record("Expected sends after close to fail")
    } catch ACPError.transportClosed {}
    do {
      _ = try await connection.sendRawRequest("closed")
      Issue.record("Expected requests after close to fail")
    } catch ACPError.transportClosed {}
  }

  @Test func typedDispatchReportsParametersAndUnknownResponses() async throws {
    let (local, peer) = ACPInMemoryTransport.makePair()
    let diagnostics = Mutex<[ACPConnectionDiagnostic]>([])
    let connection = ACPConnection(
      transport: local,
      diagnostic: { event in
        diagnostics.withLock { $0.append(event) }
      })
    await connection.registerRequest(Echo.self) { $0 }
    await connection.start()
    var incoming = peer.makeIncoming().makeAsyncIterator()
    try await peer.send(Data(#"{"jsonrpc":"2.0","id":99,"result":{}}"#.utf8))
    try await peer.send(Data(#"{"jsonrpc":"2.0","id":1,"method":"typed","params":{}}"#.utf8))
    let invalid = try await nextResponse(&incoming)
    guard case .failure(let rpcError) = invalid.outcome else {
      Issue.record("Expected invalid request parameters")
      await connection.close()
      return
    }
    #expect(rpcError.code == .invalidParams)
    #expect(rpcError.data != nil)
    try await peer.send(Data(#"{"jsonrpc":"2.0","id":2,"method":"unhandled"}"#.utf8))
    guard case .failure(let unhandled) = try await nextResponse(&incoming).outcome else {
      Issue.record("Expected an unhandled request error")
      await connection.close()
      return
    }
    #expect(unhandled.code == .methodNotFound)
    await connection.setUnknownRequestHandler { .string($0.method.rawValue) }
    try await peer.send(Data(#"{"jsonrpc":"2.0","id":3,"method":"unhandled"}"#.utf8))
    #expect(try await nextResponse(&incoming).outcome.get() == .string("unhandled"))
    let observed = diagnostics.withLock { $0 }
    #expect(
      observed.contains { if case .unknownResponseID(.integer(99)) = $0 { true } else { false } })
    #expect(
      observed.contains {
        if case .invalidParameters(method: "typed", _) = $0 { true } else { false }
      })
    await connection.close()
  }
}

private struct Echo: ACPRequest, Codable {
  typealias Response = Echo
  static let method: ACPMethod = "typed"
  let value: Int
}

extension ACPConnection {
  fileprivate func sendAfterSignalling(
    _ method: ACPMethod, _ started: AsyncStream<Void>.Continuation
  ) async throws -> ACPJSONValue {
    started.yield(())
    return try await sendRawRequest(method)
  }
}

private actor Gate {
  private var opened = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    if !opened {
      await withCheckedContinuation { waiting.append($0) }
    }
  }

  func open() {
    opened = true
    for continuation in waiting { continuation.resume() }
    waiting.removeAll()
  }
}

private final class GatedTransport: ACPMessageTransport {
  private let transport: ACPInMemoryTransport
  let gate = Gate()
  let starts = AsyncStream<Data>.makeStream()
  let closeCount = Mutex(0)

  init(_ transport: ACPInMemoryTransport) {
    self.transport = transport
  }

  func makeIncoming() -> AsyncThrowingStream<Data, any Error> {
    transport.makeIncoming()
  }

  func send(_ frame: Data) async throws {
    starts.continuation.yield(frame)
    await gate.wait()
    try await transport.send(frame)
  }

  func close() async {
    closeCount.withLock { $0 += 1 }
    await gate.open()
    await transport.close()
  }
}

private typealias Incoming = AsyncThrowingStream<Data, any Error>.Iterator

private func integer(_ id: ACPRequestID) -> Int64? {
  if case .integer(let value) = id { return value }
  return nil
}

private func message(_ json: String) throws -> ACPJSONRPCMessage { try message(Data(json.utf8)) }

private func message(_ bytes: Data) throws -> ACPJSONRPCMessage {
  try JSONDecoder().decode(ACPJSONRPCMessage.self, from: bytes)
}

private func nextResponse(_ incoming: inout Incoming) async throws -> ACPJSONRPCResponse {
  let frame = try #require(try await incoming.next())
  guard case .response(let response) = try message(frame) else {
    throw TestWireError.unexpectedMessage
  }
  return response
}

private func nextRequest(_ incoming: inout Incoming) async throws -> ACPJSONRPCRequest {
  let frame = try #require(try await incoming.next())
  guard case .request(let request) = try message(frame) else {
    throw TestWireError.unexpectedMessage
  }
  return request
}

private func nextNotice(_ incoming: inout Incoming) async throws -> ACPJSONRPCNotification {
  let frame = try #require(try await incoming.next())
  guard case .notification(let notification) = try message(frame) else {
    throw TestWireError.unexpectedMessage
  }
  return notification
}

private enum TestWireError: Error {
  case unexpectedMessage
}
