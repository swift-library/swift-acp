// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Synchronization

/// The backlog limits for one notification subscriber.
public struct ACPNotificationBuffering: Sendable, Hashable {
  /// The maximum number of messages waiting to be consumed.
  public let maximumMessages: Int
  /// The maximum total wire bytes of messages waiting to be consumed.
  public let maximumBytes: Int

  /// Sets nonnegative limits. A zero limit allows handoff to a waiting consumer only.
  public init(maximumMessages: Int = 256, maximumBytes: Int = 16 * 1024 * 1024) {
    precondition(maximumMessages >= 0 && maximumBytes >= 0)
    self.maximumMessages = maximumMessages
    self.maximumBytes = maximumBytes
  }
}

/// A bounded, single-consumer channel with nonblocking producers.
public final class ACPAsyncThrowingChannel<Element: Sendable>: Sendable {
  private typealias Waiter = CheckedContinuation<Element?, any Error>

  private struct Entry {
    let element: Element
    let bytes: Int
  }

  private struct State {
    var buffer: ArraySlice<Entry> = []
    var bytes = 0
    var waiter: Waiter?
    var terminal: Result<Void, any Error>?
  }

  // The unfolding stream retains this token only while its storage is in use.
  private final class Lifetime: Sendable {
    private let onTermination: @Sendable () -> Void
    private let terminated = Mutex(false)

    init(_ onTermination: @escaping @Sendable () -> Void) {
      self.onTermination = onTermination
    }

    deinit { terminate() }

    func terminate() {
      let shouldNotify = terminated.withLock { done in
        let first = !done
        done = true
        return first
      }
      if shouldNotify { onTermination() }
    }
  }

  private let state = Mutex(State())
  private let buffering: ACPNotificationBuffering

  /// Creates a channel with independent message-count and byte-count limits.
  public init(buffering: ACPNotificationBuffering = .init()) {
    self.buffering = buffering
  }

  /// Delivers or buffers an element. On overflow, fails this channel and returns false.
  @discardableResult
  public func yield(_ element: Element, wireBytes: Int) -> Bool {
    precondition(wireBytes >= 0)
    let (accepted, waiter) = state.withLock { state -> (Bool, Waiter?) in
      guard state.terminal == nil else { return (false, nil) }
      if let waiter = state.waiter {
        state.waiter = nil
        return (true, waiter)
      }
      guard state.buffer.count < buffering.maximumMessages,
        wireBytes <= buffering.maximumBytes - state.bytes
      else {
        state.terminal = .failure(ACPError.subscriberOverflow)
        state.buffer = []
        state.bytes = 0
        return (false, nil)
      }
      state.buffer.append(Entry(element: element, bytes: wireBytes))
      state.bytes += wireBytes
      return (true, nil)
    }
    waiter?.resume(returning: element)
    return accepted
  }

  /// Finishes the channel, allowing the consumer to drain any buffered elements first.
  public func finish(throwing error: (any Error)? = nil) {
    let waiter = state.withLock { state -> Waiter? in
      guard state.terminal == nil else { return nil }
      state.terminal = error.map { .failure($0) } ?? .success(())
      defer { state.waiter = nil }
      return state.waiter
    }
    if let error {
      waiter?.resume(throwing: error)
    } else {
      waiter?.resume(returning: nil)
    }
  }

  /// Creates the stream for one consumer. Termination also runs the cleanup callback.
  public func stream(
    onTermination: @escaping @Sendable () -> Void = {}
  ) -> AsyncThrowingStream<Element, any Error> {
    let lifetime = Lifetime(onTermination)
    return AsyncThrowingStream(unfolding: {
      defer { withExtendedLifetime(lifetime) {} }
      do {
        let element = try await self.next()
        if element == nil { lifetime.terminate() }
        return element
      } catch {
        lifetime.terminate()
        throw error
      }
    })
  }

  private func next() async throws -> Element? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (waiter: Waiter) in
        let result = state.withLock { state -> Result<Element?, any Error>? in
          if Task.isCancelled { return .failure(CancellationError()) }
          if let entry = state.buffer.popFirst() {
            state.bytes -= entry.bytes
            // ArraySlice retains its backing buffer, including consumed elements.
            if state.buffer.isEmpty {
              state.buffer = []
            } else if state.buffer.startIndex >= state.buffer.count {
              state.buffer = ArraySlice(Array(state.buffer))
            }
            return .success(entry.element)
          }
          if let terminal = state.terminal { return terminal.map { nil } }
          precondition(state.waiter == nil, "An ACP channel supports one consumer")
          state.waiter = waiter
          return nil
        }
        if let result { waiter.resume(with: result) }
      }
    } onCancel: {
      self.finish()
    }
  }
}
