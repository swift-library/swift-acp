// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// The location and reason for a recovered decoding failure.
public struct ACPDecodeDiagnostic: Sendable, Equatable {
  /// Object member names and array indexes leading to the failure.
  public let codingPath: [String]
  /// A description of the failure.
  public let reason: String
}

/// Recovery operations used by ACP's schema-directed decoders.
public enum ACPDecodeRecovery {
  /// The decoder user-info key for an optional synchronous recovery callback.
  public static let diagnosticHandlerKey = CodingUserInfoKey(
    rawValue: "swift-acp.decode-recovery"
  )!

  /// A synchronous observer for recovered fields and skipped items.
  public typealias DiagnosticHandler = @Sendable (ACPDecodeDiagnostic) -> Void

  /// Returns the supplied default if decoding fails and reports that failure to the observer.
  public static func decodeDefaultOnError<Value>(
    _ defaultValue: @autoclosure () -> Value,
    decoder: any Decoder,
    key: any CodingKey,
    decode: () throws -> Value
  ) -> Value {
    do {
      return try decode()
    } catch {
      report(error, decoder: decoder, key: key)
      return defaultValue()
    }
  }

  /// Decodes a required key and substitutes a default for explicit null.
  public static func decodeDefaultOnNull<Value: Decodable, Key: CodingKey>(
    _ type: Value.Type,
    from container: KeyedDecodingContainer<Key>,
    forKey key: Key,
    default defaultValue: @autoclosure () -> Value
  ) throws -> Value {
    if try container.decodeNil(forKey: key) {
      return defaultValue()
    }
    return try container.decode(type, forKey: key)
  }

  /// Decodes an array and skips each independently malformed element.
  public static func decodeSkippingInvalidItems<Element: Decodable>(
    _ type: Element.Type, from decoder: any Decoder
  ) throws -> [Element] {
    var array = try decoder.unkeyedContainer()
    var result: [Element] = []
    result.reserveCapacity(array.count ?? 0)
    while !array.isAtEnd {
      let item = try array.superDecoder()
      do {
        result.append(try Element(from: item))
      } catch {
        report(error, decoder: item)
      }
    }
    return result
  }

  private static func report(
    _ error: any Error, decoder: any Decoder, key: (any CodingKey)? = nil
  ) {
    guard let handler = decoder.userInfo[diagnosticHandlerKey] as? DiagnosticHandler else { return }
    var path = decoder.codingPath.map(\.stringValue)
    if let key { path.append(key.stringValue) }
    handler(ACPDecodeDiagnostic(codingPath: path, reason: String(describing: error)))
  }
}
