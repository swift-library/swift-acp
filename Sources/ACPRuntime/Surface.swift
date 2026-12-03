// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// Selects the schema that decodes incoming ACP operations.
public enum ACPSchemaSurface: Sendable, Hashable {
  /// Use the stable ACP schema.
  case stable
  /// Use the experimental ACP schema, including its overlays of stable operations.
  case experimental
}

package enum ACPWire {
  package static func encode(_ value: some Encodable) throws -> ACPJSONValue {
    try JSONDecoder().decode(ACPJSONValue.self, from: JSONEncoder().encode(value))
  }

  package static func decode<Value: Decodable>(
    _ type: Value.Type, from value: ACPJSONValue, diagnostic: ACPConnection.DiagnosticHandler? = nil
  ) throws -> Value {
    let decoder = JSONDecoder()
    if let diagnostic {
      let handler: ACPDecodeRecovery.DiagnosticHandler = { diagnostic(.decodeRecovery($0)) }
      decoder.userInfo[ACPDecodeRecovery.diagnosticHandlerKey] = handler
    }
    return try decoder.decode(type, from: JSONEncoder().encode(value))
  }

  package static func request<Value: Decodable>(
    _ type: Value.Type, _ request: ACPJSONRPCRequest,
    diagnostic: ACPConnection.DiagnosticHandler? = nil
  ) throws -> Value {
    do {
      return try decode(type, from: request.params ?? .object([:]), diagnostic: diagnostic)
    } catch {
      let detail = String(describing: error)
      diagnostic?(.invalidParameters(method: request.method, reason: detail))
      throw ACPRPCError(
        code: .invalidParams, message: "Invalid request parameters", data: .string(detail))
    }
  }

  package static func supports(_ capabilities: ACPJSONValue, _ path: String) -> Bool {
    var value = capabilities
    for component in path.split(separator: ".") {
      guard case .object(let object) = value, let member = object[String(component)] else {
        return false
      }
      value = member
    }
    switch value {
    case .object, .bool(true): return true
    default: return false
    }
  }

  package static var closed: ACPError { ACPTransportCloseInfo().error }
}
