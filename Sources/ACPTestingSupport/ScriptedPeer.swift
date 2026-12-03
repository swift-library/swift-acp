// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPRuntime
import Foundation
import Synchronization

/// One observed JSON-RPC payload and its direction relative to a scripted peer.
public struct ACPRecordedFrame: Sendable, Hashable {
  /// The direction of a payload relative to the recorder.
  public enum Direction: Sendable, Hashable {
    /// The peer received the frame.
    case incoming
    /// The peer sent the frame.
    case outgoing
  }

  /// The direction of this payload.
  public let direction: Direction
  /// The original UTF-8 bytes without a framing delimiter.
  public let bytes: Data
  /// The decoded message, when the bytes contain a JSON-RPC envelope.
  public let message: ACPJSONRPCMessage?

  /// Records a payload and attempts to decode the envelope.
  public init(direction: Direction, bytes: Data) {
    self.direction = direction
    self.bytes = bytes
    message = try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: bytes)
  }
}

/// A failed expectation in a scripted ACP exchange.
public enum ACPScriptError: Error, Sendable {
  /// The transport ended before the expected frame arrived.
  case endOfStream
  /// The next frame did not match the requested wire operation.
  case unexpectedFrame(expected: String, received: ACPRecordedFrame)
}

/// A peer for writing ordered wire-level tests without a test framework dependency.
public final class ACPScriptedPeer: Sendable {
  private let transport: any ACPMessageTransport
  private let log = Mutex<[ACPRecordedFrame]>([])
  private let incoming = ACPAsyncThrowingChannel<ACPRecordedFrame>()
  private let reader = Mutex<Task<Void, Never>?>(nil)

  /// Connects a scripted peer to an existing message transport.
  public init(transport: any ACPMessageTransport) {
    self.transport = transport
    let stream = transport.makeIncoming()
    reader.withLock { reader in
      reader = Task { [weak self] in
        do {
          for try await bytes in stream {
            guard let self else { return }
            let frame = self.record(.incoming, bytes: bytes)
            self.incoming.yield(frame, wireBytes: bytes.count)
          }
          self?.incoming.finish()
        } catch { self?.incoming.finish(throwing: error) }
      }
    }
  }

  deinit { reader.withLock { $0?.cancel() } }

  /// Returns an in-memory endpoint and its connected scripted peer.
  public static func makePair() -> (transport: ACPInMemoryTransport, peer: ACPScriptedPeer) {
    let (transport, remote) = ACPInMemoryTransport.makePair()
    return (transport, ACPScriptedPeer(transport: remote))
  }

  /// Returns the frames recorded so far, in observation order.
  public var recordedFrames: [ACPRecordedFrame] { log.withLock { $0 } }

  /// Sends raw bytes, including malformed envelopes for negative tests.
  public func send(_ bytes: Data) async throws {
    _ = record(.outgoing, bytes: bytes)
    try await transport.send(bytes)
  }

  /// Encodes and sends a JSON-RPC message.
  public func send(_ message: ACPJSONRPCMessage) async throws {
    try await send(JSONEncoder().encode(message))
  }

  /// Replies to a request with the specified raw result.
  public func reply(to request: ACPJSONRPCRequest, result: ACPJSONValue) async throws {
    try await send(.response(.init(id: request.id, result: result)))
  }

  /// Replies to a request with a JSON-RPC error.
  public func reply(to request: ACPJSONRPCRequest, error: ACPRPCError) async throws {
    try await send(.response(.init(id: request.id, error: error)))
  }

  /// Receives the next frame, failing if the transport has ended.
  public func nextFrame() async throws -> ACPRecordedFrame {
    var frames = incoming.stream().makeAsyncIterator()
    guard let frame = try await frames.next() else { throw ACPScriptError.endOfStream }
    return frame
  }

  /// Receives the next frame and checks that it is the requested method invocation.
  public func expectRequest(_ method: ACPMethod) async throws -> ACPJSONRPCRequest {
    let frame = try await nextFrame()
    guard case .request(let request) = frame.message, request.method == method else {
      throw ACPScriptError.unexpectedFrame(expected: "request \(method.rawValue)", received: frame)
    }
    return request
  }

  /// Receives the next frame and checks that it is the requested notification.
  public func expectNotification(_ method: ACPMethod) async throws -> ACPJSONRPCNotification {
    let frame = try await nextFrame()
    guard case .notification(let notification) = frame.message, notification.method == method else {
      throw ACPScriptError.unexpectedFrame(
        expected: "notification \(method.rawValue)", received: frame)
    }
    return notification
  }

  /// Receives the next frame and checks the response identifier.
  public func expectResponse(_ id: ACPRequestID) async throws -> ACPJSONRPCResponse {
    let frame = try await nextFrame()
    guard case .response(let response) = frame.message, response.id == id else {
      throw ACPScriptError.unexpectedFrame(expected: "response \(id)", received: frame)
    }
    return response
  }

  /// Closes the peer and releases the incoming consumer.
  public func close() async {
    incoming.finish()
    reader.withLock { $0?.cancel() }
    await transport.close()
  }

  private func record(_ direction: ACPRecordedFrame.Direction, bytes: Data) -> ACPRecordedFrame {
    let frame = ACPRecordedFrame(direction: direction, bytes: bytes)
    log.withLock { $0.append(frame) }
    return frame
  }
}
