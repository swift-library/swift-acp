// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import Synchronization

/// Terminal information reported by a message transport.
public struct ACPTransportCloseInfo: Sendable, Equatable {
  /// The process exit status, when applicable and available.
  public let exitStatus: Int32?
  /// A retained tail of diagnostic output, if available.
  public let stderrTail: String?
  /// The underlying transport failure, if available.
  public let underlying: String?

  /// Creates terminal information with any available transport details.
  public init(exitStatus: Int32? = nil, stderrTail: String? = nil, underlying: String? = nil) {
    self.exitStatus = exitStatus
    self.stderrTail = stderrTail
    self.underlying = underlying
  }

  var error: ACPError {
    .transportClosed(exitStatus: exitStatus, stderrTail: stderrTail, underlying: underlying)
  }
}

/// A bidirectional transport for complete JSON message payloads.
public protocol ACPMessageTransport: Sendable {
  /// Provides the single incoming stream, in wire order and without framing delimiters.
  func makeIncoming() -> AsyncThrowingStream<Data, any Error>
  /// Sends one complete payload or throws if it cannot be written.
  func send(_ frame: Data) async throws
  /// Closes the transport and terminates its incoming stream. Repeated calls are safe.
  func close() async
  /// Provides terminal status when available.
  func closeInfo() async -> ACPTransportCloseInfo
}

extension ACPMessageTransport {
  /// Returns empty terminal information for transports without diagnostic details.
  public func closeInfo() async -> ACPTransportCloseInfo { ACPTransportCloseInfo() }
}

/// One endpoint of an in-process duplex transport.
public struct ACPInMemoryTransport: ACPMessageTransport {
  private typealias Stream = AsyncThrowingStream<Data, any Error>

  private final class Pair: Sendable {
    let streams = [Stream.makeStream(), Stream.makeStream()]
    let closed = Mutex(false)
  }

  private let pair: Pair
  private let side: Int

  /// Creates two connected endpoints. Closing either endpoint terminates both incoming streams.
  public static func makePair() -> (ACPInMemoryTransport, ACPInMemoryTransport) {
    let pair = Pair()
    return (Self(pair: pair, side: 0), Self(pair: pair, side: 1))
  }

  /// Returns this endpoint's incoming stream for a single consumer.
  public func makeIncoming() -> AsyncThrowingStream<Data, any Error> {
    pair.streams[side].stream
  }

  /// Delivers the payload to the peer or throws after the pair has closed.
  public func send(_ frame: Data) async throws {
    try pair.closed.withLock { closed in
      guard !closed else { throw ACPTransportCloseInfo().error }
      if case .terminated = pair.streams[1 - side].continuation.yield(frame) {
        throw ACPTransportCloseInfo().error
      }
    }
  }

  /// Closes both ends of the in-memory connection.
  public func close() async {
    let shouldFinish = pair.closed.withLock { closed in
      let shouldFinish = !closed
      closed = true
      return shouldFinish
    }
    if shouldFinish {
      for stream in pair.streams { stream.continuation.finish() }
    }
  }
}

/// A failure in the ACP connection, transport, or request lifecycle.
public enum ACPError: Error, Sendable {
  /// The peer returned a JSON-RPC error.
  case rpc(ACPRPCError)
  /// The response payload could not be decoded as the requested response type.
  case invalidResponse(method: ACPMethod, raw: ACPJSONValue, underlying: String)
  /// The connection has not completed initialization.
  case notInitialized
  /// The connection has already completed initialization.
  case alreadyInitialized
  /// The negotiated version is unsupported.
  case unsupportedProtocolVersion(requested: ACPProtocolVersion, negotiated: ACPProtocolVersion)
  /// The peer does not support a required capability.
  case capabilityUnsupported(String)
  /// No response arrived within the request's time limit.
  case requestTimedOut(method: ACPMethod, requestID: ACPRequestID)
  /// The transport has ended and cannot send or receive further messages.
  case transportClosed(exitStatus: Int32?, stderrTail: String?, underlying: String?)
  /// The transport could not encode or decode message framing.
  case framing(ACPFramingError)
  /// A subscriber exceeded its configured buffering limit.
  case subscriberOverflow
}
