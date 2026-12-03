// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import ACPProtocol
import ACPRuntime
import Foundation
import Testing

extension ACPProtocolTests {
  @Test func encodedKeysMatchEveryStableOperation() throws {
    let calls: [OperationFixture] = [
      .request(Stable.AuthenticateRequest.self, #"{"methodId":"login"}"#, "{}"),
      .request(Stable.InitializeRequest.self, #"{"protocolVersion":1}"#, #"{"protocolVersion":1}"#),
      .request(Stable.LogoutRequest.self, "{}", "{}"),
      .notification(Stable.CancelNotification.self, #"{"sessionId":"s"}"#),
      .request(Stable.CloseSessionRequest.self, #"{"sessionId":"s"}"#, "{}"),
      .request(Stable.DeleteSessionRequest.self, #"{"sessionId":"s"}"#, "{}"),
      .request(
        Stable.ListSessionsRequest.self, #"{"cwd":"/work","cursor":"next"}"#, #"{"sessions":[]}"#),
      .request(
        Stable.LoadSessionRequest.self, #"{"sessionId":"s","cwd":"/work","mcpServers":[]}"#, "{}"),
      .request(
        Stable.NewSessionRequest.self, #"{"cwd":"/work","mcpServers":[]}"#, #"{"sessionId":"s"}"#),
      .request(
        Stable.PromptRequest.self, #"{"sessionId":"s","prompt":[{"type":"text","text":"read"}]}"#,
        #"{"stopReason":"end_turn"}"#),
      .request(Stable.ResumeSessionRequest.self, #"{"sessionId":"s","cwd":"/work"}"#, "{}"),
      .request(
        Stable.SetSessionConfigOptionRequest.self,
        #"{"sessionId":"s","configId":"c","type":"boolean","value":true}"#, #"{"configOptions":[]}"#
      ),
      .request(Stable.SetSessionModeRequest.self, #"{"sessionId":"s","modeId":"edit"}"#, "{}"),
      .notification(Stable.CompleteElicitationNotification.self, #"{"elicitationId":"e"}"#),
      .request(
        Stable.CreateElicitationRequest.self,
        #"{"mode":"url","sessionId":"s","message":"Continue?","elicitationId":"e","url":"https://example.test"}"#,
        #"{"action":"accept","content":{"name":"yes"}}"#),
      .request(
        Stable.ReadTextFileRequest.self, #"{"sessionId":"s","path":"/work/file","line":3}"#,
        #"{"content":"text"}"#),
      .request(
        Stable.WriteTextFileRequest.self,
        #"{"sessionId":"s","path":"/work/file","content":"text"}"#, "{}"),
      .request(
        Stable.RequestPermissionRequest.self,
        #"{"sessionId":"s","toolCall":{"toolCallId":"t"},"options":[]}"#,
        #"{"outcome":{"outcome":"cancelled"}}"#),
      .notification(
        Stable.SessionNotification.self,
        #"{"sessionId":"s","update":{"sessionUpdate":"session_info_update","title":null}}"#),
      .request(
        Stable.CreateTerminalRequest.self, #"{"sessionId":"s","command":"tool","args":["read"]}"#,
        #"{"terminalId":"t"}"#),
      .request(Stable.KillTerminalRequest.self, #"{"sessionId":"s","terminalId":"t"}"#, "{}"),
      .request(
        Stable.TerminalOutputRequest.self, #"{"sessionId":"s","terminalId":"t"}"#,
        #"{"output":"text","truncated":false}"#),
      .request(Stable.ReleaseTerminalRequest.self, #"{"sessionId":"s","terminalId":"t"}"#, "{}"),
      .request(
        Stable.WaitForTerminalExitRequest.self, #"{"sessionId":"s","terminalId":"t"}"#,
        #"{"exitCode":0}"#),
      .notification(Stable.CancelRequestNotification.self, #"{"requestId":null}"#),
    ]

    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appending(path: "Vendor/ACPProtocolSchema/stable/schema.json")
    let schema = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: root)) as? [String: Any])
    let definitions = try #require(schema["$defs"] as? [String: [String: Any]])
    let operationNames = Set(
      definitions.compactMap { name, definition in
        definition["x-method"] == nil || name.hasSuffix("Response") ? nil : name
      })
    #expect(operationNames == Set(calls.map(\.name)))
    #expect(calls.count == 25)
    for call in calls {
      let definition = try #require(definitions[call.name], Comment(rawValue: call.name))
      #expect(call.method.rawValue == definition["x-method"] as? String)
      let encoded = try call.encode()
      #expect(
        allowedKeys(encoded.request, by: definition, definitions: definitions),
        Comment(rawValue: "\(call.name): \(encoded.request.keys.sorted())"))
      if let response = encoded.response, let name = call.responseName {
        let responseSchema = try #require(definitions[name], Comment(rawValue: name))
        #expect(
          allowedKeys(response, by: responseSchema, definitions: definitions),
          Comment(rawValue: "\(name): \(response.keys.sorted())"))
      }
    }
  }

  private func allowedKeys(
    _ value: ACPJSONObject, by schema: [String: Any], definitions: [String: [String: Any]]
  ) -> Bool {
    let keys = Set(value.keys)
    let possibleShapes = shapes(schema, definitions: definitions)
    return possibleShapes.contains { shape in
      shape.required.isSubset(of: keys) && keys.isSubset(of: shape.allowed)
        && shape.tags.allSatisfy { field, tag in value[field] == .string(tag) }
    }
  }

  private struct KeyShape {
    var required: Set<String> = []
    var allowed: Set<String> = []
    var tags: [String: String] = [:]

    func adding(_ other: Self) -> Self {
      Self(
        required: required.union(other.required), allowed: allowed.union(other.allowed),
        tags: tags.merging(other.tags) { _, rhs in rhs })
    }
  }

  private func shapes(
    _ schema: [String: Any], definitions: [String: [String: Any]]
  ) -> [KeyShape] {
    let properties = schema["properties"] as? [String: [String: Any]] ?? [:]
    let required = Set(schema["required"] as? [String] ?? [])
    let tags = properties.compactMapValues { $0["const"] as? String }
    var result = [KeyShape(required: required, allowed: Set(properties.keys), tags: tags)]
    if let reference = schema["$ref"] as? String,
      let target = definitions[String(reference.dropFirst("#/$defs/".count))]
    {
      result = result.flatMap { prefix in
        shapes(target, definitions: definitions).map { prefix.adding($0) }
      }
    }
    for component in schema["allOf"] as? [[String: Any]] ?? [] {
      result = result.flatMap { prefix in
        shapes(component, definitions: definitions).map { prefix.adding($0) }
      }
    }
    if let branches = (schema["oneOf"] ?? schema["anyOf"]) as? [[String: Any]] {
      result = result.flatMap { prefix in
        branches.flatMap { shapes($0, definitions: definitions) }.map { prefix.adding($0) }
      }
    }
    return result
  }
}

private struct OperationFixture {
  let name: String
  let responseName: String?
  let method: ACPMethod
  let encode: () throws -> (request: ACPJSONObject, response: ACPJSONObject?)

  static func request<R: ACPRequest & Decodable>(
    _ type: R.Type, _ request: String, _ response: String
  ) -> Self where R.Response: Encodable {
    Self(
      name: String(describing: type), responseName: String(describing: R.Response.self),
      method: type.method,
      encode: {
        (try wire(decode(type, request)), try wire(decode(R.Response.self, response)))
      })
  }

  static func notification<N: ACPNotification & Decodable>(_ type: N.Type, _ json: String) -> Self {
    Self(
      name: String(describing: type), responseName: nil, method: type.method,
      encode: { (try wire(decode(type, json)), nil) })
  }
}
