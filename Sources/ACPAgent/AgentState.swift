// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPRuntime
import Synchronization

final class AgentState: Sendable {
  private enum Phase {
    case uninitialized
    case initializing
    case initialized(ACPJSONValue)
    case closed
  }

  private struct State {
    var phase: Phase = .uninitialized
    var turns: [ACPSessionID: AgentTurn] = [:]
  }

  private let storage = Mutex(State())

  func beginInitialization() throws {
    try storage.withLock { state in
      guard case .uninitialized = state.phase else {
        if case .closed = state.phase { throw ACPWire.closed }
        throw ACPRPCError(code: .invalidRequest, message: "Already initialized")
      }
      state.phase = .initializing
    }
  }

  func initialized(_ capabilities: ACPJSONValue) throws {
    try storage.withLock { state in
      guard case .initializing = state.phase else { throw ACPWire.closed }
      state.phase = .initialized(capabilities)
    }
  }

  func resetInitialization() {
    storage.withLock { state in
      if case .initializing = state.phase { state.phase = .uninitialized }
    }
  }

  func capabilities() throws -> ACPJSONValue {
    try storage.withLock { state in
      switch state.phase {
      case .initialized(let capabilities): return capabilities
      case .closed: throw ACPWire.closed
      default: throw ACPError.notInitialized
      }
    }
  }

  func beginTurn(_ session: ACPSessionID) throws -> AgentTurn {
    try storage.withLock { state in
      guard case .initialized = state.phase else {
        throw ACPRPCError(code: .invalidRequest, message: "Initialize first")
      }
      guard state.turns[session] == nil else {
        throw ACPRPCError(code: .invalidRequest, message: "Session already has an active prompt")
      }
      let turn = AgentTurn()
      state.turns[session] = turn
      return turn
    }
  }

  func finishTurn(_ session: ACPSessionID, _ turn: AgentTurn) {
    storage.withLock { state in
      if state.turns[session] === turn { state.turns.removeValue(forKey: session) }
    }
  }

  func cancelTurn(_ session: ACPSessionID) {
    let turn = storage.withLock { $0.turns[session] }
    turn?.cancel()
  }

  func close() {
    let active = storage.withLock { state in
      state.phase = .closed
      let active = Array(state.turns.values)
      state.turns.removeAll()
      return active
    }
    for turn in active { turn.cancel() }
  }
}

final class AgentTurn: Sendable {
  private struct State {
    var cancelled = false
    var signal: (@Sendable () -> Void)?
  }

  private let storage = Mutex(State())

  func cancel() {
    let signal = storage.withLock { state in
      state.cancelled = true
      return state.signal
    }
    signal?()
  }

  func run<Value: Sendable>(
    cancelled: @Sendable () -> Value, handle: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    if storage.withLock({ $0.cancelled }) { return cancelled() }
    let task = Task {
      try Task.checkCancellation()
      return try await handle()
    }
    let alreadyCancelled = storage.withLock { state in
      state.signal = { task.cancel() }
      return state.cancelled
    }
    if alreadyCancelled { task.cancel() }
    let result = await withTaskCancellationHandler {
      await task.result
    } onCancel: {
      task.cancel()
    }
    let wasCancelled = storage.withLock { state in
      state.signal = nil
      return state.cancelled
    }
    return try wasCancelled ? cancelled() : result.get()
  }
}
