// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation
import Testing

@testable import _ACPProtocolGeneratorCore

@Suite
struct ACPProtocolGeneratorTests {
  private static let repository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  private static let schemaRoot = repository.appending(path: "Vendor/ACPProtocolSchema")

  @Test func loadsAndPlansBothSurfaces() throws {
    let inputs = try SchemaInputs(root: Self.schemaRoot)
    #expect(inputs.tag == "schema-v1.35.0")
    for (surface, definitionsCount, operationCount) in [
      (Surface.stable, 203, 25), (.experimental, 272, 41),
    ] {
      let definitions = try #require(inputs.roots[surface]?.map("$defs"))
      let operations = inputs.operations.filter { $0.surface == surface }
      var planner = Planner(definitions: definitions)
      let plan = try planner.plan(surface: surface, operations: operations)
      #expect(plan.definitions.count == definitionsCount)
      #expect(plan.operations.count == operationCount)
      #expect(Set(plan.operations.map(\.key)).count == operationCount)
      #expect(Set(plan.definitions).isSubset(of: Set(plan.declarations.map(\.name))))
      for name in plan.definitions where name.hasSuffix("Id") {
        let declaration = try #require(plan.declarations.first { $0.name == name })
        guard case .alias(let type) = declaration.body else {
          Issue.record("Expected shared runtime alias for \(name)")
          continue
        }
        #expect(type == Planner.runtimeTypes[name])
      }

      let config = try #require(
        plan.declarations.first { $0.name == "SetSessionConfigOptionRequest" })
      guard case .union(let union) = config.body else {
        Issue.record("Expected a tagged and structural union")
        return
      }
      #expect(union.discriminator == "type")
      #expect(union.variants.map(\.name) == ["boolean", "valueId"])
      let valueID = try #require(
        plan.declarations.first { $0.name == "SetSessionConfigOptionRequestValueIdPayload" })
      guard case .object(let payload) = valueID.body else {
        Issue.record("Expected object payload")
        return
      }
      #expect(payload.schema.child("not") != nil)
      #expect(payload.fields.map(\.name) == ["configId", "sessionId", "value", "_meta"])
    }
  }

  @Test func emitsDeterministicOutputsAndRecoveryRules() throws {
    try withScratch { scratch in
      let first = scratch.appending(path: "first")
      let second = scratch.appending(path: "second")
      let firstInventory = first.appending(path: "api-inventory.json")
      let secondInventory = second.appending(path: "api-inventory.json")
      let firstFiles = try ACPProtocolSourceGenerator.generate(
        schemaRoot: Self.schemaRoot, outputRoot: first, kind: .all, inventoryURL: firstInventory)
      let secondFiles = try ACPProtocolSourceGenerator.generate(
        schemaRoot: Self.schemaRoot, outputRoot: second, kind: .all, inventoryURL: secondInventory)
      #expect(firstFiles.count == 18)
      #expect(secondFiles.count == firstFiles.count)
      for (lhs, rhs) in zip(firstFiles, secondFiles) {
        #expect(try Data(contentsOf: lhs) == Data(contentsOf: rhs))
      }
      #expect(FileManager.default.fileExists(atPath: firstInventory.path))
      let source = try firstFiles.filter { $0.pathExtension == "swift" }
        .map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
      #expect(source.contains("decodeDefaultOnNull"))
      #expect(source.contains("decodeDefaultOnError(ClientCapabilities()"))
      #expect(source.contains("decodeSkippingInvalidItems(AuthMethod.self"))
      #expect(source.contains("decodeSkippingInvalidItems(PromptSuggestion.self"))
      #expect(source.contains("ACPNullablePatch<String>"))
      #expect(source.contains("Object violates a schema constraint"))
      #expect(source.contains(#"_ACPGenerated.member(candidate, "toolCallId")"#))
      #expect(source.contains(#"_ACPGenerated.member(candidate, "sessionId")"#))
      #expect(source.contains(#"_ACPGenerated.member(candidate, "type") == .string("boolean")"#))
      #expect(source.contains("extension Experimental.InitializeProxyRequest: ACPRequest"))
    }
  }

  @Test func bindingsUseSurfaceAndAdoptionPolicy() throws {
    try withScratch { scratch in
      try ACPProtocolSourceGenerator.generate(
        schemaRoot: Self.schemaRoot, outputRoot: scratch, kind: .all)
      let client = try String(
        contentsOf: scratch.appending(path: "ACPClient+ExperimentalBindings.swift"), encoding: .utf8
      )
      let agent = try String(
        contentsOf: scratch.appending(path: "ACPAgent+ExperimentalBindings.swift"), encoding: .utf8)
      #expect(client.contains("extension ACPExperimentalClientConnection"))
      #expect(
        client.contains(
          "func newSession(_ request: Experimental.NewSessionRequest, timeout: Duration? = nil)"))
      #expect(
        client.contains(
          "func forkSession(_ request: Experimental.ForkSessionRequest, timeout: Duration? = nil)"))
      #expect(
        client.contains(
          "await route(Experimental.MessageMcpRequest.self, experimentalHandlers.messageMcpHandler)"
        ))
      #expect(agent.contains("await bindPrompt(Experimental.PromptRequest.self"))
      #expect(agent.contains("throw ACPRPCError(code: .methodNotFound"))
      for source in [client, agent] {
        #expect(!source.contains("func initialize("))
        #expect(!source.contains("func cancelSession("))
        #expect(!source.contains("ProxySuccessor"))
        #expect(!source.contains("CancelRequestNotification"))
      }
    }
  }

  @Test func rejectsUnknownKeywordInsideNestedSchema() throws {
    try withInputs { root in
      try updateJSON(root.appending(path: "experimental/schema.unstable.json")) { object in
        var definitions = try #require(object["$defs"] as? [String: [String: Any]])
        var request = try #require(definitions["MessageMcpRequest"])
        var consequence = try #require(request["then"] as? [String: Any])
        consequence["unhandledKeyword"] = true
        request["then"] = consequence
        definitions["MessageMcpRequest"] = request
        object["$defs"] = definitions
      }
      do {
        _ = try SchemaInputs(root: root)
        Issue.record("Expected schema loading to fail")
      } catch let error as GeneratorError {
        #expect(error.description.contains("MessageMcpRequest/then"))
        #expect(error.description.contains("unhandledKeyword"))
      }
    }
  }

  @Test func validatesFullOperationIdentity() throws {
    try withInputs { root in
      let adoption = root.appending(path: "method-adoption.json")
      try updateJSON(adoption) { object in
        var operations = try #require(object["operations"] as? [[String: Any]])
        operations.append(try #require(operations.first))
        object["operations"] = operations
      }
      #expect(throws: GeneratorError.self) { _ = try SchemaInputs(root: root) }

      try updateJSON(adoption) { object in
        var operations = try #require(object["operations"] as? [[String: Any]])
        operations.removeLast()
        operations[0]["receivingSide"] = "client"
        object["operations"] = operations
      }
      #expect(throws: GeneratorError.self) { _ = try SchemaInputs(root: root) }
    }
  }

  @Test func comparesNestedJSONValuesAcrossTypes() throws {
    let left = try JSONSerialization.jsonObject(
      with: Data(
        #"{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false,"count":1,"items":[null,"a",true]}"#
          .utf8))
    let right = try JSONSerialization.jsonObject(
      with: Data(
        #"{"items":[null,"a",true],"count":1.0,"terminal":false,"fs":{"writeTextFile":false,"readTextFile":false}}"#
          .utf8))
    let boolVsInt = try JSONSerialization.jsonObject(
      with: Data(
        #"{"fs":{"readTextFile":0,"writeTextFile":false},"terminal":false,"count":1,"items":[null,"a",true]}"#
          .utf8))
    #expect(jsonValuesEqual(left, right))
    #expect(!jsonValuesEqual(left, boolVsInt))
    #expect(!jsonValuesEqual(true, 1))
    #expect(!jsonValuesEqual(false, 0))
    #expect(!jsonValuesEqual(NSNumber(value: true), NSNumber(value: Int8(1))))
    #expect(!jsonValuesEqual(NSNumber(value: false), NSNumber(value: Int8(0))))
    #expect(jsonValuesEqual(NSNumber(value: Int8(1)), 1))
    #expect(jsonValuesEqual(NSNull(), NSNull()))
    #expect(!jsonValuesEqual(NSNull(), false))
    #expect(jsonValuesEqual(Int64.max, NSNumber(value: Int64.max)))
    #expect(!jsonValuesEqual(NSNumber(value: Int64.max), NSNumber(value: Int64.max - 1)))
    #expect(jsonValuesEqual(UInt64.max, NSNumber(value: UInt64.max)))
    #expect(!jsonValuesEqual(NSNumber(value: UInt64.max), NSNumber(value: UInt64.max - 1)))
    #expect(!jsonValuesEqual(Double.nan, Double.nan))
    #expect(
      !jsonValuesEqual(
        NSDecimalNumber(string: "1.0000000000000000001"),
        NSDecimalNumber(string: "1.0000000000000000002")))
    #expect(
      jsonValuesEqual(
        NSDecimalNumber(string: "1.0000000000000000001"),
        NSDecimalNumber(string: "1.0000000000000000001")))
  }

  @Test func mergesEqualInheritedIntersectionsAndRejectsConflicts() throws {
    let base = Schema(
      [
        "type": "object",
        "additionalProperties": false,
        "properties": ["name": ["type": "string"]],
      ], at: "Base")
    let matching = Schema(
      [
        "allOf": [["$ref": "#/$defs/Base"]],
        "additionalProperties": false,
        "properties": ["extra": ["type": "boolean"]],
      ], at: "Matching")
    var planner = Planner(definitions: ["Base": base, "Matching": matching])
    let plan = try planner.plan(surface: .stable, operations: [])
    #expect(plan.declarations.contains { $0.name == "Matching" })

    let conflicting = Schema(
      [
        "allOf": [["$ref": "#/$defs/Base"]],
        "additionalProperties": true,
      ], at: "Conflicting")
    var failing = Planner(definitions: ["Base": base, "Conflicting": conflicting])
    do {
      _ = try failing.plan(surface: .stable, operations: [])
      Issue.record("Expected conflicting inherited intersection to fail")
    } catch let error as GeneratorError {
      #expect(error.description.contains("unsupported inherited intersection"))
    }
  }

  @Test func sanitizesDocumentationMarkup() {
    let source = """
      */ @Directive ``Symbol`` <div> and [relative](./foo.md)
      - Parameter title: value
      [absolute](https://example.com/doc)
      """
    let doc = SwiftSource.doc(source, fallback: "")
    #expect(!doc.contains("*/"))
    #expect(!doc.contains("@Directive"))
    #expect(!doc.contains("``"))
    #expect(!doc.contains("<div>"))
    #expect(!doc.contains("./foo.md"))
    #expect(!doc.contains("- Parameter"))
    #expect(doc.contains("relative"))
    #expect(doc.contains("[absolute](https://example.com/doc)"))
    #expect(doc.split(separator: "\n").allSatisfy { $0.hasPrefix("///") })
  }

  private func withScratch(_ action: (URL) throws -> Void) throws {
    let path = Self.repository.appending(path: ".build/acp-generator-test-\(UUID())")
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: path) }
    try action(path)
  }

  private func withInputs(_ action: (URL) throws -> Void) throws {
    try withScratch { scratch in
      let root = scratch.appending(path: "schema")
      try FileManager.default.copyItem(at: Self.schemaRoot, to: root)
      try action(root)
    }
  }

  private func updateJSON(
    _ url: URL, _ mutate: (inout [String: Any]) throws -> Void
  ) throws {
    var object = try #require(
      JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    try mutate(&object)
    try JSONSerialization.data(withJSONObject: object).write(to: url)
  }
}
