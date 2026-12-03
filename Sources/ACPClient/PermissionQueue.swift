// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPRuntime
import Foundation
import Synchronization

final class PermissionQueue: Sendable {
  private typealias Answer = Result<ACPJSONValue, any Error>

  private struct Job: Sendable {
    let requestID: ACPRequestID
    let run: ACPConnection.PreparedRequest
    let cancelled: ACPJSONValue
    let answer: AsyncStream<Answer>.Continuation
  }

  private struct Session {
    var active: UUID?
    var task: Task<Void, Never>?
    var queued: [UUID] = []
  }

  private struct State {
    var sessions: [ACPSessionID: Session] = [:]
    var jobs: [UUID: Job] = [:]
    var closed = false
  }

  private let state = Mutex(State())

  func enqueue(
    sessionID: ACPSessionID, requestID: ACPRequestID, cancelled: ACPJSONValue,
    run: @escaping ACPConnection.PreparedRequest
  ) -> ACPConnection.PreparedRequest {
    let token = UUID()
    let stream = AsyncStream<Answer>.makeStream(bufferingPolicy: .bufferingOldest(1))
    let job = Job(requestID: requestID, run: run, cancelled: cancelled, answer: stream.continuation)
    let queued = state.withLock { state in
      guard !state.closed else { return false }
      state.jobs[token] = job
      var session = state.sessions[sessionID] ?? Session()
      session.queued.append(token)
      state.sessions[sessionID] = session
      startNext(for: sessionID, state: &state)
      return true
    }
    if !queued { resolve(job, with: .failure(ACPWire.closed)) }
    return {
      try await withTaskCancellationHandler {
        var reader = stream.stream.makeAsyncIterator()
        guard let answer = await reader.next() else { throw CancellationError() }
        return try answer.get()
      } onCancel: {
        self.cancel(sessionID: sessionID, token: token)
      }
    }
  }

  func cancel(sessionID: ACPSessionID) -> [ACPJSONRPCResponse] {
    let (jobs, task) = state.withLock { state -> ([Job], Task<Void, Never>?) in
      guard var session = state.sessions[sessionID] else { return ([], nil) }
      let tokens = session.queued + (session.active.map { [$0] } ?? [])
      session.queued.removeAll()
      state.sessions[sessionID] = session
      return (tokens.compactMap { state.jobs.removeValue(forKey: $0) }, session.task)
    }
    for job in jobs { resolve(job, with: .success(job.cancelled)) }
    task?.cancel()
    return jobs.map { ACPJSONRPCResponse(id: $0.requestID, result: $0.cancelled) }
  }

  func close() {
    let (jobs, tasks) = state.withLock { state in
      state.closed = true
      let jobs = Array(state.jobs.values)
      let tasks = state.sessions.values.compactMap(\.task)
      state.jobs.removeAll()
      state.sessions.removeAll()
      return (jobs, tasks)
    }
    for job in jobs { resolve(job, with: .failure(ACPWire.closed)) }
    for task in tasks { task.cancel() }
  }

  private func cancel(sessionID: ACPSessionID, token: UUID) {
    let (job, task) = state.withLock { state -> (Job?, Task<Void, Never>?) in
      guard var session = state.sessions[sessionID] else { return (nil, nil) }
      let job = state.jobs.removeValue(forKey: token)
      if session.active == token { return (job, session.task) }
      session.queued.removeAll { $0 == token }
      state.sessions[sessionID] = session
      return (job, nil)
    }
    if let job { resolve(job, with: .failure(CancellationError())) }
    task?.cancel()
  }

  private func startNext(for sessionID: ACPSessionID, state: inout State) {
    guard var session = state.sessions[sessionID], session.active == nil else { return }
    guard !session.queued.isEmpty else {
      state.sessions.removeValue(forKey: sessionID)
      return
    }
    let token = session.queued.removeFirst()
    guard let job = state.jobs[token] else { preconditionFailure("Missing queued permission") }
    session.active = token
    session.task = Task.detached { [weak self] in
      let result: Answer
      do {
        try Task.checkCancellation()
        result = .success(try await job.run())
      } catch {
        result = .failure(error)
      }
      self?.finished(sessionID: sessionID, token: token, result: result)
    }
    state.sessions[sessionID] = session
  }

  private func finished(sessionID: ACPSessionID, token: UUID, result: Answer) {
    let job = state.withLock { state -> Job? in
      guard var session = state.sessions[sessionID], session.active == token else { return nil }
      let job = state.jobs.removeValue(forKey: token)
      session.active = nil
      session.task = nil
      state.sessions[sessionID] = session
      startNext(for: sessionID, state: &state)
      return job
    }
    if let job { resolve(job, with: result) }
  }

  private func resolve(_ job: Job, with answer: Answer) {
    job.answer.yield(answer)
    job.answer.finish()
  }
}
