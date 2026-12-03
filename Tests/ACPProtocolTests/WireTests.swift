// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime
import Foundation
import Synchronization
import Testing

@Suite
struct ACPProtocolTests {
  @Test(arguments: [
    #"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"user"}}"#,
    #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"agent"}}"#,
    #"{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"thought"}}"#,
    #"{"sessionUpdate":"tool_call","toolCallId":"tool-1","title":"Read"}"#,
    #"{"sessionUpdate":"tool_call_update","toolCallId":"tool-1","status":"completed"}"#,
    #"{"sessionUpdate":"plan","entries":[{"content":"Inspect","priority":"high","status":"pending"}]}"#,
    #"{"sessionUpdate":"plan_update","plan":{"type":"markdown","planId":"plan-1","content":"inspect"}}"#,
    #"{"sessionUpdate":"plan_removed","planId":"plan-1"}"#,
    #"{"sessionUpdate":"available_commands_update","availableCommands":[]}"#,
    #"{"sessionUpdate":"current_mode_update","currentModeId":"edit"}"#,
    #"{"sessionUpdate":"config_option_update","configOptions":[]}"#,
    #"{"sessionUpdate":"session_info_update","title":null,"updatedAt":"2026-01-01T00:00:00Z"}"#,
    #"{"sessionUpdate":"usage_update","used":9223372036854775809,"size":18446744073709551615}"#,
    #"{"sessionUpdate":"notice","severity":"warning","title":"Notice"}"#,
    #"{"sessionUpdate":"compaction_update","compactionId":"compaction-1","status":"in_progress"}"#,
    #"{"sessionUpdate":"compaction_summary_chunk","compactionId":"compaction-1","content":{"type":"text","text":"summary"}}"#,
    #"{"sessionUpdate":"subagent_update","sessionId":"child","cwd":null}"#,
    #"{"sessionUpdate":"session_message","messageId":"message-1","content":null}"#,
    #"{"sessionUpdate":"session_message_chunk","messageId":"message-1","content":{"type":"text","text":"chunk"}}"#,
  ])
  func sharedSessionUpdates(_ json: String) throws {
    let source = try decode(ACPJSONObject.self, json)
    let stable = try decode(Stable.SessionUpdate.self, json)
    let experimental = try decode(Experimental.SessionUpdate.self, json)
    if case .unknown = stable { Issue.record("Expected a recognized stable variant: \(json)") }
    if case .unknown = experimental {
      Issue.record("Expected a recognized experimental variant: \(json)")
    }
    #expect(try wire(stable) == source)
    #expect(try wire(experimental) == source)
  }

  @Test func experimentalSessionUpdates() throws {
    let suggestions =
      #"{"sessionUpdate":"prompt_suggestions_update","suggestions":[{"prompt":[{"type":"text","text":"Inspect"}]}]}"#
    let cursor =
      #"{"sessionUpdate":"cursor_update","cursorId":"cursor-1","anchor":{"type":"tool_call","toolCallId":"tool-1","position":"after"}}"#
    let suggestionUpdate = try decode(Experimental.SessionUpdate.self, suggestions)
    let cursorUpdate = try decode(Experimental.SessionUpdate.self, cursor)
    guard case .promptSuggestionsUpdate(let update) = suggestionUpdate,
      case .cursorUpdate(let cursorPayload) = cursorUpdate
    else {
      Issue.record("Expected the two experimental SessionUpdate variants")
      return
    }
    #expect(update.suggestions.count == 1)
    #expect(cursorPayload.cursorId == "cursor-1")
    #expect(try wire(suggestionUpdate) == decode(ACPJSONObject.self, suggestions))
    #expect(try wire(cursorUpdate) == decode(ACPJSONObject.self, cursor))
    guard case .unknown(let tag, let payload) = try decode(Stable.SessionUpdate.self, cursor) else {
      Issue.record("Expected stable to preserve the experimental tag")
      return
    }
    #expect(tag == "cursor_update")
    #expect(payload["cursorId"] == .string("cursor-1"))
  }

  @Test(arguments: [
    #"{"type":"text","text":"hello"}"#,
    #"{"type":"image","data":"AA==","mimeType":"image/png"}"#,
    #"{"type":"audio","data":"AA==","mimeType":"audio/wav"}"#,
    #"{"type":"resource_link","name":"readme","uri":"file:///readme"}"#,
    #"{"type":"resource","resource":{"uri":"file:///readme","text":"hello"}}"#,
  ])
  func contentBlocks(_ json: String) throws {
    let stable = try decode(Stable.ContentBlock.self, json)
    let experimental = try decode(Experimental.ContentBlock.self, json)
    if case .unknown = stable { Issue.record("Expected a known stable content block") }
    if case .unknown = experimental { Issue.record("Expected a known experimental content block") }
    #expect(try wire(stable) == decode(ACPJSONObject.self, json))
    #expect(try wire(experimental) == decode(ACPJSONObject.self, json))
  }

  @Test func integerPrecisionAndSharedTypes() throws {
    let used: UInt64 = 9_223_372_036_854_775_809
    let usage = try decode(
      Stable.UsageUpdate.self, #"{"used":9223372036854775809,"size":18446744073709551615}"#)
    #expect(usage.used == used)
    #expect(usage.size == UInt64.max)
    #expect(try decode(ACPJSONValue.self, "9223372036854775809") == .uint(used))
    #expect(try decode(ACPJSONValue.self, "18446744073709551615") == .uint(.max))
    #expect(
      try String(decoding: JSONEncoder().encode(ACPJSONValue.uint(used)), as: UTF8.self)
        == "9223372036854775809")
    let stable: Stable.SessionId = "session-1"
    let experimental: Experimental.SessionId = stable
    let runtime: ACPSessionID = experimental
    #expect(runtime.rawValue == "session-1")
    #expect(try decode(Stable.ErrorCode.self, "-32700") == .parseError)
    #expect(try decode(Experimental.ErrorCode.self, "-32002") == .resourceNotFound)
    let undefined = try decode(ACPErrorCode.self, "-32042")
    #expect(undefined == ACPErrorCode(rawValue: -32_042))
    #expect(try String(decoding: JSONEncoder().encode(undefined), as: UTF8.self) == "-32042")
    #expect(throws: DecodingError.self) { try decode(ACPErrorCode.self, "2147483648") }
  }

  @Test func mcpServerKnownTagsTakePrecedence() throws {
    let http =
      #"{"type":"http","name":"http","url":"https://example.test","headers":[],"command":"unused","args":[],"env":[]}"#
    let sse = #"{"type":"sse","name":"sse","url":"https://example.test","headers":[]}"#
    let stdio = #"{"name":"stdio","command":"tool","args":["read"],"env":[]}"#
    let acp = #"{"type":"acp","name":"ACP","serverId":"mcp-1"}"#
    guard case .http(let httpServer) = try decode(Stable.McpServer.self, http),
      case .sse = try decode(Stable.McpServer.self, sse),
      case .stdio = try decode(Stable.McpServer.self, stdio),
      case .acp(let acpServer) = try decode(Experimental.McpServer.self, acp)
    else {
      Issue.record("Expected the relevant known MCP transport")
      return
    }
    #expect(httpServer.headers.isEmpty)
    #expect(acpServer.serverId == "mcp-1")
    let future = #"{"type":"future","name":"stdio","command":"tool","args":[],"env":[],"other":17}"#
    let unknown = try decode(Stable.McpServer.self, future)
    guard case .unknown(let tag, let payload) = unknown else {
      Issue.record("Expected unfamiliar discriminator to be preserved")
      return
    }
    #expect(tag == "future")
    #expect(payload["other"] == .int(17))
    #expect(try wire(unknown) == decode(ACPJSONObject.self, future))
    #expect(throws: DecodingError.self) {
      try decode(
        Stable.McpServer.self, #"{"type":"http","name":"x","command":"tool","args":[],"env":[]}"#)
    }
    #expect(throws: DecodingError.self) {
      try decode(
        Experimental.McpServer.self,
        #"{"type":"acp","name":"x","command":"tool","args":[],"env":[]}"#)
    }
    #expect(throws: EncodingError.self) {
      try JSONEncoder().encode(Stable.McpServer.unknown(type: "http", payload: [:]))
    }
  }

  @Test func authMethodKnownTagsTakePrecedence() throws {
    let terminal = #"{"type":"terminal","id":"login","name":"Login","args":null,"env":null}"#
    let agent = #"{"id":"login","name":"Login"}"#
    let future = #"{"type":"future","id":"login","name":"Login","detail":{"a":true}}"#
    guard case .terminal(let payload) = try decode(Stable.AuthMethod.self, terminal),
      case .agent = try decode(Stable.AuthMethod.self, agent),
      case .unknown(let tag, _) = try decode(Stable.AuthMethod.self, future)
    else {
      Issue.record("Expected terminal, agent, and future authentication methods")
      return
    }
    #expect(payload.args == [])
    #expect(payload.env == [:])
    #expect(tag == "future")
    #expect(try wire(decode(Stable.AuthMethod.self, future)) == decode(ACPJSONObject.self, future))
    #expect(throws: DecodingError.self) {
      try decode(
        Stable.AuthMethod.self, #"{"type":"terminal","id":"login","name":"Login","args":4}"#)
    }
  }

  @Test func configValueConstraintIncludesEnclosingFields() throws {
    let missingType = #"{"sessionId":"s","configId":"mode","value":"x"}"#
    let unfamiliarType = #"{"sessionId":"s","configId":"mode","type":"future","value":"x"}"#
    let boolean = #"{"sessionId":"s","configId":"mode","type":"boolean","value":true}"#
    let nullType = #"{"sessionId":"s","configId":"mode","type":null,"value":"x"}"#
    for fixture in [missingType, unfamiliarType, nullType] {
      guard
        case .valueId(let payload) = try decode(Stable.SetSessionConfigOptionRequest.self, fixture)
      else {
        Issue.record("Expected a configuration value identifier")
        continue
      }
      #expect(payload.configId == "mode")
      #expect(payload.value == "x")
    }
    guard
      case .boolean(let payload) = try decode(Stable.SetSessionConfigOptionRequest.self, boolean)
    else {
      Issue.record("Expected the Boolean configuration branch")
      return
    }
    #expect(payload.value)
    #expect(
      try wire(Stable.SetSessionConfigOptionRequest.boolean(payload))
        == decode(ACPJSONObject.self, boolean))
    #expect(throws: DecodingError.self) {
      try decode(
        Stable.SetSessionConfigOptionRequest.self,
        #"{"sessionId":"s","configId":"mode","type":"boolean","value":"x"}"#)
    }
    #expect(throws: DecodingError.self) {
      try decode(Stable.SetSessionConfigOptionRequest.self, #"{"configId":"mode","value":"x"}"#)
    }
  }

  @Test func mcpMessageConditionalRequiresNonNullSessionID() throws {
    typealias Message = Experimental.MessageMcpRequest
    for fixture in [
      #"{"serverId":"m","requestId":"r","method":"tools/call"}"#,
      #"{"serverId":"m","requestId":"r","method":"tools/call","toolCallId":null,"sessionId":null}"#,
      #"{"serverId":"m","requestId":"r","method":"tools/call","toolCallId":"t","sessionId":"s"}"#,
    ] {
      _ = try wire(decode(Message.self, fixture))
    }
    for fixture in [
      #"{"serverId":"m","requestId":"r","method":"tools/call","toolCallId":"t"}"#,
      #"{"serverId":"m","requestId":"r","method":"tools/call","toolCallId":"t","sessionId":null}"#,
      #"{"serverId":"m","requestId":"r","method":"tools/call","toolCallId":"t","sessionId":7}"#,
    ] {
      #expect(throws: DecodingError.self) { try decode(Message.self, fixture) }
    }
    let invalid = Message(method: "tools/call", requestId: "r", serverId: "m", toolCallId: "t")
    #expect(throws: EncodingError.self) { try JSONEncoder().encode(invalid) }
    let valid = Message(
      method: "tools/call", requestId: "r", serverId: "m", sessionId: "s", toolCallId: "t")
    #expect(try wire(valid)["toolCallId"] == .string("t"))
  }

  @Test func omittedDefaultsDoNotReportRecovery() throws {
    let events = Mutex<[ACPDecodeDiagnostic]>([])
    let observer: ACPDecodeRecovery.DiagnosticHandler = { event in
      events.withLock { $0.append(event) }
    }
    let decoder = JSONDecoder()
    decoder.userInfo[ACPDecodeRecovery.diagnosticHandlerKey] = observer
    for fixture in [#"{"protocolVersion":1}"#, #"{"protocolVersion":1,"clientCapabilities":{}}"#] {
      let stable = try decoder.decode(Stable.InitializeRequest.self, from: Data(fixture.utf8))
      let experimental = try decoder.decode(
        Experimental.InitializeRequest.self, from: Data(fixture.utf8))
      #expect(stable.clientCapabilities == .init())
      #expect(experimental.clientCapabilities == .init())
    }
    #expect(events.withLock { $0 }.isEmpty)
  }

  @Test func compactionPatchesPreserveMissingNullAndConcreteValues() throws {
    let omitted = #"{"compactionId":"c","status":"completed"}"#
    let cleared =
      #"{"compactionId":"c","status":"completed","summary":null,"error":null,"_meta":null}"#
    let concrete =
      #"{"compactionId":"c","status":"completed","summary":[{"type":"text","text":"done"}],"error":"detail","_meta":{"key":true}}"#
    let mixed =
      #"{"compactionId":"c","status":"completed","summary":[17,{"type":"text","text":"done"},false],"error":"detail","_meta":{"key":true}}"#
    let empty = #"{"compactionId":"c","status":"completed","summary":[]}"#

    let stable = try decode(Stable.CompactionUpdate.self, omitted)
    let experimental = try decode(Experimental.CompactionUpdate.self, omitted)
    #expect(stable.summary == .omitted && stable.error == .omitted && stable._meta == .omitted)
    #expect(
      experimental.summary == .omitted && experimental.error == .omitted
        && experimental._meta == .omitted)
    let clearedStable = try decode(Stable.CompactionUpdate.self, cleared)
    let clearedExperimental = try decode(Experimental.CompactionUpdate.self, cleared)
    #expect(
      clearedStable.summary == .null && clearedStable.error == .null && clearedStable._meta == .null
    )
    #expect(
      clearedExperimental.summary == .null && clearedExperimental.error == .null
        && clearedExperimental._meta == .null)

    for (fixture, expected) in [
      (omitted, omitted), (cleared, cleared), (concrete, concrete),
      (mixed, concrete), (empty, empty),
    ] {
      let source = try decode(ACPJSONObject.self, expected)
      #expect(try wire(decode(Stable.CompactionUpdate.self, fixture)) == source)
      #expect(try wire(decode(Experimental.CompactionUpdate.self, fixture)) == source)
    }
  }

  @Test func permissionOutcomesRejectUnknownDiscriminators() throws {
    let unknown = #"{"outcome":"future","optionId":"allow"}"#
    #expect(throws: DecodingError.self) {
      try decode(Stable.RequestPermissionOutcome.self, unknown)
    }
    #expect(throws: DecodingError.self) {
      try decode(Experimental.RequestPermissionOutcome.self, unknown)
    }
    for known in [#"{"outcome":"selected","optionId":"allow"}"#, #"{"outcome":"cancelled"}"#] {
      #expect(
        try wire(decode(Stable.RequestPermissionOutcome.self, known))
          == decode(ACPJSONObject.self, known))
      #expect(
        try wire(decode(Experimental.RequestPermissionOutcome.self, known))
          == decode(ACPJSONObject.self, known))
    }
  }

  @Test func requestEnvelopesUseTheirMethodToDecodeParameters() throws {
    let json =
      #"{"id":11,"method":"session/prompt","params":{"sessionId":"s","prompt":[{"type":"text","text":"hello"}]}}"#
    let stable = try decode(Stable.ClientRequest.self, json)
    let experimental = try decode(Experimental.ClientRequest.self, json)
    guard case .promptRequest(let stablePrompt) = stable.params,
      case .promptRequest(let experimentalPrompt) = experimental.params
    else {
      Issue.record("Expected prompt parameters on both surfaces")
      return
    }
    #expect(stablePrompt.sessionId == "s" && stablePrompt.prompt.count == 1)
    #expect(experimentalPrompt.sessionId == "s" && experimentalPrompt.prompt.count == 1)
    let source = try decode(ACPJSONObject.self, json)
    #expect(try wire(stable) == source)
    #expect(try wire(experimental) == source)
    let malformed = #"{"id":11,"method":"session/prompt","params":{"sessionId":"s"}}"#
    #expect(throws: DecodingError.self) { try decode(Stable.ClientRequest.self, malformed) }
    #expect(throws: DecodingError.self) { try decode(Experimental.ClientRequest.self, malformed) }
  }

  @Test func envelopeUnknownMethodsAndStandaloneParametersStayRaw() throws {
    for json in [
      #"{"id":"id","method":"_extension","params":{"sessionId":"s","prompt":[],"extra":42}}"#,
      #"{"id":"id","method":"_extension","params":[1,false]}"#,
      #"{"id":"id","method":"session/prompt","params":null}"#,
      #"{"id":"id","method":"session/prompt"}"#,
    ] {
      let source = try decode(ACPJSONObject.self, json)
      #expect(try wire(decode(Stable.ClientRequest.self, json)) == source)
      #expect(try wire(decode(Experimental.ClientRequest.self, json)) == source)
    }
    let json = #"{"sessionId":"s","prompt":[],"extra":42}"#
    let params = try decode(Stable.ClientRequestParamsValue.self, json)
    guard case .extMethodRequest(let raw) = params else {
      Issue.record("Expected raw parameters without an enclosing method")
      return
    }
    #expect(try raw == decode(ACPJSONValue.self, json))
    #expect(try wire(params) == decode(ACPJSONObject.self, json))
  }

  @Test func agentAndNotificationEnvelopesUseTheirMethod() throws {
    let request =
      #"{"id":"id","method":"fs/read_text_file","params":{"sessionId":"s","path":"/work/file"}}"#
    let stable = try decode(Stable.AgentRequest.self, request)
    let experimental = try decode(Experimental.AgentRequest.self, request)
    guard case .readTextFileRequest = stable.params, case .readTextFileRequest = experimental.params
    else {
      Issue.record("Expected typed agent request parameters")
      return
    }
    #expect(try wire(stable) == decode(ACPJSONObject.self, request))
    #expect(try wire(experimental) == decode(ACPJSONObject.self, request))
    let update =
      #"{"method":"session/update","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","title":null}}}"#
    let cancel = #"{"method":"session/cancel","params":{"sessionId":"s"}}"#
    let stableUpdate = try decode(Stable.AgentNotification.self, update)
    let experimentalUpdate = try decode(Experimental.AgentNotification.self, update)
    let stableCancel = try decode(Stable.ClientNotification.self, cancel)
    let experimentalCancel = try decode(Experimental.ClientNotification.self, cancel)
    guard case .sessionNotification = stableUpdate.params,
      case .sessionNotification = experimentalUpdate.params,
      case .cancelNotification = stableCancel.params,
      case .cancelNotification = experimentalCancel.params
    else {
      Issue.record("Expected method-specific notification parameters")
      return
    }
    #expect(try wire(stableUpdate) == decode(ACPJSONObject.self, update))
    #expect(try wire(experimentalUpdate) == decode(ACPJSONObject.self, update))
    #expect(try wire(stableCancel) == decode(ACPJSONObject.self, cancel))
    #expect(try wire(experimentalCancel) == decode(ACPJSONObject.self, cancel))
    let custom =
      #"{"method":"_extension","params":{"sessionId":"s","update":{"sessionUpdate":"session_info_update","title":null},"extra":42}}"#
    let unknown = try decode(Experimental.AgentNotification.self, custom)
    guard case .extNotification = unknown.params else {
      Issue.record("Expected raw extension notification parameters")
      return
    }
    #expect(try wire(unknown) == decode(ACPJSONObject.self, custom))
  }

  @Test func recoveryRulesComposeIndependently() throws {
    let observed = Mutex<[ACPDecodeDiagnostic]>([])
    let observer: ACPDecodeRecovery.DiagnosticHandler = { diagnostic in
      observed.withLock { $0.append(diagnostic) }
    }
    let decoder = JSONDecoder()
    decoder.userInfo[ACPDecodeRecovery.diagnosticHandlerKey] = observer
    for fixture in [
      #"{"protocolVersion":1}"#,
      #"{"protocolVersion":1,"clientCapabilities":null}"#,
      #"{"protocolVersion":1,"clientCapabilities":7}"#,
    ] {
      let request = try decoder.decode(Stable.InitializeRequest.self, from: Data(fixture.utf8))
      #expect(request.clientCapabilities == Stable.ClientCapabilities())
      #expect(try wire(request.clientCapabilities)["terminal"] == .bool(false))
    }
    let valid = try decode(Stable.NewSessionRequest.self, #"{"cwd":"/work","mcpServers":null}"#)
    #expect(valid.mcpServers == [])
    #expect(throws: DecodingError.self) {
      try decode(Stable.NewSessionRequest.self, #"{"cwd":"/work"}"#)
    }
    #expect(throws: DecodingError.self) {
      try decode(Stable.NewSessionRequest.self, #"{"cwd":"/work","mcpServers":{}}"#)
    }
    let methods =
      #"{"protocolVersion":1,"authMethods":[{"id":"a","name":"A"},true,{"type":"terminal","id":"t","name":"T"}]}"#
    let mixed = try decoder.decode(Stable.InitializeResponse.self, from: Data(methods.utf8))
    #expect(mixed.authMethods.count == 2)
    for fixture in [
      #"{"protocolVersion":1,"authMethods":{}}"#,
      #"{"protocolVersion":1,"authMethods":null}"#,
      #"{"protocolVersion":1}"#,
    ] {
      #expect(try decode(Stable.InitializeResponse.self, fixture).authMethods == [])
    }
    let paths = observed.withLock { $0.map(\.codingPath) }
    #expect(paths.contains(["clientCapabilities"]))
    #expect(paths.contains { $0.first == "authMethods" && $0.last?.contains("1") == true })
    #expect(try decode(Stable.ListSessionsResponse.self, #"{"sessions":{}}"#).sessions.isEmpty)
    #expect(throws: DecodingError.self) {
      try decode(Stable.ListSessionsResponse.self, #"{}"#)
    }
    let mixedSuggestions =
      #"{"suggestions":[{"prompt":[]},{"prompt":[{"type":"text","text":"go"}]}]}"#
    #expect(
      try decode(Experimental.PromptSuggestionsUpdate.self, mixedSuggestions).suggestions.count == 1
    )
    for fixture in [#"{"suggestions":{}}"#, #"{"suggestions":null}"#, #"{}"#] {
      #expect(throws: DecodingError.self) {
        try decode(Experimental.PromptSuggestionsUpdate.self, fixture)
      }
    }
    #expect(throws: DecodingError.self) {
      try decode(Stable.Notice.self, #"{"title":"","severity":"info"}"#)
    }
    #expect(throws: EncodingError.self) {
      try JSONEncoder().encode(Experimental.PromptSuggestion(prompt: []))
    }
  }

  @Test func nullablePatchSurvivesBothWireDirections() throws {
    let omitted = try decode(Stable.SessionInfoUpdate.self, "{}")
    #expect(omitted.title == .omitted)
    #expect(omitted.updatedAt == .omitted)
    #expect(try wire(omitted).isEmpty)
    let cleared = try decode(Stable.SessionInfoUpdate.self, #"{"title":null,"updatedAt":null}"#)
    #expect(cleared.title == .null)
    #expect(cleared.updatedAt == .null)
    #expect(try wire(cleared) == ["title": .null, "updatedAt": .null])
    let changed = try decode(Stable.SessionInfoUpdate.self, #"{"title":"Project","updatedAt":2}"#)
    #expect(changed.title == .value("Project"))
    #expect(changed.updatedAt == .omitted)
    let subagent = try decode(
      Experimental.SubagentUpdate.self,
      #"{"sessionId":"child","capabilities":null,"additionalDirectories":[]}"#)
    #expect(subagent.capabilities == .null)
    #expect(subagent.additionalDirectories == .value([]))
    #expect(try wire(subagent)["capabilities"] == .null)
    let message = try decode(
      Stable.SessionMessage.self, #"{"messageId":"m","senderSessionId":null,"content":null}"#)
    #expect(message.senderSessionId == .null)
    #expect(message.content == .null)
    #expect(message.recipientSessionId == .omitted)
    #expect(try wire(message)["content"] == .null)
  }

  @Test func fallbackValidatesDiscriminatorAndScope() throws {
    let json = #"{"mode":"future","sessionId":"s","message":"Continue?","options":["yes"]}"#
    let request = try decode(Stable.CreateElicitationRequest.self, json)
    guard case .unknown(let tag, let payload) = request else {
      Issue.record("Expected an unrecognized elicitation mode")
      return
    }
    #expect(tag == "future")
    #expect(payload["options"] == .array([.string("yes")]))
    #expect(try wire(request) == decode(ACPJSONObject.self, json))
    #expect(throws: DecodingError.self) {
      try decode(Stable.CreateElicitationRequest.self, #"{"mode":"future","message":"Continue?"}"#)
    }
    #expect(throws: DecodingError.self) {
      try decode(
        Stable.CreateElicitationRequest.self,
        #"{"mode":"url","sessionId":"s","message":"Continue?"}"#)
    }
  }
}

func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
  try JSONDecoder().decode(type, from: Data(json.utf8))
}

func wire(_ value: some Encodable) throws -> ACPJSONObject {
  try JSONDecoder().decode(ACPJSONObject.self, from: JSONEncoder().encode(value))
}
