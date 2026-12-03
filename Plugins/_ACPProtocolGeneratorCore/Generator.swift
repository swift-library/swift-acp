// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// Generates the ACP Swift protocol declarations and their API inventory.
public enum ACPProtocolSourceGenerator {
  /// Selects the target outputs to generate.
  public enum OutputKind: String, Sendable {
    /// Stable and experimental schema types and typed method conformances.
    case protocolTypes = "protocol"
    /// Client method policy and binding files.
    case clientBindings = "client-bindings"
    /// Agent method policy and binding files.
    case agentBindings = "agent-bindings"
    /// All protocol and binding outputs.
    case all
  }

  /// The six vendored input paths relative to the schema root.
  public static let inputPaths = [
    "upstream.lock.json", "method-adoption.json", "stable/schema.json", "stable/meta.json",
    "experimental/schema.unstable.json", "experimental/meta.unstable.json",
  ]

  /// Returns the exact paths produced by the selected generation mode.
  public static func outputPaths(for kind: OutputKind) -> [String] {
    switch kind {
    case .protocolTypes:
      return ["ACPProtocol+Generated.swift"]
        + Surface.allCases.flatMap { surface in
          let namespace = surface.namespace
          return (1...4).map { "\(namespace)/ACPProtocol+\(namespace)Types\($0).swift" }
            + ["\(namespace)/ACPProtocol+\(namespace)Methods.swift"]
        }
    case .clientBindings:
      return bindingPaths("ACPClient")
    case .agentBindings:
      return bindingPaths("ACPAgent")
    case .all:
      return outputPaths(for: .protocolTypes) + outputPaths(for: .clientBindings)
        + outputPaths(for: .agentBindings)
    }
  }

  /// Validates, plans, and writes the selected outputs. I/O and schema failures are thrown.
  @discardableResult
  public static func generate(
    schemaRoot: URL, outputRoot: URL, kind: OutputKind, inventoryURL: URL? = nil
  ) throws -> [URL] {
    let inputs = try SchemaInputs(root: schemaRoot)
    var files: [String: String] = [:]
    var plans: [SurfacePlan] = []
    let needsProtocol = kind == .protocolTypes || kind == .all
    if needsProtocol || inventoryURL != nil {
      if needsProtocol {
        files["ACPProtocol+Generated.swift"] = SwiftSource.header + "\n\n" + support
      }
      for surface in Surface.allCases {
        let definitions = inputs.roots[surface]!.map("$defs")
        let operations = inputs.operations.filter { $0.surface == surface }
        var planner = Planner(definitions: definitions)
        let plan = try planner.plan(surface: surface, operations: operations)
        plans.append(plan)
        if needsProtocol {
          try emitProtocol(plan, emitter: Emitter(definitions: definitions), into: &files)
        }
      }
    }
    if kind == .clientBindings || kind == .all {
      emitBindings("ACPClient", operations: inputs.operations, into: &files)
    }
    if kind == .agentBindings || kind == .all {
      emitBindings("ACPAgent", operations: inputs.operations, into: &files)
    }

    var written: [URL] = []
    for path in outputPaths(for: kind) {
      let destination = outputRoot.appending(path: path)
      guard let source = files[path] else {
        throw GeneratorError("Missing generated file '\(path)'")
      }
      try write(Data((source + "\n").utf8), to: destination)
      written.append(destination)
    }
    if let inventoryURL {
      let inventory = Inventory(
        schema: "swift-acp.api-inventory.v1", upstreamTag: inputs.tag,
        upstreamCommit: inputs.commit,
        surfaces: plans.map(Inventory.SurfaceEntry.init), operations: inputs.operations,
        bindings: inputs.operations.filter { $0.binding == .generated }.map(
          Inventory.BindingEntry.init))
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      var bytes = try encoder.encode(inventory)
      bytes.append(10)
      try write(bytes, to: inventoryURL)
      written.append(inventoryURL)
    }
    return written
  }

  private static func write(_ data: Data, to destination: URL) throws {
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: destination, options: .atomic)
  }

  private static func emitProtocol(
    _ plan: SurfacePlan, emitter: Emitter, into files: inout [String: String]
  ) throws {
    let namespace = plan.surface.namespace
    let imports = SwiftSource.header + "\n\nimport ACPRuntime\n\n"
    let chunkSize = (plan.declarations.count + 3) / 4
    for shard in 0..<4 {
      let chunk = plan.declarations.dropFirst(shard * chunkSize).prefix(chunkSize)
      let rendered = try chunk.map { try emitter.declaration($0) }.joined(separator: "\n\n")
      files["\(namespace)/ACPProtocol+\(namespace)Types\(shard + 1).swift"] =
        imports + "extension \(namespace) {\n" + SwiftSource.indent(rendered) + "\n}"
    }
    let extensions = plan.operations.map { operation in
      let method = SwiftSource.literal(operation.method)
      let descriptor = operation.kind == .request ? "ACPRequest" : "ACPNotification"
      let response =
        operation.responseType.map {
          "  /// The response payload for this method.\n  public typealias Response = \(namespace).\($0)\n\n"
        } ?? ""
      return """
        extension \(namespace).\(operation.requestType): \(descriptor) {
        \(response)  /// The wire method for this \(operation.kind.rawValue).
          public static var method: ACPMethod { \(method) }
        }
        """
    }
    files["\(namespace)/ACPProtocol+\(namespace)Methods.swift"] =
      imports + extensions.joined(separator: "\n\n")
  }

  private static func bindingPaths(_ module: String) -> [String] {
    [
      "\(module)+MethodPolicy.swift", "\(module)+StableBindings.swift",
      "\(module)+ExperimentalBindings.swift",
    ]
  }

  private static func emitBindings(
    _ module: String, operations: [Operation], into files: inout [String: String]
  ) {
    BindingEmitter(module: module, operations: operations).emit(into: &files)
  }

  private static let support = """
    import ACPRuntime
    import Foundation

    /// The stable ACP wire schema.
    public enum Stable {}

    /// The experimental ACP wire schema, including the stable operations it extends.
    public enum Experimental {}

    enum _ACPGenerated {
      static func invalid(_ decoder: any Decoder, _ reason: String) -> DecodingError {
        .dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: reason))
      }

      static func invalid(_ encoder: any Encoder, _ value: Any, _ reason: String) -> EncodingError {
        .invalidValue(value, .init(codingPath: encoder.codingPath, debugDescription: reason))
      }

      static func json(_ value: some Encodable) throws -> ACPJSONValue {
        try JSONDecoder().decode(ACPJSONValue.self, from: JSONEncoder().encode(value))
      }

      static func member(_ value: ACPJSONValue?, _ name: String) -> ACPJSONValue? {
        guard case .object(let object) = value else { return nil }
        return object[name]
      }

      static func hasType(_ value: ACPJSONValue?, oneOf types: [String]) -> Bool {
        switch value {
        case nil: return false
        case .null: return types.contains("null")
        case .bool: return types.contains("boolean")
        case .int, .uint: return types.contains("integer") || types.contains("number")
        case .double: return types.contains("number")
        case .string: return types.contains("string")
        case .array: return types.contains("array")
        case .object: return types.contains("object")
        }
      }
    }
    """
}

private struct Inventory: Encodable {
  struct SurfaceEntry: Encodable {
    let surface: Surface
    let definitions: [String]
    let declarations: [TypeEntry]

    init(_ plan: SurfacePlan) {
      surface = plan.surface
      definitions = plan.definitions
      declarations = plan.declarations.map(TypeEntry.init)
    }
  }

  struct TypeEntry: Encodable {
    struct Member: Encodable {
      let name: String
      let type: String?
    }

    let name: String
    let alias: String?
    let fields: [Member]?
    let cases: [Member]?

    init(_ declaration: Declaration) {
      name = declaration.name
      switch declaration.body {
      case .alias(let type):
        alias = type
        fields = nil
        cases = nil
      case .object(let object):
        alias = nil
        var members = object.fields.map { Member(name: $0.name, type: $0.declaredType) }
        if let extra = object.extraType {
          members.append(Member(name: "additionalProperties", type: "[String: \(extra)]"))
        }
        fields = members
        cases = nil
      case .union(let union):
        alias = nil
        fields = nil
        var members = union.variants.map { Member(name: $0.name, type: $0.type) }
        if union.unknown {
          members.append(Member(name: "unknown", type: "(type: String, payload: ACPJSONObject)"))
        }
        cases = members
      case .strings(let variants, let open):
        alias = nil
        fields = nil
        cases =
          variants.map { Member(name: $0.name, type: nil) }
          + (open ? [Member(name: "unknown", type: "String")] : [])
      }
    }
  }

  struct BindingEntry: Encodable {
    let identity: [String]
    let name: String
    let capabilities: [String]

    init(_ operation: Operation) {
      identity = operation.key
      name = BindingEmitter.name(for: operation)
      capabilities = BindingEmitter.capabilities(for: operation)
    }
  }

  let schema: String
  let upstreamTag: String
  let upstreamCommit: String
  let surfaces: [SurfaceEntry]
  let operations: [Operation]
  let bindings: [BindingEntry]
}
