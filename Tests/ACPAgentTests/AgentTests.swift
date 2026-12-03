// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPAgent
import ACPClient
import ACPProtocol
import ACPRuntime
import ACPTestingSupport
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ACPAgentTests {
  @Test func cancellationResolvesOneSessionsActiveAndQueuedPermissions() async throws {
    let (local, remote) = ACPInMemoryTransport.makePair()
    let observedRequests = AsyncStream<ACPSessionID>.makeStream()
    let activeHandlers = AsyncStream<ACPSessionID>.makeStream()
    let otherSession = AsyncStream<Void>.makeStream()
    let resolutions = Mutex<[ACPRequestID: ACPJSONValue]>([:])
    let requests = Mutex<[ACPSessionID: [ACPRequestID]]>([:])
    let cancellations = AsyncStream<ACPSessionID>.makeStream()
    let client = ACPClientConnection(
      transport: local,
      configuration: .init(wireTap: { direction, data in
        guard let message = try? JSONDecoder().decode(ACPJSONRPCMessage.self, from: data) else {
          return
        }
        if direction == .incoming, case .request(let request) = message,
          request.method == "session/request_permission", case .object(let params) = request.params,
          case .string(let sid) = params["sessionId"]
        {
          let session = ACPSessionID(rawValue: sid)
          requests.withLock { $0[session, default: []].append(request.id) }
          observedRequests.continuation.yield(session)
        }
        if direction == .outgoing, case .response(let response) = message,
          case .success(let result) = response.outcome
        {
          resolutions.withLock { $0[response.id] = result }
        }
      }),
      handlers: .init(permissionHandler: { request in
        activeHandlers.continuation.yield(request.sessionId)
        if request.sessionId == "a" {
          try await Task.sleep(for: .seconds(15))
        } else {
          var stream = otherSession.stream.makeAsyncIterator()
          _ = await stream.next()
        }
        return .init(outcome: .selected(.init(optionId: "allow")))
      }))
    let server = ACPAgentServer(
      transport: remote, handler: PermissionAgent(cancelled: cancellations.continuation))
    await server.start()
    _ = try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    let first = Task {
      try await client.prompt(.init(prompt: [], sessionId: "a"), timeout: .seconds(4))
    }
    var observed = observedRequests.stream.makeAsyncIterator()
    #expect(await observed.next() == "a")
    #expect(await observed.next() == "a")
    let second = Task {
      try await client.prompt(.init(prompt: [], sessionId: "b"), timeout: .seconds(4))
    }
    #expect(await observed.next() == "b")
    var active = activeHandlers.stream.makeAsyncIterator()
    #expect(await active.next() == "a")
    #expect(await active.next() == "b")
    try await client.cancelSession("a")
    #expect(try await first.value.stopReason == .cancelled)
    var cancelled = cancellations.stream.makeAsyncIterator()
    #expect(await cancelled.next() == "a")
    let firstIDs = requests.withLock { $0["a"] ?? [] }
    let secondIDs = requests.withLock { $0["b"] ?? [] }
    let wire = resolutions.withLock { $0 }
    let expected: ACPJSONValue = .object(["outcome": .object(["outcome": .string("cancelled")])])
    #expect(firstIDs.count == 2)
    #expect(firstIDs.allSatisfy { wire[$0] == expected })
    #expect(secondIDs.allSatisfy { wire[$0] == nil })
    otherSession.continuation.yield(())
    #expect(try await second.value.stopReason == .endTurn)
    await client.close()
    await server.close()
  }

  @Test func generatedDefaultsAndAgentCapabilityEnforcement() async throws {
    let (local, remote) = ACPInMemoryTransport.makePair()
    let client = ACPClientConnection(transport: local)
    let server = ACPAgentServer(transport: remote, handler: BasicAgent())
    await server.start()
    _ = try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    do {
      _ = try await client.authenticate(.init(methodId: "optional"), timeout: .seconds(3))
      Issue.record("Expected the optional-method default")
    } catch ACPError.rpc(let error) { #expect(error.code == .methodNotFound) }
    for (json, path) in [
      (#"{"sessionUpdate":"plan_removed","planId":"p"}"#, "plan"),
      (#"{"sessionUpdate":"notice","severity":"info","title":"title"}"#, "session.notices"),
      (
        #"{"sessionUpdate":"compaction_update","compactionId":"c","status":"completed"}"#,
        "session.compaction"
      ),
      (#"{"sessionUpdate":"subagent_update","sessionId":"child"}"#, "subagents"),
    ] {
      let update = try JSONDecoder().decode(Stable.SessionUpdate.self, from: Data(json.utf8))
      do {
        try await server.context.sessionUpdate(.init(sessionId: "s", update: update))
        Issue.record("Expected missing capability \(path)")
      } catch ACPError.capabilityUnsupported(let missing) { #expect(missing == path) }
    }
    do {
      _ = try await server.context.readTextFile(.init(path: "/file", sessionId: "s"))
      Issue.record("Expected a missing read capability")
    } catch ACPError.capabilityUnsupported(let missing) { #expect(missing == "fs.readTextFile") }
    await client.close()
    await server.close()
  }

  @Test(arguments: [false, true])
  func gatesSessionMessagesAndToolCallReferencesBeforeWriting(_ supportsSubagents: Bool)
    async throws
  {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let writes = Mutex(0)
    let server = ACPAgentServer(
      transport: transport, handler: BasicAgent(),
      configuration: .init(
        wireTap: { direction, _ in
          if direction == .outgoing { writes.withLock { $0 += 1 } }
        }))
    await server.start()
    let caps: ACPJSONObject = supportsSubagents ? ["subagents": .object([:])] : [:]
    try await peer.send(
      .request(
        .init(
          id: .integer(1), method: "initialize",
          params: .object([
            "protocolVersion": .int(1), "clientCapabilities": .object(caps),
          ]))))
    _ = try await peer.expectResponse(.integer(1)).outcome.get()
    let initialCount = writes.withLock { $0 }
    let updates = [
      #"{"sessionUpdate":"session_message","messageId":"m","senderSessionId":"child"}"#,
      #"{"sessionUpdate":"session_message_chunk","messageId":"m","content":{"type":"text","text":"chunk"}}"#,
      #"{"sessionUpdate":"tool_call","toolCallId":"t","title":"Child","content":[{"type":"session","sessionId":"child"}]}"#,
      #"{"sessionUpdate":"tool_call_update","toolCallId":"t","content":[{"type":"diff","path":"/work/file","newText":"text"},{"type":"session","sessionId":"child"}]}"#,
    ]
    for json in updates {
      let payload = try JSONDecoder().decode(Stable.SessionUpdate.self, from: Data(json.utf8))
      if supportsSubagents {
        try await server.context.sessionUpdate(.init(sessionId: "s", update: payload))
        let notice = try await peer.expectNotification("session/update")
        let received = try ACPWire.decode(
          Stable.SessionNotification.self, from: try #require(notice.params))
        #expect(received.update == payload)
      } else {
        do {
          try await server.context.sessionUpdate(.init(sessionId: "s", update: payload))
          Issue.record("Expected subagents to be required")
        } catch ACPError.capabilityUnsupported(let path) { #expect(path == "subagents") }
        #expect(writes.withLock { $0 } == initialCount)
      }
    }
    let run = Stable.RequestPermissionRequest(
      options: [], sessionId: "s",
      toolCall: .init(content: [.session(.init(sessionId: "child"))], toolCallId: "t"))
    if supportsSubagents {
      let pending = Task { try await server.context.requestPermission(run, timeout: .seconds(2)) }
      let request = try await peer.expectRequest("session/request_permission")
      let received = try ACPWire.request(Stable.RequestPermissionRequest.self, request)
      #expect(received.toolCall == run.toolCall)
      try await peer.reply(
        to: request, result: .object(["outcome": .object(["outcome": .string("cancelled")])]))
      #expect(try await pending.value.outcome == .cancelled(.init()))
    } else {
      do {
        _ = try await server.context.requestPermission(run, timeout: .milliseconds(200))
        Issue.record("Expected subagents to be required for permission tool-call content")
      } catch ACPError.capabilityUnsupported(let path) { #expect(path == "subagents") }
      #expect(writes.withLock { $0 } == initialCount)
    }
    await server.close()
  }

  @Test func experimentalServerDispatchesOverlaysAndDefaults() async throws {
    let (local, remote) = ACPInMemoryTransport.makePair()
    let client = ACPClientConnection(
      transport: local, configuration: .init(schemaSurface: .experimental))
    let server = ACPAgentServer(
      transport: remote, handler: BasicAgent(), configuration: .init(schemaSurface: .experimental))
    await server.start()
    _ = try await client.experimental.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    let response = try await client.experimental.newSession(
      .init(
        configOptions: [.valueId(.init(configId: "mode", value: "read"))],
        cwd: "/work", mcpServers: []), timeout: .seconds(3))
    #expect(response.sessionId == "config")
    do {
      _ = try await client.experimental.setTitle(
        .init(sessionId: "config", title: "title"), timeout: .seconds(3))
      Issue.record("Expected the optional experimental-method default")
    } catch ACPError.rpc(let error) { #expect(error.code == .methodNotFound) }
    await client.close()
    await server.close()
  }
}

private struct BasicAgent: ACPAgentHandler {
  func initialize(_ request: Stable.InitializeRequest, context: ACPAgentContext) async throws
    -> Stable.InitializeResponse
  {
    .init(protocolVersion: request.protocolVersion)
  }

  func initialize(
    _ request: Experimental.InitializeRequest, context: ACPAgentContext
  ) async throws -> Experimental.InitializeResponse {
    .init(
      agentCapabilities: .init(sessionCapabilities: .init(options: .init(), title: .init())),
      protocolVersion: request.protocolVersion)
  }

  func newSession(_ request: Stable.NewSessionRequest, context: ACPAgentContext) async throws
    -> Stable.NewSessionResponse
  {
    .init(sessionId: "stable")
  }

  func newSession(
    _ request: Experimental.NewSessionRequest, context: ACPAgentContext
  ) async throws -> Experimental.NewSessionResponse {
    .init(sessionId: request.configOptions?.isEmpty == false ? "config" : "missing")
  }

  func prompt(_ request: Stable.PromptRequest, context: ACPAgentContext) async throws
    -> Stable.PromptResponse
  {
    .init(stopReason: .endTurn)
  }

  func cancelSession(_ sessionID: ACPSessionID, context: ACPAgentContext) async {}
}

private struct PermissionAgent: ACPAgentHandler {
  let cancelled: AsyncStream<ACPSessionID>.Continuation

  func initialize(_ request: Stable.InitializeRequest, context: ACPAgentContext) async throws
    -> Stable.InitializeResponse
  {
    .init(protocolVersion: request.protocolVersion)
  }

  func newSession(_ request: Stable.NewSessionRequest, context: ACPAgentContext) async throws
    -> Stable.NewSessionResponse
  {
    .init(sessionId: "s")
  }

  func prompt(_ request: Stable.PromptRequest, context: ACPAgentContext) async throws
    -> Stable.PromptResponse
  {
    let permission = Stable.RequestPermissionRequest(
      options: [], sessionId: request.sessionId, toolCall: .init(toolCallId: "tool"))
    if request.sessionId == "a" {
      async let first = context.requestPermission(permission)
      async let second = context.requestPermission(permission)
      _ = try await (first, second)
      try await Task.sleep(for: .seconds(15))
    } else {
      _ = try await context.requestPermission(permission)
    }
    return .init(stopReason: .endTurn)
  }

  func cancelSession(_ sessionID: ACPSessionID, context: ACPAgentContext) async {
    cancelled.yield(sessionID)
  }
}
