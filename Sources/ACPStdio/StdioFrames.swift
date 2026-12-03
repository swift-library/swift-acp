// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import ACPRuntime
  import Foundation
  import Synchronization

  final class StdioFrames: Sendable {
    private struct State {
      var codec: ACPStdioFrameCodec
      var ended = false
    }

    private let state: Mutex<State>
    let incoming = AsyncThrowingStream<Data, any Error>.makeStream()
    let maximumFrameBytes: Int

    init(maximumFrameBytes: Int) {
      self.maximumFrameBytes = maximumFrameBytes
      state = Mutex(State(codec: .init(maximumFrameBytes: maximumFrameBytes)))
    }

    var ended: Bool { state.withLock { $0.ended } }

    func receive(_ chunk: Data) {
      do {
        let frames = try state.withLock { state in
          state.ended ? [] : try state.codec.append(chunk)
        }
        for frame in frames { incoming.continuation.yield(frame) }
      } catch {
        finish(error)
      }
    }

    func finish(_ cause: (any Error)? = nil) {
      let result = state.withLock { state -> (Bool, (any Error)?) in
        if state.ended { return (false, nil) }
        state.ended = true
        if let cause { return (true, cause) }
        do {
          try state.codec.finish()
          return (true, nil)
        } catch { return (true, error) }
      }
      if result.0 { incoming.continuation.finish(throwing: result.1) }
    }

    func encode(_ frame: Data) throws -> Data {
      try ACPStdioFrameCodec(maximumFrameBytes: maximumFrameBytes).encode(frame)
    }
  }

  final class StderrTail: Sendable {
    private struct Ring {
      var bytes = [UInt8](repeating: 0, count: 64 * 1024)
      var end = 0
      var count = 0

      mutating func append(_ chunk: Data) {
        for byte in chunk.suffix(bytes.count) {
          bytes[end] = byte
          end += 1
          if end == bytes.count { end = 0 }
          count = min(count + 1, bytes.count)
        }
      }

      func text() -> String? {
        guard count > 0 else { return nil }
        let start = end - count
        if start >= 0 { return String(decoding: bytes[start..<end], as: UTF8.self) }
        return String(decoding: bytes.suffix(-start) + bytes.prefix(end), as: UTF8.self)
      }
    }

    private let ring = Mutex(Ring())

    func append(_ chunk: Data) { ring.withLock { $0.append(chunk) } }

    func text() -> String? { ring.withLock { $0.text() } }
  }
#endif
