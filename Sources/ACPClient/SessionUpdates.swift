// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPRuntime
import Foundation
import Synchronization

final class SessionUpdates<Update: Sendable>: Sendable {
  private struct Subscription {
    let filter: ACPSessionID?
    let channel: ACPAsyncThrowingChannel<Update>
  }

  private struct State {
    var subscriptions: [UUID: Subscription] = [:]
    var failure: (any Error)?
  }

  private let state = Mutex(State())

  func subscribe(
    _ session: ACPSessionID?, buffering: ACPNotificationBuffering
  ) -> AsyncThrowingStream<Update, any Error> {
    let id = UUID()
    let channel = ACPAsyncThrowingChannel<Update>(buffering: buffering)
    let failure = state.withLock { state -> (any Error)? in
      if let failure = state.failure { return failure }
      state.subscriptions[id] = Subscription(filter: session, channel: channel)
      return nil
    }
    if let failure { channel.finish(throwing: failure) }
    return channel.stream { [weak self] in self?.remove(id) }
  }

  func publish(_ update: Update, sessionID: ACPSessionID, bytes: Int) {
    let snapshot = state.withLock { $0.subscriptions }
    for (id, subscription) in snapshot
    where subscription.filter == nil || subscription.filter == sessionID {
      if !subscription.channel.yield(update, wireBytes: bytes) { remove(id) }
    }
  }

  func finish(_ error: any Error) {
    let subscriptions = state.withLock { state in
      state.failure = error
      let subscriptions = state.subscriptions
      state.subscriptions.removeAll()
      return subscriptions
    }
    for subscription in subscriptions.values { subscription.channel.finish(throwing: error) }
  }

  private func remove(_ id: UUID) {
    _ = state.withLock { $0.subscriptions.removeValue(forKey: id) }
  }
}
