// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

struct Field {
  enum Presence {
    case required
    case optional
    case patch
    case defaulted
    case constant
  }

  let name: String
  let type: String
  let schema: Schema
  let presence: Presence
  let defaultValue: String?
  let required: Bool
  let itemType: String?

  var swiftName: String { SwiftSource.identifier(name) }

  var declaredType: String {
    switch presence {
    case .optional: return "\(type)?"
    case .patch: return "ACPNullablePatch<\(type)>"
    default: return type
    }
  }
}

struct ObjectPlan {
  let fields: [Field]
  let schema: Schema
  let extraType: String?
  let forbiddenExtras: Bool
  let methodPayload: Bool
}

struct Variant {
  let name: String
  let type: String
  let schema: Schema
  let tag: String?
}

struct UnionPlan {
  let variants: [Variant]
  let discriminator: String?
  let unknown: Bool
  let unknownSchema: Schema?
  let alternativeWithUnknownTag: String?
  let exclusive: Bool
  // Method payloads are discriminated by a sibling of the entire union.
  let methodFallback: String?
}

struct Declaration {
  enum Body {
    case alias(String)
    case object(ObjectPlan)
    case union(UnionPlan)
    case strings([Variant], open: Bool)
  }

  let name: String
  let description: String?
  let body: Body
}

struct SurfacePlan {
  let surface: Surface
  let definitions: [String]
  let declarations: [Declaration]
  let operations: [Operation]
}

struct Planner {
  static let runtimeTypes: [String: String] = [
    "ProtocolVersion": "ACPProtocolVersion",
    "RequestId": "ACPRequestID",
    "ErrorCode": "ACPErrorCode",
    "Error": "ACPRPCError",
    "SessionId": "ACPSessionID",
    "ToolCallId": "ACPToolCallID",
    "TerminalId": "ACPTerminalID",
    "PermissionOptionId": "ACPPermissionOptionID",
    "ElicitationId": "ACPElicitationID",
    "McpServerAcpId": "ACPMcpServerAcpID",
    "McpRequestId": "ACPMcpRequestID",
    "AuthMethodId": "ACPAuthMethodID",
    "ProviderId": "ACPProviderID",
    "SessionModeId": "ACPSessionModeID",
    "SessionConfigId": "ACPSessionConfigID",
    "SessionConfigValueId": "ACPSessionConfigValueID",
    "SessionConfigGroupId": "ACPSessionConfigGroupID",
    "MessageId": "ACPMessageID",
    "PlanId": "ACPPlanID",
    "CompactionId": "ACPCompactionID",
    "CursorId": "ACPCursorID",
  ]

  // The schemas use discriminators for closed unions as well as extensible ones.
  private static let extensibleDiscriminators: Set<String> = [
    "AuthMethod", "ContentBlock", "McpServer", "PlanUpdateContent", "SessionConfigOption",
    "SessionUpdate", "ToolCallContent",
  ]

  private static let envelopes: [String: (Operation.Side, Operation.Kind)] = [
    "AgentRequest": (.client, .request),
    "AgentNotification": (.client, .notification),
    "ClientRequest": (.agent, .request),
    "ClientNotification": (.agent, .notification),
    "ProxyRequest": (.proxy, .request),
    "ProxyNotification": (.proxy, .notification),
  ]

  let definitions: [String: Schema]
  private(set) var declarations: [String: Declaration] = [:]

  init(definitions: [String: Schema]) {
    self.definitions = definitions
  }

  mutating func plan(surface: Surface, operations: [Operation]) throws -> SurfacePlan {
    let names = definitions.keys.sorted()
    for name in names {
      let schema = definitions[name]!
      if let runtimeType = Self.runtimeTypes[name] {
        declarations[name] = Declaration(
          name: name, description: schema.description, body: .alias(runtimeType))
      } else {
        if name.hasSuffix("Id"), schema.types == ["string"] {
          throw schema.failure("missing canonical runtime ID mapping")
        }
        let envelope = Self.envelopes[name].map { side, kind in
          operations.filter { $0.receivingSide == side && $0.kind == kind }
        }
        _ = try declare(
          name, schema, nominal: operations.contains { $0.requestType == name },
          envelopeOperations: envelope)
      }
    }
    return SurfacePlan(
      surface: surface, definitions: names,
      declarations: declarations.values.sorted { $0.name < $1.name },
      operations: operations)
  }

  private mutating func declare(
    _ name: String, _ schema: Schema, nominal: Bool = false,
    envelopeOperations: [Operation]? = nil
  ) throws -> String {
    guard declarations[name] == nil else {
      throw schema.failure("duplicate generated name \(name)")
    }
    let body: Declaration.Body
    if !nominal, let reference = try directReference(schema) {
      body = .alias(Self.runtimeTypes[reference] ?? reference)
    } else {
      let flattened = try expandingAllOf(schema)
      if !flattened.alternatives.isEmpty {
        body = try planUnion(flattened, named: name)
      } else if flattened.types.contains("object"),
        flattened.raw["additionalProperties"] == nil
          || !flattened.properties.isEmpty || nominal
      {
        body = .object(try object(flattened, named: name, envelopeOperations: envelopeOperations))
      } else if nominal {
        throw schema.failure("method payload requires a nominal object or union")
      } else {
        body = .alias(try simpleType(flattened, named: name))
      }
    }
    declarations[name] = Declaration(name: name, description: schema.description, body: body)
    return name
  }

  private func directReference(_ schema: Schema) throws -> String? {
    let refs = schema.list("allOf")
    if !refs.isEmpty && (refs.count != 1 || refs[0].reference == nil) {
      return nil
    }
    let annotations: Set<String> = [
      "$ref", "allOf", "description", "title", "x-side", "x-method", "default",
      "x-deserialize-default-on-error", "x-deserialize-default-on-null",
      "x-deserialize-skip-invalid-items",
    ]
    guard Set(schema.raw.keys).isSubset(of: annotations) else { return nil }
    return schema.reference ?? refs.first?.reference
  }

  private func merging(_ inherited: Schema, into local: Schema) throws -> Schema {
    var properties = inherited.properties.mapValues(\.raw)
    for (name, property) in local.properties {
      if let prior = inherited.properties[name] {
        let propertyConstraints = property.raw.keys.filter {
          !["description", "title"].contains($0)
        }
        let priorConstraints = prior.raw.keys.filter { !["description", "title"].contains($0) }
        let narrowsType =
          !property.types.isEmpty && Set(property.types).isSubset(of: Set(prior.types))
        guard
          narrowsType || property.raw["const"] != nil || property.types == ["null"]
            || Set(propertyConstraints).isDisjoint(with: priorConstraints)
        else { throw local.failure("unsupported inherited property intersection at \(name)") }
        if property.raw["const"] != nil || property.types == ["null"] {
          properties[name] = property.raw
        } else {
          properties[name] = prior.raw.merging(property.raw) { _, rhs in rhs }
        }
      } else {
        properties[name] = property.raw
      }
    }
    let exclusions = Set([
      "properties", "required", "description", "title", "allOf", "$ref", "x-side", "x-method",
      "x-docs-ignore",
    ])
    var raw = inherited.raw.filter { !exclusions.contains($0.key) }
    for (key, value) in local.raw where !exclusions.contains(key) {
      if let prior = raw[key],
        !NSDictionary(dictionary: ["value": prior]).isEqual(to: ["value": value])
      {
        throw local.failure("unsupported inherited intersection of '\(key)'")
      }
      raw[key] = value
    }
    if !properties.isEmpty { raw["properties"] = properties }
    let required = inherited.required.union(local.required)
    if !required.isEmpty { raw["required"] = required.sorted() }
    raw["description"] = local.description ?? inherited.description
    raw["title"] = local.raw["title"]
    raw["allOf"] = local.raw["allOf"]
    raw["$ref"] = local.raw["$ref"]
    return Schema(raw, at: local.path)
  }

  private func expandingAllOf(_ schema: Schema, visited: Set<String> = []) throws -> Schema {
    var result = schema.replacing([:], removing: ["allOf", "$ref"])
    var parts = schema.list("allOf")
    if let reference = schema.reference {
      parts.insert(Schema(["$ref": "#/$defs/\(reference)"], at: schema.path), at: 0)
    }
    for part in parts {
      if let reference = part.reference, let definition = definitions[reference] {
        guard !visited.contains(reference) else { throw schema.failure("cyclic allOf inheritance") }
        let inherited = try expandingAllOf(definition, visited: visited.union([reference]))
        result = try merging(inherited, into: result)
      } else {
        result = try merging(expandingAllOf(part, visited: visited), into: result)
      }
    }
    return result
  }

  private mutating func planUnion(_ schema: Schema, named name: String) throws -> Declaration.Body {
    let alternatives = schema.alternatives
    if alternatives.allSatisfy({ $0.types == ["string"] }),
      alternatives.allSatisfy({ $0.string("const") != nil || $0.string("title") == "other" })
    {
      let open = alternatives.contains { $0.string("const") == nil }
      let known = alternatives.compactMap { branch -> Variant? in
        guard let tag = branch.string("const") else { return nil }
        let name = open && tag == "unknown" ? "unknownValue" : SwiftSource.camel(tag)
        return Variant(name: name, type: "String", schema: branch, tag: tag)
      }
      return .strings(known, open: open)
    }

    let common = schema.replacing([:], removing: ["anyOf", "oneOf", "discriminator"])
    let tagKeys = Set(
      alternatives.flatMap { branch in
        branch.properties.keys.filter { branch.properties[$0]?.string("const") != nil }
      })
    let discriminator =
      schema.child("discriminator")?.string("propertyName")
      ?? (tagKeys.count == 1 ? tagKeys.first : nil)
    if tagKeys.count > 1 || (tagKeys.first != nil && tagKeys.first != discriminator) {
      throw schema.failure("ambiguous union discriminator")
    }
    var variants: [Variant] = []
    var unknownSchema: Schema?
    var alternativeWithUnknownTag: String?
    for (index, branch) in alternatives.enumerated() {
      let tag = discriminator.flatMap { branch.properties[$0]?.string("const") }
      let title = branch.string("title")
      if let discriminator, title == "other", tag == nil {
        guard branch.properties[discriminator]?.types == ["string"], branch.child("not") != nil
        else { throw branch.failure("unrecognized discriminator fallback") }
        unknownSchema = try merging(common, into: branch)
        continue
      }
      let reference = branch.reference ?? branch.list("allOf").first?.reference
      let caseName =
        tag == "unknown"
        ? "unknown" + SwiftSource.upper(discriminator ?? "")
        : SwiftSource.camel(tag ?? title ?? reference ?? "variant_\(index + 1)")
      if branch.child("not") != nil, tag == nil { alternativeWithUnknownTag = caseName }
      let contextual = common.replacing(
        [:],
        removing: [
          "description", "title", "$schema", "$defs", "x-docs-ignore", "x-side", "x-method",
        ])
      let type: String
      let isDirectReference = try directReference(branch) != nil
      if let reference, contextual.raw.isEmpty,
        Set(branch.properties.keys).isSubset(of: Set(discriminator.map { [$0] } ?? [])),
        tag != nil || isDirectReference
      {
        type = Self.runtimeTypes[reference] ?? reference
      } else {
        let product = try merging(contextual, into: branch)
        if product.types == ["object"] || !product.properties.isEmpty
          || !product.alternatives.isEmpty
        {
          let payloadName = name + SwiftSource.upper(caseName) + "Payload"
          type = try declare(payloadName, product)
        } else {
          type = try simpleType(product, named: name + SwiftSource.upper(caseName))
        }
      }
      variants.append(Variant(name: caseName, type: type, schema: branch, tag: tag))
    }
    guard Set(variants.map(\.name)).count == variants.count else {
      throw schema.failure("duplicate union cases")
    }
    return .union(
      UnionPlan(
        variants: variants, discriminator: discriminator,
        unknown: discriminator != nil
          && (unknownSchema != nil || Self.extensibleDiscriminators.contains(name)),
        unknownSchema: unknownSchema, alternativeWithUnknownTag: alternativeWithUnknownTag,
        exclusive: schema.raw["oneOf"] != nil, methodFallback: nil))
  }

  private mutating func methodPayload(
    _ name: String, schema: Schema, operations: [Operation]
  ) throws -> String {
    let branches = schema.nonNull.alternatives.flatMap { $0.alternatives }
    let extensionTypes: Set<String> = ["ExtRequest", "ExtNotification"]
    var fallback: Variant?
    var variants: [Variant] = []
    for branch in branches {
      guard let reference = try directReference(branch) else {
        throw branch.failure("expected a direct method payload reference")
      }
      let caseName = SwiftSource.camel(branch.string("title") ?? reference)
      if extensionTypes.contains(reference) {
        fallback = Variant(name: caseName, type: reference, schema: branch, tag: nil)
      } else {
        guard let operation = operations.first(where: { $0.requestType == reference }) else {
          throw branch.failure("method payload has no adoption entry for this envelope")
        }
        variants.append(
          Variant(name: caseName, type: reference, schema: branch, tag: operation.method))
      }
    }
    guard variants.count == operations.count, !variants.isEmpty,
      Set(variants.compactMap(\.tag)).count == variants.count
    else {
      throw schema.failure("method payload cases do not match the envelope's adopted operations")
    }
    let raw = fallback ?? Variant(name: "raw", type: "ACPJSONValue", schema: schema, tag: nil)
    variants.append(raw)
    guard Set(variants.map(\.name)).count == variants.count else {
      throw schema.failure("duplicate method payload case")
    }
    declarations[name] = Declaration(
      name: name, description: schema.description,
      body: .union(
        UnionPlan(
          variants: variants, discriminator: nil, unknown: false, unknownSchema: nil,
          alternativeWithUnknownTag: nil, exclusive: false, methodFallback: raw.name)))
    return name
  }

  private mutating func object(
    _ schema: Schema, named name: String, envelopeOperations: [Operation]?
  ) throws -> ObjectPlan {
    let keys = schema.properties.keys.sorted {
      ($0 == "_meta" ? 1 : 0, $0) < ($1 == "_meta" ? 1 : 0, $1)
    }
    let patchMembers = Set(
      (schema.description ?? "").components(separatedBy: "\n\n").flatMap { paragraph in
        guard let declaration = paragraph.range(of: "have patch semantics:") else {
          return [String]()
        }
        let marked = paragraph[..<declaration.lowerBound].split(
          separator: "`", omittingEmptySubsequences: false)
        return marked.enumerated().compactMap {
          $0.offset.isMultiple(of: 2) ? nil : String($0.element)
        }
      })
    var fields: [Field] = []
    for key in keys {
      let field = schema.properties[key]!
      let typeName = name + SwiftSource.upper(SwiftSource.camel(key)) + "Value"
      let type: String
      if key == "params", let envelopeOperations {
        type = try methodPayload(typeName, schema: field, operations: envelopeOperations)
      } else {
        type = try simpleType(field.nonNull, named: typeName)
      }
      let required = schema.required.contains(key)
      let comment = (field.description ?? "").lowercased()
      let patch =
        field.nullable
        && (patchMembers.contains(key) || comment.contains("set to null to clear")
          || (comment.contains("omitted") && comment.contains("unchanged")
            && comment.contains("clears")))
      let defaultValue = try field.raw["default"].map { try literal($0, for: field, type: type) }
      let presence: Field.Presence
      if field.raw["const"] != nil {
        presence = .constant
      } else if patch {
        presence = .patch
      } else if defaultValue != nil {
        presence = .defaulted
      } else {
        presence = required ? .required : .optional
      }
      let itemType =
        field.flag("x-deserialize-skip-invalid-items")
        ? try field.child("items").map { try simpleType($0, named: typeName + "Item") } : nil
      if field.flag("x-deserialize-skip-invalid-items"), itemType == nil {
        throw field.failure("skip-invalid-items requires an array")
      }
      fields.append(
        Field(
          name: key, type: type, schema: field, presence: presence,
          defaultValue: defaultValue, required: required, itemType: itemType))
    }
    let extraType: String?
    if schema.flag("additionalProperties") || schema.flag("unevaluatedProperties") {
      extraType = "ACPJSONValue"
    } else if let extra = schema.child("additionalProperties") {
      extraType = try simpleType(extra, named: name + "AdditionalValue")
    } else {
      extraType = nil
    }
    return ObjectPlan(
      fields: fields, schema: schema, extraType: extraType,
      forbiddenExtras: schema.raw["additionalProperties"] as? Bool == false
        || schema.raw["unevaluatedProperties"] as? Bool == false,
      methodPayload: envelopeOperations != nil)
  }

  private mutating func simpleType(_ schema: Schema, named name: String) throws -> String {
    if let reference = try directReference(schema) {
      return Self.runtimeTypes[reference] ?? reference
    }
    if !schema.alternatives.isEmpty {
      if schema.alternatives.count == 1 && schema.properties.isEmpty {
        return try simpleType(schema.alternatives[0], named: name)
      }
      return try declare(name, schema)
    }
    let expanded = try expandingAllOf(schema)
    switch expanded.types.first {
    case "string": return "String"
    case "boolean": return "Bool"
    case "number": return "Double"
    case "integer":
      switch expanded.string("format") {
      case "uint16": return "UInt16"
      case "uint32": return "UInt32"
      case "uint64": return "UInt64"
      case "int32": return "Int32"
      default: return "Int64"
      }
    case "array":
      guard let item = expanded.child("items") else {
        throw expanded.failure("array is missing items")
      }
      let type = try simpleType(item, named: name + "Item")
      return "[\(type)]"
    case "object":
      if !expanded.properties.isEmpty { return try declare(name, expanded) }
      if let additional = expanded.child("additionalProperties") {
        let type = try simpleType(additional, named: name + "Value")
        return "[String: \(type)]"
      }
      return "ACPJSONObject"
    case "null", nil: return "ACPJSONValue"
    default: throw expanded.failure("cannot map schema to a Swift type")
    }
  }

  private func literal(_ value: Any, for schema: Schema, type: String) throws -> String {
    if let object = value as? [String: Any] {
      guard let ref = try directReference(schema), let target = definitions[ref] else {
        if object.isEmpty { return "[:]" }
        throw schema.failure("unsupported dictionary default")
      }
      let arguments = try object.keys.sorted().compactMap { key -> String? in
        guard let field = target.properties[key], let value = object[key] else {
          throw schema.failure("undefined default member \(key)")
        }
        if let fieldDefault = field.raw["default"],
          NSDictionary(dictionary: ["value": fieldDefault]).isEqual(to: ["value": value])
        {
          return nil
        }
        let memberType = try directReference(field) ?? ""
        return "\(SwiftSource.identifier(key)): \(try literal(value, for: field, type: memberType))"
      }
      return "\(type)(\(arguments.joined(separator: ", ")))"
    }
    if let array = value as? [Any], array.isEmpty { return "[]" }
    if let string = value as? String {
      if type == "String" { return SwiftSource.literal(string) }
      return ".\(SwiftSource.identifier(SwiftSource.camel(string)))"
    }
    if let boolean = value as? Bool, schema.types.contains("boolean") {
      return boolean ? "true" : "false"
    }
    if let number = value as? NSNumber { return number.stringValue }
    throw schema.failure("unsupported default value")
  }
}
