// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPClient
import ACPProtocol
import ACPRuntime
import ACPTestingSupport
import Foundation
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ACPClientTests {
  @Test func singleFlightAndDuplicateInitialization() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(transport: transport)
    let first = Task {
      try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    }
    let request = try await peer.expectRequest("initialize")
    await requireAlreadyInitialized(client)
    try await peer.reply(to: request, result: .object(["protocolVersion": .int(1)]))
    #expect(try await first.value.protocolVersion == .v1)
    await requireAlreadyInitialized(client)
    #expect(peer.recordedFrames.filter { $0.direction == .incoming }.count == 1)
    await client.close()
  }

  @Test func versionMismatchAndClosingDuringInitialization() async throws {
    do {
      let (transport, peer) = ACPScriptedPeer.makePair()
      let client = ACPClientConnection(transport: transport)
      let initialize = Task {
        try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
      }
      let request = try await peer.expectRequest("initialize")
      try await peer.reply(to: request, result: .object(["protocolVersion": .int(2)]))
      do {
        _ = try await initialize.value
        Issue.record("Expected a version mismatch")
      } catch ACPError.unsupportedProtocolVersion(let requested, let negotiated) {
        #expect(requested == .v1)
        #expect(negotiated.rawValue == 2)
      }
      await client.close()
    }
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(transport: transport)
    let initialize = Task {
      try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    }
    _ = try await peer.expectRequest("initialize")
    await client.close()
    do {
      _ = try await initialize.value
      Issue.record("Initialization completed after close")
    } catch ACPError.transportClosed {}
    do {
      _ = try await client.initialize(.init(protocolVersion: .v1))
      Issue.record("A closed client reopened")
    } catch ACPError.transportClosed {}
  }

  @Test func streamsIncludePreReturnInTurnAndUnsolicitedUpdates() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(transport: transport)
    let updates = client.sessionUpdates()
    let second = client.sessionUpdates(sessionID: "s")
    try await initialize(client, peer, supportsLoad: true)
    let new = Task {
      try await client.newSession(.init(cwd: "/work", mcpServers: []), timeout: .seconds(3))
    }
    let newRequest = try await peer.expectRequest("session/new")
    try await sendText("before new returned", peer)
    try await peer.reply(to: newRequest, result: .object(["sessionId": .string("s")]))
    #expect(try await new.value.sessionId == "s")
    let load = Task {
      try await client.loadSession(
        .init(cwd: "/work", mcpServers: [], sessionId: "s"), timeout: .seconds(3))
    }
    let loadRequest = try await peer.expectRequest("session/load")
    try await sendText("before load returned", peer)
    try await peer.reply(to: loadRequest, result: .object([:]))
    _ = try await load.value
    let prompt = Task {
      try await client.prompt(.init(prompt: [], sessionId: "s"), timeout: .seconds(3))
    }
    let promptRequest = try await peer.expectRequest("session/prompt")
    try await sendText("in turn", peer)
    try await peer.reply(to: promptRequest, result: .object(["stopReason": .string("end_turn")]))
    #expect(try await prompt.value.stopReason == .endTurn)
    try await sendText("after prompt returned", peer)
    try await peer.send(
      Data(
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"notice","severity":"info","title":"Ready"}}}"#
          .utf8))
    try await peer.send(
      Data(
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"subagent_update","sessionId":"child"}}}"#
          .utf8))
    try await peer.send(
      Data(
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_message","messageId":"m"}}}"#
          .utf8))
    var reader = updates.makeAsyncIterator()
    var other = second.makeAsyncIterator()
    for expected in [
      "before new returned", "before load returned", "in turn", "after prompt returned",
    ] {
      let event = try #require(try await reader.next())
      let copy = try await other.next()
      #expect(event == copy)
      guard case .agentMessageChunk(let chunk) = event.update,
        case .text(let content) = chunk.content
      else {
        Issue.record("Expected a text chunk")
        continue
      }
      #expect(content.text == expected)
    }
    guard case .notice = try await reader.next()?.update,
      case .subagentUpdate = try await reader.next()?.update,
      case .sessionMessage = try await reader.next()?.update
    else {
      Issue.record("Missing unsolicited updates")
      await client.close()
      return
    }
    await client.close()
  }

  @Test func experimentalOverlayPreservesConfigAndIncomingUpdateTypes() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(
      transport: transport, configuration: .init(schemaSurface: .experimental))
    let stream = client.experimentalSessionUpdates(sessionID: "s")
    let initTask = Task {
      try await client.experimental.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    }
    let initialization = try await peer.expectRequest("initialize")
    try await peer.reply(
      to: initialization,
      result: .object([
        "protocolVersion": .int(1),
        "agentCapabilities": .object(["sessionCapabilities": .object(["options": .object([:])])]),
      ]))
    _ = try await initTask.value
    let response = Task {
      try await client.experimental.newSession(
        .init(
          configOptions: [.valueId(.init(configId: "mode", value: "read"))],
          cwd: "/work", mcpServers: []), timeout: .seconds(3))
    }
    let request = try await peer.expectRequest("session/new")
    guard case .object(let params) = request.params else { throw ACPScriptError.endOfStream }
    #expect(
      params["configOptions"]
        == .array([.object(["configId": .string("mode"), "value": .string("read")])]))
    try await peer.send(
      Data(
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"prompt_suggestions_update","suggestions":[{"prompt":[{"type":"text","text":"Inspect"}]}]}}}"#
          .utf8))
    try await peer.reply(to: request, result: .object(["sessionId": .string("s")]))
    #expect(try await response.value.sessionId == "s")
    var reader = stream.makeAsyncIterator()
    if case .promptSuggestionsUpdate(let update) = try await reader.next()?.update {
      #expect(update.suggestions.count == 1)
    } else {
      Issue.record("Expected the experimental suggestion variant")
    }
    await client.close()
  }

  @Test(arguments: [false, true])
  func validatesSystemPromptShapeAndAdvertisedMode(_ advertisesOverride: Bool) async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let writes = Mutex(0)
    let client = ACPClientConnection(
      transport: transport,
      configuration: .init(wireTap: {
        direction, _ in
        if direction == .outgoing { writes.withLock { $0 += 1 } }
      }))
    let supported: ACPJSONObject =
      advertisesOverride
      ? ["mode": .object(["override": .object([:])])] : [:]
    try await initialize(client, peer, sessionCapabilities: ["systemPrompt": .object(supported)])
    let initialCount = writes.withLock { $0 }
    let text = Stable.ContentBlock.text(.init(text: "Instructions"))
    for content: [Stable.ContentBlock] in [
      [], [.image(.init(data: "AA==", mimeType: "image/png"))],
    ] {
      let request = Stable.NewSessionRequest(
        cwd: "/work", mcpServers: [], systemPrompt: .init(content: content, mode: .append))
      await #expect(throws: EncodingError.self) {
        try await client.newSession(request, timeout: .milliseconds(200))
      }
      #expect(writes.withLock { $0 } == initialCount)
    }

    let replacement = Stable.NewSessionRequest(
      cwd: "/work", mcpServers: [], systemPrompt: .init(content: [text], mode: .override))
    if !advertisesOverride {
      do {
        _ = try await client.newSession(replacement, timeout: .milliseconds(200))
        Issue.record("Expected an unadvertised override to fail")
      } catch ACPError.capabilityUnsupported(let path) {
        #expect(path == "sessionCapabilities.systemPrompt.mode.override")
      }
      #expect(writes.withLock { $0 } == initialCount)
    }
    let append = Stable.NewSessionRequest(
      cwd: "/work", mcpServers: [], systemPrompt: .init(content: [text], mode: .append))
    let modes =
      advertisesOverride ? [(append, "append"), (replacement, "override")] : [(append, "append")]
    for (payload, mode) in modes {
      let script = Task {
        let request = try await peer.expectRequest("session/new")
        if case .object(let params) = request.params,
          case .object(let prompt) = params["systemPrompt"]
        {
          #expect(prompt["mode"] == .string(mode))
          #expect(
            prompt["content"]
              == .array([.object(["type": .string("text"), "text": .string("Instructions")])]))
        } else {
          Issue.record("Missing system prompt")
        }
        try await peer.reply(to: request, result: .object(["sessionId": .string("s")]))
      }
      defer { script.cancel() }
      let response = try await client.newSession(payload, timeout: .seconds(2))
      #expect(response.sessionId == "s")
      try await script.value
    }
    await client.close()
  }

  @Test func initialExperimentalOptionsRequireCapabilityBeforeWriting() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let writes = Mutex(0)
    let client = ACPClientConnection(
      transport: transport,
      configuration: .init(wireTap: {
        direction, _ in
        if direction == .outgoing { writes.withLock { $0 += 1 } }
      }))
    try await initialize(client, peer)
    let initialCount = writes.withLock { $0 }
    for options: [Experimental.InitialSessionConfigOption] in [
      [], [.valueId(.init(configId: "mode", value: "read"))],
    ] {
      do {
        _ = try await client.experimental.newSession(
          .init(configOptions: options, cwd: "/work", mcpServers: []), timeout: .milliseconds(200))
        Issue.record("Expected initial options to require a capability")
      } catch ACPError.capabilityUnsupported(let path) {
        #expect(path == "sessionCapabilities.options")
      }
      #expect(writes.withLock { $0 } == initialCount)
    }
    let new = Task {
      try await client.experimental.newSession(
        .init(cwd: "/work", mcpServers: []), timeout: .seconds(2))
    }
    let request = try await peer.expectRequest("session/new")
    if case .object(let params) = request.params {
      #expect(params["configOptions"] == nil)
    } else {
      Issue.record("Expected request parameters")
    }
    try await peer.reply(to: request, result: .object(["sessionId": .string("s")]))
    #expect(try await new.value.sessionId == "s")
    await client.close()
  }

  @Test func typedFallbackPermissionsCancelOnlyOneSessionBeforeNotification() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let started = AsyncStream<ACPRequestID>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let cancelled: ACPJSONValue = .object(["outcome": .object(["outcome": .string("cancelled")])])
    let selected: ACPJSONValue = .object([
      "outcome": .object([
        "outcome": .string("selected"), "optionId": .string("allow"),
      ])
    ])
    let client = ACPClientConnection(
      transport: transport,
      configuration: .init(
        fallbackRequestHandler: { request in
          started.continuation.yield(request.id)
          if request.id != .integer(103) {
            try await Task.sleep(for: .seconds(10))
          } else {
            var gate = release.stream.makeAsyncIterator()
            _ = await gate.next()
          }
          return selected
        }))
    defer { release.continuation.finish() }
    try await initialize(client, peer)
    for (number, session) in [(Int64(101), "a"), (102, "a"), (103, "b")] {
      let params: ACPJSONObject = [
        "sessionId": .string(session), "options": .array([]),
        "toolCall": .object(["toolCallId": .string("tool")]),
      ]
      try await peer.send(
        .request(
          .init(id: .integer(number), method: "session/request_permission", params: .object(params))
        ))
    }
    var handler = started.stream.makeAsyncIterator()
    let first = try #require(await handler.next())
    let second = try #require(await handler.next())
    #expect(Set([first, second]) == [.integer(101), .integer(103)])
    try await client.cancelSession("a")
    var resolved: Set<ACPRequestID> = []
    for _ in 0..<2 {
      let frame = try await peer.nextFrame()
      guard case .response(let response) = frame.message else {
        Issue.record("Expected cancelled responses before session/cancel")
        await client.close()
        return
      }
      #expect(resolved.insert(response.id).inserted)
      #expect(try response.outcome.get() == cancelled)
    }
    #expect(resolved == [.integer(101), .integer(102)])
    let notification = try await peer.expectNotification("session/cancel")
    #expect(notification.params == .object(["sessionId": .string("a")]))
    release.continuation.yield(())
    #expect(try await peer.expectResponse(.integer(103)).outcome.get() == selected)
    try await client.sendRawNotification("test/after")
    _ = try await peer.expectNotification("test/after")
    let counts = peer.recordedFrames.compactMap { frame -> ACPRequestID? in
      guard frame.direction == .incoming, case .response(let response) = frame.message else {
        return nil
      }
      return response.id
    }
    #expect(counts.count == 3)
    #expect(Set(counts) == [.integer(101), .integer(102), .integer(103)])
    await client.close()
  }

  @Test func derivesAndValidatesFineGrainedCapabilities() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(
      transport: transport,
      handlers: .init(
        readTextFileHandler: { _ in .init(content: "file") },
        formElicitationHandler: { _ in .decline(.init()) }))
    var invalid = Stable.ClientCapabilities()
    invalid.fs.writeTextFile = true
    do {
      _ = try await client.initialize(.init(protocolVersion: .v1), capabilitiesOverride: invalid)
      Issue.record("Expected unsupported write override")
    } catch ACPError.capabilityUnsupported(let path) {
      #expect(path == "fs.writeTextFile")
    }
    let task = Task {
      try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    }
    let request = try await peer.expectRequest("initialize")
    let payload = try ACPWire.request(Stable.InitializeRequest.self, request)
    #expect(payload.clientCapabilities.fs.readTextFile)
    #expect(!payload.clientCapabilities.fs.writeTextFile)
    #expect(payload.clientCapabilities.elicitation?.form != nil)
    #expect(payload.clientCapabilities.elicitation?.url == nil)
    try await peer.reply(to: request, result: .object(["protocolVersion": .int(1)]))
    _ = try await task.value

    do {
      _ = try await client.loadSession(.init(cwd: "/work", mcpServers: [], sessionId: "s"))
      Issue.record("Expected local method capability enforcement")
    } catch ACPError.capabilityUnsupported(let path) {
      #expect(path == "loadSession")
    }
    #expect(peer.recordedFrames.filter { $0.direction == .incoming }.count == 1)
    await client.close()
  }

  @Test func invalidResponseKeepsTheRawPayload() async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let client = ACPClientConnection(transport: transport)
    try await initialize(client, peer)
    let task = Task {
      try await client.prompt(.init(prompt: [], sessionId: "s"), timeout: .seconds(3))
    }
    let request = try await peer.expectRequest("session/prompt")
    let raw: ACPJSONValue = .object(["stopReason": .int(7)])
    try await peer.reply(to: request, result: raw)
    do {
      _ = try await task.value
      Issue.record("Expected invalid response")
    } catch ACPError.invalidResponse(let method, let captured, _) {
      #expect(method == "session/prompt")
      #expect(captured == raw)
    }
    await client.close()
  }

  @Test(arguments: [ACPInboundMessageMode.raw, .rawOrdered])
  func rawModesExposeKnownOperations(_ mode: ACPInboundMessageMode) async throws {
    let (transport, peer) = ACPScriptedPeer.makePair()
    let events = Mutex<[ACPMethod]>([])
    let observed = AsyncStream<ACPMethod>.makeStream()
    let config = ACPClientConfiguration(
      inboundMessageMode: mode,
      fallbackRequestHandler: { .string($0.method.rawValue) },
      fallbackNotificationHandler: { notice in
        events.withLock { $0.append(notice.method) }
        observed.continuation.yield(notice.method)
      })
    let client = ACPClientConnection(transport: transport, configuration: config)
    try await initialize(client, peer)
    let check = Task { try await client.sendRawRequest("check", timeout: .seconds(3)) }
    let request = try await peer.expectRequest("check")
    try await peer.send(.notification(.init(method: "session/update", params: .int(9))))
    try await peer.send(.notification(.init(method: "custom/event")))
    try await peer.reply(to: request, result: .null)
    _ = try await check.value
    if mode == .rawOrdered {
      #expect(events.withLock { $0 } == ["session/update", "custom/event"])
    }
    var reader = observed.stream.makeAsyncIterator()
    let first = try #require(await reader.next())
    let second = try #require(await reader.next())
    #expect(Set([first, second]) == ["session/update", "custom/event"])
    try await peer.send(
      .request(.init(id: .integer(90), method: "fs/read_text_file", params: .int(1))))
    #expect(
      try await peer.expectResponse(.integer(90)).outcome.get() == .string("fs/read_text_file"))
    await client.close()
  }

  private func initialize(
    _ client: ACPClientConnection, _ peer: ACPScriptedPeer, supportsLoad: Bool = false,
    sessionCapabilities: ACPJSONObject = [:]
  ) async throws {
    let task = Task {
      try await client.initialize(.init(protocolVersion: .v1), timeout: .seconds(3))
    }
    let request = try await peer.expectRequest("initialize")
    try await peer.reply(
      to: request,
      result: .object([
        "protocolVersion": .int(1),
        "agentCapabilities": .object([
          "loadSession": .bool(supportsLoad), "sessionCapabilities": .object(sessionCapabilities),
        ]),
      ]))
    _ = try await task.value
  }

  private func requireAlreadyInitialized(_ client: ACPClientConnection) async {
    do {
      _ = try await client.initialize(.init(protocolVersion: .v1), timeout: .milliseconds(500))
      Issue.record("Expected duplicate initialization to fail")
    } catch ACPError.alreadyInitialized {
    } catch { Issue.record("Unexpected initialization failure: \(error)") }
  }

  private func sendText(_ text: String, _ peer: ACPScriptedPeer) async throws {
    let content: ACPJSONObject = ["type": .string("text"), "text": .string(text)]
    let update: ACPJSONObject = [
      "sessionUpdate": .string("agent_message_chunk"), "content": .object(content),
    ]
    try await peer.send(
      .notification(
        .init(
          method: "session/update",
          params: .object(["sessionId": .string("s"), "update": .object(update)]))))
  }
}
