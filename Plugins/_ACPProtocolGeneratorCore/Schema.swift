// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// A schema or generation failure annotated with its location.
public struct GeneratorError: Error, CustomStringConvertible {
  /// The diagnostic including the failing schema location.
  public let description: String

  /// Creates a diagnostic for a generator input or output.
  public init(_ description: String) {
    self.description = description
  }
}

struct Schema {
  let raw: [String: Any]
  let path: String

  init(_ raw: [String: Any], at path: String) {
    self.raw = raw
    self.path = path
  }

  var description: String? { string("description") }
  var required: Set<String> { Set(raw["required"] as? [String] ?? []) }
  var properties: [String: Schema] { map("properties") }
  var alternatives: [Schema] { list("oneOf") + list("anyOf") }
  var reference: String? { string("$ref").map { String($0.dropFirst("#/$defs/".count)) } }
  var types: [String] {
    if let type = string("type") { return [type] }
    return raw["type"] as? [String] ?? []
  }

  var nullable: Bool {
    types.contains("null") || alternatives.contains { $0.types == ["null"] }
  }

  var nonNull: Schema {
    var copy = raw
    if types.count > 1 { copy["type"] = types.first { $0 != "null" } }
    for key in ["oneOf", "anyOf"] where raw[key] != nil {
      let branches = list(key).filter { $0.types != ["null"] }
      copy[key] = branches.isEmpty ? nil : branches.map(\.raw)
    }
    return Schema(copy, at: path)
  }

  func string(_ key: String) -> String? { raw[key] as? String }
  func flag(_ key: String) -> Bool { raw[key] as? Bool == true }
  func child(_ key: String) -> Schema? {
    (raw[key] as? [String: Any]).map { Schema($0, at: "\(path)/\(key)") }
  }

  func map(_ key: String) -> [String: Schema] {
    let values = raw[key] as? [String: [String: Any]] ?? [:]
    return Dictionary(
      uniqueKeysWithValues: values.map { (name, value) in
        (name, Schema(value, at: "\(path)/\(key)/\(name)"))
      })
  }

  func list(_ key: String) -> [Schema] {
    (raw[key] as? [[String: Any]] ?? []).enumerated().map { index, value in
      Schema(value, at: "\(path)/\(key)/\(index)")
    }
  }

  func replacing(_ values: [String: Any], removing keys: [String] = []) -> Schema {
    var copy = raw
    for key in keys { copy.removeValue(forKey: key) }
    copy.merge(values) { _, rhs in rhs }
    return Schema(copy, at: path)
  }

  func validate(definitions: Set<String>) throws {
    let annotations: Set<String> = [
      "$schema", "description", "title", "default", "x-docs-ignore", "x-side", "x-method",
      "x-deserialize-default-on-error", "x-deserialize-default-on-null",
      "x-deserialize-skip-invalid-items",
    ]
    let applicators: Set<String> = [
      "$defs", "$ref", "type", "properties", "required", "items", "format", "minimum", "maximum",
      "allOf", "oneOf", "anyOf", "discriminator", "enum", "const", "additionalProperties",
      "unevaluatedProperties", "not", "if", "then", "minLength", "minItems",
    ]
    if let key = raw.keys.sorted().first(where: {
      !annotations.contains($0) && !applicators.contains($0)
    }) {
      throw failure("unsupported keyword '\(key)'")
    }
    if raw["$ref"] != nil {
      guard string("$ref")?.hasPrefix("#/$defs/") == true, let reference,
        definitions.contains(reference)
      else { throw failure("unresolved local reference") }
    }
    let validTypes = Set(["object", "array", "string", "boolean", "null", "number", "integer"])
    if raw["type"] != nil,
      types.isEmpty || !Set(types).isSubset(of: validTypes)
        || (types.count > 1 && (types.count != 2 || !nullable))
    {
      throw failure("unsupported type \(types)")
    }
    if let format = string("format"),
      !["uri", "double", "int32", "int64", "uint16", "uint32", "uint64"].contains(format)
    {
      throw failure("unsupported format '\(format)'")
    }
    if let discriminator = child("discriminator"),
      Set(discriminator.raw.keys) != ["propertyName"] || discriminator.string("propertyName") == nil
    {
      throw failure("unsupported discriminator")
    }
    for key in ["$defs", "properties"] where raw[key] != nil {
      guard raw[key] is [String: [String: Any]] else { throw failure("invalid \(key) map") }
      let children = map(key)
      for name in children.keys.sorted() {
        try children[name]?.validate(definitions: definitions)
      }
    }
    for key in ["allOf", "oneOf", "anyOf"] where raw[key] != nil {
      guard !list(key).isEmpty else { throw failure("empty or invalid \(key)") }
      for schema in list(key) { try schema.validate(definitions: definitions) }
    }
    for key in ["items", "not", "if", "then", "additionalProperties", "unevaluatedProperties"]
    where raw[key] != nil {
      if let schema = child(key), key != "unevaluatedProperties" {
        try schema.validate(definitions: definitions)
      } else if !(["additionalProperties", "unevaluatedProperties"].contains(key)
        && raw[key] is Bool)
      {
        throw failure("unsupported value for \(key)")
      }
    }
    if (raw["if"] == nil) != (raw["then"] == nil) {
      throw failure("'if' and 'then' must occur together")
    }
    if raw["oneOf"] != nil, raw["anyOf"] != nil {
      throw failure("cannot combine sibling oneOf and anyOf")
    }
  }

  func failure(_ message: String) -> GeneratorError { GeneratorError("\(path): \(message)") }
}

enum Surface: String, CaseIterable, Codable {
  case stable
  case experimental

  var namespace: String { rawValue.capitalized }

  var schemaPath: String {
    self == .stable ? "stable/schema.json" : "experimental/schema.unstable.json"
  }
  var metaPath: String {
    self == .stable ? "stable/meta.json" : "experimental/meta.unstable.json"
  }
}

struct Operation: Codable, Equatable {
  enum Side: String, CaseIterable, Codable {
    case agent
    case client
    case `protocol`
    case proxy
  }

  enum Kind: String, Codable {
    case request
    case notification
  }

  enum Binding: String, Codable {
    case generated
    case manual
    case excluded
    case runtime
  }

  let surface: Surface
  let receivingSide: Side
  let method: String
  let kind: Kind
  let binding: Binding
  let requestType: String
  let responseType: String?

  var key: [String] { [surface.rawValue, receivingSide.rawValue, method, kind.rawValue] }
}

struct SchemaInputs {
  private struct Lock: Decodable {
    struct Upstream: Decodable {
      let tag: String
      let commit: String
    }
    let schema: String
    let upstream: Upstream
  }

  private struct Adoption: Decodable {
    let schema: String
    let upstreamTag: String
    let operations: [Operation]
  }

  let tag: String
  let commit: String
  let roots: [Surface: Schema]
  let operations: [Operation]

  init(root: URL) throws {
    func read(_ path: String) throws -> Data {
      try Data(contentsOf: root.appending(path: path))
    }

    let decoder = JSONDecoder()
    let lock = try decoder.decode(Lock.self, from: read("upstream.lock.json"))
    let adoption = try decoder.decode(Adoption.self, from: read("method-adoption.json"))
    guard lock.schema == "swift-acp.acp-protocol-schema.lock.v1",
      adoption.schema == "swift-acp.method-adoption.v1", lock.upstream.tag == adoption.upstreamTag
    else { throw GeneratorError("Schema lock and method adoption metadata do not agree") }
    tag = lock.upstream.tag
    commit = lock.upstream.commit

    var keys: Set<[String]> = []
    for operation in adoption.operations {
      guard keys.insert(operation.key).inserted else {
        throw GeneratorError("Duplicate operation: \(operation.key.joined(separator: " / "))")
      }
    }
    operations = adoption.operations.sorted { $0.key.lexicographicallyPrecedes($1.key) }

    var roots: [Surface: Schema] = [:]
    for surface in Surface.allCases {
      guard
        let object = try JSONSerialization.jsonObject(with: read(surface.schemaPath))
          as? [String: Any],
        let meta = try JSONSerialization.jsonObject(with: read(surface.metaPath)) as? [String: Any],
        meta["version"] as? Int == 1
      else { throw GeneratorError("Invalid \(surface.rawValue) schema or metadata") }
      let schema = Schema(object, at: surface.schemaPath)
      let definitions = schema.map("$defs")
      guard !definitions.isEmpty else { throw schema.failure("missing definitions") }
      try schema.validate(definitions: Set(definitions.keys))
      var uncovered = Set(definitions.keys.filter { definitions[$0]?.raw["x-method"] != nil })
      let surfaceOperations = operations.filter { $0.surface == surface }
      var methodGroups: [Operation.Side: Set<String>] = [:]
      for operation in surfaceOperations {
        func matches(_ name: String) -> Bool {
          definitions[name]?.string("x-method") == operation.method
            && definitions[name]?.string("x-side") == operation.receivingSide.rawValue
        }
        guard matches(operation.requestType),
          uncovered.remove(operation.requestType) != nil,
          operation.requestType.hasSuffix("Notification") == (operation.kind == .notification)
        else {
          throw schema.failure("invalid operation \(operation.key) for \(operation.requestType)")
        }
        switch (operation.kind, operation.responseType) {
        case (.request, let response?):
          guard definitions[response] != nil else {
            throw schema.failure("undefined response \(response)")
          }
          if matches(response) { uncovered.remove(response) }
        case (.notification, nil): break
        default: throw schema.failure("unexpected response type for \(operation.key)")
        }
        methodGroups[operation.receivingSide, default: []].insert(operation.method)
      }
      guard uncovered.isEmpty else {
        throw schema.failure("unclassified operation definitions: \(uncovered.sorted())")
      }
      for side in Operation.Side.allCases {
        let group = "\(side.rawValue)Methods"
        let listed = Set((meta[group] as? [String: String] ?? [:]).values)
        guard listed == methodGroups[side, default: []] else {
          throw schema.failure("\(group) and method adoption disagree")
        }
      }
      roots[surface] = schema
    }
    self.roots = roots
  }
}

func jsonValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
  if lhs is NSNull || rhs is NSNull {
    return lhs is NSNull && rhs is NSNull
  }
  if let left = lhs as? String, let right = rhs as? String {
    return left == right
  }
  if let left = lhs as? [Any], let right = rhs as? [Any] {
    return left.count == right.count && zip(left, right).allSatisfy(jsonValuesEqual)
  }
  if let left = lhs as? [String: Any], let right = rhs as? [String: Any] {
    guard left.count == right.count else { return false }
    return left.allSatisfy { key, value in
      guard let other = right[key] else { return false }
      return jsonValuesEqual(value, other)
    }
  }
  let leftBool = jsonBoolean(lhs)
  let rightBool = jsonBoolean(rhs)
  if leftBool != nil || rightBool != nil {
    return leftBool == rightBool
  }
  if let left = JSONNumber(lhs), let right = JSONNumber(rhs) {
    return left == right
  }
  return false
}

private func jsonBoolean(_ value: Any) -> Bool? {
  if type(of: value) == Bool.self {
    return value as? Bool
  }
  if value is NSDecimalNumber {
    return nil
  }
  guard let number = value as? NSNumber else { return nil }
  #if canImport(Darwin)
    return CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : nil
  #else
    guard let encoded = try? JSONSerialization.data(withJSONObject: [number]) else { return nil }
    if encoded == Data("[true]".utf8) { return true }
    if encoded == Data("[false]".utf8) { return false }
    return nil
  #endif
}

private enum JSONNumber: Equatable {
  case signed(Int64)
  case unsigned(UInt64)
  case floating(Double)
  case decimal(Decimal)

  init?(_ value: Any) {
    if let decimal = value as? NSDecimalNumber {
      self = .decimal(decimal.decimalValue)
    } else if let decimal = value as? Decimal {
      self = .decimal(decimal)
    } else if let integer = value as? any BinaryInteger {
      if let signed = Int64(exactly: integer) {
        self = .signed(signed)
      } else if let unsigned = UInt64(exactly: integer) {
        self = .unsigned(unsigned)
      } else {
        return nil
      }
    } else if type(of: value) == Double.self, let floating = value as? Double {
      self = .floating(floating)
    } else if type(of: value) == Float.self, let floating = value as? Float {
      self = .floating(Double(floating))
    } else if let number = value as? NSNumber {
      let type = String(cString: number.objCType)
      switch type {
      case "f", "d":
        self = .floating(number.doubleValue)
      case "Q":
        let unsigned = number.uint64Value
        self = unsigned <= UInt64(Int64.max) ? .signed(Int64(unsigned)) : .unsigned(unsigned)
      default:
        self = .signed(number.int64Value)
      }
    } else {
      return nil
    }
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.signed(let a), .signed(let b)):
      return a == b
    case (.unsigned(let a), .unsigned(let b)):
      return a == b
    case (.floating(let a), .floating(let b)):
      return a == b
    case (.decimal(let a), .decimal(let b)):
      return a == b
    case (.signed(let a), .floating(let b)), (.floating(let b), .signed(let a)):
      return Double(exactly: a) == b
    case (.unsigned(let a), .floating(let b)), (.floating(let b), .unsigned(let a)):
      return Double(exactly: a) == b
    case (.signed(let a), .decimal(let b)), (.decimal(let b), .signed(let a)):
      return Decimal(a) == b
    case (.unsigned(let a), .decimal(let b)), (.decimal(let b), .unsigned(let a)):
      return Decimal(a) == b
    case (.floating(let a), .decimal(let b)), (.decimal(let b), .floating(let a)):
      guard a.isFinite else { return false }
      return Decimal(a) == b
    case (.signed, .unsigned), (.unsigned, .signed):
      return false
    }
  }
}
