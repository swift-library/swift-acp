// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

struct Emitter {
  let definitions: [String: Schema]

  func declaration(_ declaration: Declaration) throws -> String {
    let doc = SwiftSource.doc(
      declaration.description, fallback: "The ACP \(declaration.name) value.")
    let name = declaration.name
    let source: String
    switch declaration.body {
    case .alias(let type):
      source = "public typealias \(name) = \(type)"
    case .object(let plan):
      source = try object(name, plan)
    case .union(let plan):
      source = try union(name, plan)
    case .strings(let cases, let open):
      source = strings(name, cases, open: open)
    }
    return doc + "\n" + source
  }

  private func object(_ name: String, _ plan: ObjectPlan) throws -> String {
    let fields = plan.fields
    var declarations: [String] = []
    var arguments: [String] = []
    var assignments: [String] = []
    var decoding: [String] = []
    var encoding: [String] = []
    let constraints = try objectConstraints(plan)
    let extras = SwiftSource.literalList(fields.map(\.name))

    for field in fields {
      let member = field.swiftName
      let key = "ACPJSONKey(\(SwiftSource.literal(field.name)))"
      let doc = SwiftSource.doc(
        field.schema.description, fallback: "The wire field `\(field.name)`.")
      if field.presence == .constant {
        guard let constant = field.schema.string("const") else {
          throw field.schema.failure("non-string object constants are unsupported")
        }
        let literal = SwiftSource.literal(constant)
        declarations.append(doc + "\npublic var \(member): String { \(literal) }")
        decoding.append(
          """
          guard try object.decode(String.self, forKey: \(key)) == \(literal) else {
            throw _ACPGenerated.invalid(decoder, "Unexpected \(field.name)")
          }
          """)
        encoding.append("try object.encode(self.\(member), forKey: \(key))")
        continue
      }
      declarations.append(doc + "\npublic var \(member): \(field.declaredType)")
      let defaultArgument =
        field.defaultValue
        ?? {
          switch field.presence {
          case .optional: return "nil"
          case .patch: return ".omitted"
          default: return nil
          }
        }()
      arguments.append(
        "\(member): \(field.declaredType)" + (defaultArgument.map { " = " + $0 } ?? ""))
      assignments.append("self.\(member) = \(member)")
      if plan.methodPayload && field.name == "params" {
        decoding.append(
          "self.\(member) = object.contains(\(key)) ? try \(field.type)(from: object.superDecoder(forKey: \(key)), method: self.method) : nil"
        )
      } else {
        decoding.append(try decode(field, key: key))
      }
      let value = "self.\(member)"
      if field.presence == .patch {
        encoding.append("try \(value).encode(into: &object, forKey: \(key))")
      } else {
        let operation = field.presence == .optional ? "encodeIfPresent" : "encode"
        encoding.append("try object.\(operation)(\(value), forKey: \(key))")
      }
      if let check = try fieldCheck(field, value: "_checked") {
        let decoded = checking(field, check: check, method: "invalid(decoder,")
        decoding.append(decoded)
        let encoded = checking(
          field, check: check, method: "invalid(encoder, self,")
        encoding.insert(encoded, at: encoding.count - 1)
      }
    }

    if let extra = plan.extraType {
      declarations.append(
        """
        /// Additional wire members permitted by the schema.
        public var additionalProperties: [String: \(extra)]
        """)
      let position = fields.last?.name == "_meta" ? arguments.count - 1 : arguments.count
      arguments.insert("additionalProperties: [String: \(extra)] = [:]", at: position)
      assignments.append("self.additionalProperties = additionalProperties")
      decoding.append(
        """
        self.additionalProperties = [:]
        for key in object.allKeys where !\(extras).contains(key.stringValue) {
          self.additionalProperties[key.stringValue] = try object.decode(\(extra).self, forKey: key)
        }
        """)
      encoding.append(
        """
        for (key, value) in self.additionalProperties where !\(extras).contains(key) {
          try object.encode(value, forKey: ACPJSONKey(key))
        }
        """)
    }
    if plan.forbiddenExtras {
      decoding.append(
        """
        guard object.allKeys.allSatisfy({ \(extras).contains($0.stringValue) }) else {
          throw _ACPGenerated.invalid(decoder, "Unexpected object member")
        }
        """)
    }

    if let constraints {
      let keys = SwiftSource.literalList(constraints.keys)
      decoding.insert(
        """
        var wire: ACPJSONObject = [:]
        for name in \(keys) where object.contains(ACPJSONKey(name)) {
          wire[name] = try object.decode(ACPJSONValue.self, forKey: ACPJSONKey(name))
        }
        let candidate = ACPJSONValue.object(wire)
        guard \(constraints.predicate) else {
          throw _ACPGenerated.invalid(decoder, "Object violates a schema constraint")
        }
        """, at: 0)
      let members = fields.filter { constraints.keys.contains($0.name) }.map { field -> String in
        let key = SwiftSource.literal(field.name)
        if field.presence == .optional {
          return
            "if let value = self.\(field.swiftName) { wire[\(key)] = try _ACPGenerated.json(value) }"
        }
        return "wire[\(key)] = try _ACPGenerated.json(self.\(field.swiftName))"
      }
      let wire = members.isEmpty ? "let wire: ACPJSONObject = [:]" : "var wire: ACPJSONObject = [:]"
      encoding.insert(
        """
        \(wire)
        \(members.joined(separator: "\n"))
        let candidate = ACPJSONValue.object(wire)
        guard \(constraints.predicate) else {
          throw _ACPGenerated.invalid(encoder, self, "Object violates a schema constraint")
        }
        """, at: 0)
    }

    let signature =
      arguments.isEmpty
      ? "()" : "(\n" + SwiftSource.indent(arguments.joined(separator: ",\n")) + "\n)"
    let initDoc = "/// Creates a payload from its wire fields."
    declarations.append(
      """
      \(initDoc)
      public init\(signature) {
      \(SwiftSource.indent(assignments.joined(separator: "\n")))
      }
      """)
    let needsContainer = !decoding.isEmpty
    let decodeContainer =
      needsContainer
      ? "let object = try decoder.container(keyedBy: ACPJSONKey.self)"
      : "_ = try decoder.container(keyedBy: ACPJSONKey.self)"
    let encodeContainer =
      fields.isEmpty && plan.extraType == nil
      ? "_ = encoder.container(keyedBy: ACPJSONKey.self)"
      : "var object = encoder.container(keyedBy: ACPJSONKey.self)"
    declarations.append(
      """
      /// Decodes the wire fields, applying the schema's recovery and validation rules.
      public init(from decoder: any Decoder) throws {
      \(SwiftSource.indent(([decodeContainer] + decoding).joined(separator: "\n")))
      }
      """)
    declarations.append(
      """
      /// Encodes the wire fields and validates schema constraints.
      public func encode(to encoder: any Encoder) throws {
      \(SwiftSource.indent(([encodeContainer] + encoding).joined(separator: "\n")))
      }
      """)
    return """
      public struct \(name): Sendable, Equatable, Hashable, Codable {
      \(SwiftSource.indent(declarations.joined(separator: "\n\n")))
      }
      """
  }

  private func decode(_ field: Field, key: String) throws -> String {
    let schema = field.schema
    let member = "self.\(field.swiftName)"
    let defaultOnError = schema.flag("x-deserialize-default-on-error")
    let defaultOnNull = schema.flag("x-deserialize-default-on-null")
    let type = field.type
    let collectionDefault: String?
    if schema.types.contains("array") {
      collectionDefault = "[]"
    } else if schema.types.contains("object"), schema.raw["additionalProperties"] != nil {
      collectionDefault = "[:]"
    } else {
      collectionDefault = nil
    }
    let fallback = field.defaultValue ?? collectionDefault
    if defaultOnNull, fallback == nil {
      throw schema.failure("default-on-null needs a default value")
    }
    let operation: String
    if let item = field.itemType {
      operation =
        "try ACPDecodeRecovery.decodeSkippingInvalidItems(\(item).self, from: object.superDecoder(forKey: \(key)))"
    } else {
      operation = "try object.decode(\(type).self, forKey: \(key))"
    }
    let statement: String
    switch field.presence {
    case .patch:
      if field.itemType != nil {
        statement = """
          if !object.contains(\(key)) { return .omitted }
          if try object.decodeNil(forKey: \(key)) { return .null }
          return .value(\(operation))
          """
      } else {
        statement = "return try .init(from: object, forKey: \(key))"
      }
    case .optional:
      if defaultOnNull, let fallback {
        statement = """
          if !object.contains(\(key)) { return nil }
          if try object.decodeNil(forKey: \(key)) { return \(fallback) }
          return \(operation)
          """
      } else if field.itemType != nil {
        let null = schema.nullable ? "if try object.decodeNil(forKey: \(key)) { return nil }\n" : ""
        statement = "if !object.contains(\(key)) { return nil }\n" + null + "return \(operation)"
      } else if schema.nullable {
        statement = "return try object.decodeIfPresent(\(type).self, forKey: \(key))"
      } else {
        statement = "return object.contains(\(key)) ? \(operation) : nil"
      }
    case .required, .defaulted:
      if defaultOnNull, let fallback, field.itemType == nil {
        statement =
          "return try ACPDecodeRecovery.decodeDefaultOnNull(\(type).self, from: object, forKey: \(key), default: \(fallback))"
      } else if defaultOnNull, let fallback {
        statement =
          "if try object.decodeNil(forKey: \(key)) { return \(fallback) }\nreturn \(operation)"
      } else {
        statement = "return \(operation)"
      }
    case .constant:
      throw schema.failure("internal error: constant must be emitted separately")
    }
    let recoveryDefault =
      field.defaultValue
      ?? {
        switch field.presence {
        case .optional: return "nil"
        case .patch: return ".omitted"
        case .required: return collectionDefault
        default: return nil
        }
      }()
    let decoded: String
    if defaultOnError {
      guard let recoveryDefault else {
        throw schema.failure("default-on-error needs a default value")
      }
      let requiredKey =
        field.required
        ? """
        guard object.contains(\(key)) else {
          throw DecodingError.keyNotFound(\(key), .init(codingPath: decoder.codingPath, debugDescription: "Missing \(field.name)"))
        }

        """
        : ""
      let recover = """
        \(member) = ACPDecodeRecovery.decodeDefaultOnError(\(recoveryDefault), decoder: decoder, key: \(key)) {
        \(SwiftSource.indent(statement))
        }
        """
      if field.presence == .defaulted && !field.required {
        decoded = """
          if object.contains(\(key)) {
          \(SwiftSource.indent(recover))
          } else {
            \(member) = \(recoveryDefault)
          }
          """
      } else {
        decoded = requiredKey + recover
      }
    } else if field.presence == .defaulted && !field.required, let value = field.defaultValue {
      decoded = "\(member) = object.contains(\(key)) ? \(operation) : \(value)"
    } else if !statement.contains("\n"), statement.hasPrefix("return ") {
      decoded = "\(member) = \(statement.dropFirst("return ".count))"
    } else {
      decoded = """
        \(member) = try { () throws -> \(field.declaredType) in
        \(SwiftSource.indent(statement))
        }()
        """
    }
    return decoded
  }

  private func checking(
    _ field: Field, check: String, method: String
  ) -> String {
    let message = SwiftSource.literal("Invalid \(field.name)")
    let guardLine = "guard \(check) else { throw _ACPGenerated.\(method) \(message)) }"
    let member = "self.\(field.swiftName)"
    switch field.presence {
    case .optional:
      return "if let _checked = \(member) {\n\(SwiftSource.indent(guardLine))\n}"
    case .patch:
      return "if case .value(let _checked) = \(member) {\n\(SwiftSource.indent(guardLine))\n}"
    default:
      return "let _checked = \(member)\n\(guardLine)"
    }
  }

  private func fieldCheck(_ field: Field, value: String) throws -> String? {
    let schema = field.schema
    var checks: [String] = []
    if let minimum = schema.raw["minLength"] as? Int {
      checks.append("\(value).unicodeScalars.count >= \(minimum)")
    }
    if let minimum = schema.raw["minItems"] as? Int {
      checks.append("\(value).count >= \(minimum)")
    }
    if schema.types == ["null"] { checks.append("\(value) == .null") }
    if let values = schema.raw["enum"] as? [String] {
      checks.append("\(SwiftSource.literalList(values)).contains(\(value))")
    }
    if let minimum = schema.raw["minimum"] as? NSNumber,
      !(field.type.hasPrefix("UInt") && minimum == 0)
    {
      checks.append("\(value) >= \(minimum)")
    }
    if let maximum = schema.raw["maximum"] as? NSNumber {
      checks.append("\(value) <= \(maximum)")
    }
    return checks.isEmpty ? nil : checks.joined(separator: " && ")
  }

  private func objectConstraints(_ object: ObjectPlan) throws -> (
    keys: [String], predicate: String
  )? {
    let schema = object.schema
    var checks: [String] = []
    var keys: Set<String> = []
    if let excluded = schema.child("not") {
      checks.append("!(\(try predicate(excluded, value: "candidate")))")
      keys.formUnion(predicateKeys(excluded))
    }
    if let condition = schema.child("if"), let consequence = schema.child("then") {
      let antecedent = try predicate(condition, value: "candidate")
      let consequent = try predicate(consequence, value: "candidate")
      checks.append("(!(\(antecedent)) || (\(consequent)))")
      keys.formUnion(predicateKeys(condition))
      keys.formUnion(predicateKeys(consequence))
    }
    return checks.isEmpty ? nil : (keys.sorted(), checks.joined(separator: " && "))
  }

  private func predicateKeys(_ schema: Schema) -> Set<String> {
    schema.alternatives.reduce(schema.required.union(schema.properties.keys)) {
      $0.union(predicateKeys($1))
    }
  }

  private func predicate(
    _ schema: Schema, value: String, visited: Set<String> = []
  ) throws -> String {
    var checks: [String] = []
    if let reference = schema.reference, let target = definitions[reference] {
      guard !visited.contains(reference) else { throw schema.failure("recursive constraint") }
      checks.append(try predicate(target, value: value, visited: visited.union([reference])))
    }
    for component in schema.list("allOf") {
      checks.append(try predicate(component, value: value, visited: visited))
    }
    let alternatives = schema.alternatives
    if !alternatives.isEmpty {
      let branches = try alternatives.map { try predicate($0, value: value, visited: visited) }
      if schema.raw["oneOf"] != nil {
        checks.append("([\(branches.joined(separator: ", "))].filter { $0 }.count == 1)")
      } else {
        checks.append("(" + branches.joined(separator: " || ") + ")")
      }
    }
    if !schema.types.isEmpty {
      let types = SwiftSource.literalList(schema.types)
      checks.append("_ACPGenerated.hasType(\(value), oneOf: \(types))")
    }
    if let constant = schema.string("const") {
      checks.append("\(value) == .string(\(SwiftSource.literal(constant)))")
    } else if let constant = schema.raw["const"] as? Int64 {
      checks.append("\(value) == .int(\(constant))")
    }
    for name in schema.required.sorted() {
      checks.append("_ACPGenerated.member(\(value), \(SwiftSource.literal(name))) != nil")
    }
    for (name, child) in schema.properties.sorted(by: { $0.key < $1.key }) {
      // Recovery annotations govern whether a present but malformed member is accepted.
      if child.flag("x-deserialize-default-on-error") { continue }
      let member = "_ACPGenerated.member(\(value), \(SwiftSource.literal(name)))"
      let childPredicate = try predicate(child, value: member, visited: visited)
      if childPredicate != "true" {
        checks.append("(\(member) == nil || (\(childPredicate)))")
      }
    }
    if let excluded = schema.child("not") {
      checks.append("!(\(try predicate(excluded, value: value, visited: visited)))")
    }
    return checks.isEmpty ? "true" : checks.joined(separator: " && ")
  }

  private func methodUnion(_ name: String, _ variants: [Variant], fallback: String) -> String {
    let cases = variants.map { variant in
      let fallbackDoc =
        variant.tag == nil
        ? "Raw parameters without a known enclosing method." : "Parameters for `\(variant.tag!)`."
      return SwiftSource.doc(variant.schema.description, fallback: fallbackDoc)
        + "\ncase \(SwiftSource.identifier(variant.name))(\(variant.type))"
    }
    let dispatch = variants.compactMap { variant in
      variant.tag.map { method in
        "case \(SwiftSource.literal(method)): self = .\(SwiftSource.identifier(variant.name))(try \(variant.type)(from: decoder))"
      }
    }
    let encode = variants.map {
      "case .\(SwiftSource.identifier($0.name))(let value): try value.encode(to: encoder)"
    }
    let raw = SwiftSource.identifier(fallback)
    return """
      public indirect enum \(name): Sendable, Equatable, Hashable, Codable {
      \(SwiftSource.indent(cases.joined(separator: "\n\n")))

        /// Decodes raw parameters when the enclosing method is unavailable.
        public init(from decoder: any Decoder) throws {
          self = .\(raw)(try ACPJSONValue(from: decoder))
        }

        init(from decoder: any Decoder, method: String) throws {
          if try decoder.singleValueContainer().decodeNil() {
            self = .\(raw)(.null)
            return
          }
          switch method {
      \(SwiftSource.indent(dispatch.joined(separator: "\n"), by: 4))
          default: self = .\(raw)(try ACPJSONValue(from: decoder))
          }
        }

        /// Encodes the parameters directly in their wire shape.
        public func encode(to encoder: any Encoder) throws {
          switch self {
      \(SwiftSource.indent(encode.joined(separator: "\n"), by: 4))
          }
        }
      }
      """
  }

  private func union(_ name: String, _ plan: UnionPlan) throws -> String {
    if let fallback = plan.methodFallback {
      return methodUnion(name, plan.variants, fallback: fallback)
    }
    let variants = plan.variants
    var declarations = variants.map { variant in
      SwiftSource.doc(variant.schema.description, fallback: "The \(variant.name) variant.")
        + "\ncase \(SwiftSource.identifier(variant.name))(\(variant.type))"
    }
    if plan.unknown {
      declarations.append(
        """
        /// A future discriminator with its remaining wire members.
        case unknown(type: String, payload: ACPJSONObject)
        """)
    }
    var decode: [String] = []
    var encode: [String] = []
    let tagged = variants.filter { $0.tag != nil }
    let untagged = variants.filter { $0.tag == nil }
    if let discriminator = plan.discriminator {
      let key = "ACPJSONKey(\(SwiftSource.literal(discriminator)))"
      let tags = SwiftSource.literalList(tagged.compactMap(\.tag))
      let permitsNull = untagged.contains { $0.schema.properties[discriminator]?.types == ["null"] }
      let readsTag: String
      if plan.alternativeWithUnknownTag != nil {
        readsTag = "let tag = try? object.decode(String.self, forKey: \(key))"
      } else if permitsNull {
        readsTag = "let tag = try object.decodeIfPresent(String.self, forKey: \(key))"
      } else {
        readsTag =
          "let tag = object.contains(\(key)) ? try object.decode(String.self, forKey: \(key)) : nil"
      }
      decode.append("let object = try decoder.container(keyedBy: ACPJSONKey.self)\n" + readsTag)
      var tagCases = tagged.map { variant in
        "case \(SwiftSource.literal(variant.tag!)): self = .\(SwiftSource.identifier(variant.name))(try \(variant.type)(from: decoder))"
      }
      let fallback: String
      if plan.unknown {
        let validation = try plan.unknownSchema.map { schema in
          let check = try predicate(schema, value: "candidate")
          return """
            let candidate = ACPJSONValue.object(payload)
            guard \(check) else {
              throw _ACPGenerated.invalid(decoder, "Invalid \(name) fallback payload")
            }
            """
        }
        fallback = """
          var payload = try ACPJSONObject(from: decoder)
          \(validation.map { $0 + "\n" } ?? "")payload.removeValue(forKey: \(SwiftSource.literal(discriminator)))
          self = .unknown(type: tag, payload: payload)
          """
        let encodeValidation = try plan.unknownSchema.map { schema in
          let check = try predicate(schema, value: "candidate")
          return """
            let candidate = ACPJSONValue.object(payload)
            guard \(check) else {
              throw _ACPGenerated.invalid(encoder, self, "Invalid \(name) fallback payload")
            }
            """
        }
        encode.append(
          """
          case .unknown(let tag, var payload):
            guard !\(tags).contains(tag) else {
              throw _ACPGenerated.invalid(encoder, self, "Unknown case uses a known discriminator")
            }
            payload[\(SwiftSource.literal(discriminator))] = .string(tag)
          \(encodeValidation.map { SwiftSource.indent($0) + "\n" } ?? "")  try payload.encode(to: encoder)
          """)
      } else if let alternative = plan.alternativeWithUnknownTag,
        let variant = untagged.first(where: { $0.name == alternative })
      {
        fallback =
          "self = .\(SwiftSource.identifier(variant.name))(try \(variant.type)(from: decoder))"
      } else {
        fallback = "throw _ACPGenerated.invalid(decoder, \"Unrecognized \(name) discriminator\")"
      }
      tagCases.append("default:\n" + SwiftSource.indent(fallback))
      decode.append(
        """
        if let tag {
          switch tag {
        \(SwiftSource.indent(tagCases.joined(separator: "\n")))
          }
          return
        }
        """)
    }

    if plan.exclusive, plan.discriminator == nil {
      decode.append("var matches: [Self] = []")
    }
    for variant in untagged {
      let swiftName = SwiftSource.identifier(variant.name)
      let attempt = "if let value = try? \(variant.type)(from: decoder)"
      if plan.exclusive, plan.discriminator == nil {
        decode.append("\(attempt) { matches.append(.\(swiftName)(value)) }")
      } else {
        decode.append("\(attempt) { self = .\(swiftName)(value); return }")
      }
    }
    if plan.exclusive, plan.discriminator == nil {
      decode.append("if matches.count == 1 { self = matches[0]; return }")
    }
    decode.append("throw _ACPGenerated.invalid(decoder, \"No matching \(name) variant\")")

    for variant in variants {
      var lines = ["case .\(SwiftSource.identifier(variant.name))(let value):"]
      lines.append("  try value.encode(to: encoder)")
      if let tag = variant.tag, let discriminator = plan.discriminator {
        lines.append("  var object = encoder.container(keyedBy: ACPJSONKey.self)")
        lines.append(
          "  try object.encode(\(SwiftSource.literal(tag)), forKey: ACPJSONKey(\(SwiftSource.literal(discriminator))))"
        )
      }
      encode.append(lines.joined(separator: "\n"))
    }

    declarations.append(
      """
      /// Decodes the selected variant, giving a known discriminator precedence over structural alternatives.
      public init(from decoder: any Decoder) throws {
      \(SwiftSource.indent(decode.joined(separator: "\n")))
      }
      """)
    declarations.append(
      """
      /// Encodes the selected variant in its original wire shape.
      public func encode(to encoder: any Encoder) throws {
        switch self {
      \(SwiftSource.indent(encode.joined(separator: "\n")))
        }
      }
      """)
    return """
      public indirect enum \(name): Sendable, Equatable, Hashable, Codable {
      \(SwiftSource.indent(declarations.joined(separator: "\n\n")))
      }
      """
  }

  private func strings(_ name: String, _ cases: [Variant], open: Bool) -> String {
    var lines = cases.map { variant in
      let doc = SwiftSource.doc(variant.schema.description, fallback: "The \(variant.name) value.")
      let value = open ? "" : " = \(SwiftSource.literal(variant.tag!))"
      return doc + "\ncase \(SwiftSource.identifier(variant.name))" + value
    }
    let raw = open ? "" : "String, "
    if open {
      let decode = cases.map { variant in
        "case \(SwiftSource.literal(variant.tag!)): self = .\(SwiftSource.identifier(variant.name))"
      }
      let encode = cases.map { variant in
        "case .\(SwiftSource.identifier(variant.name)): try value.encode(\(SwiftSource.literal(variant.tag!)))"
      }
      lines.append(
        """
        /// A future value not named by this version of the protocol.
        case unknown(String)

        /// Decodes a named or future string value.
        public init(from decoder: any Decoder) throws {
          let raw = try decoder.singleValueContainer().decode(String.self)
          switch raw {
        \(SwiftSource.indent(decode.joined(separator: "\n")))
          default: self = .unknown(raw)
          }
        }

        /// Encodes the string sent on the wire.
        public func encode(to encoder: any Encoder) throws {
          var value = encoder.singleValueContainer()
          switch self {
        \(SwiftSource.indent(encode.joined(separator: "\n")))
          case .unknown(let raw): try value.encode(raw)
          }
        }
        """)
    }
    return """
      public enum \(name): \(raw)Sendable, Equatable, Hashable, Codable {
      \(SwiftSource.indent(lines.joined(separator: "\n\n")))
      }
      """
  }
}

extension SwiftSource {
  static func literalList(_ values: [String]) -> String {
    values.isEmpty ? "[String]()" : "[" + values.map(literal).joined(separator: ", ") + "]"
  }
}
