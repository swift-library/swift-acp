// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// A JSON object with string keys.
public typealias ACPJSONObject = [String: ACPJSONValue]

/// A JSON value with separate representations for signed and unsigned 64-bit integers.
public enum ACPJSONValue: Sendable, Hashable, Codable {
  /// JSON null.
  case null
  /// A Boolean value.
  case bool(Bool)
  /// A signed integer.
  case int(Int64)
  /// An unsigned integer.
  case uint(UInt64)
  /// A floating-point number.
  case double(Double)
  /// A string.
  case string(String)
  /// An ordered array.
  case array([ACPJSONValue])
  /// A string-keyed object.
  case object(ACPJSONObject)

  /// Decodes integers before attempting floating-point decoding.
  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() {
      self = .null
    } else if let boolean = try? value.decode(Bool.self) {
      self = .bool(boolean)
    } else if let integer = try? value.decode(Int64.self) {
      self = .int(integer)
    } else if let integer = try? value.decode(UInt64.self) {
      self = .uint(integer)
    } else if let number = try? value.decode(Double.self) {
      self = .double(number)
    } else if let string = try? value.decode(String.self) {
      self = .string(string)
    } else if let array = try? value.decode([Self].self) {
      self = .array(array)
    } else {
      self = .object(try value.decode(ACPJSONObject.self))
    }
  }

  /// Encodes this value directly, without an enclosing case key.
  public func encode(to encoder: any Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .null: try value.encodeNil()
    case .bool(let boolean): try value.encode(boolean)
    case .int(let integer): try value.encode(integer)
    case .uint(let integer): try value.encode(integer)
    case .double(let number): try value.encode(number)
    case .string(let string): try value.encode(string)
    case .array(let array): try value.encode(array)
    case .object(let object): try value.encode(object)
    }
  }
}

/// An object member whose omission, explicit null, and concrete value are distinct.
public enum ACPNullablePatch<Value: Sendable & Hashable & Codable>: Sendable, Hashable {
  /// The message leaves the field unchanged.
  case omitted
  /// The message explicitly clears the field.
  case null
  /// The message supplies a replacement value.
  case value(Value)

  /// Decodes a patch from its enclosing object.
  public init<Key: CodingKey>(from container: KeyedDecodingContainer<Key>, forKey key: Key) throws {
    if !container.contains(key) {
      self = .omitted
    } else if try container.decodeNil(forKey: key) {
      self = .null
    } else {
      self = .value(try container.decode(Value.self, forKey: key))
    }
  }

  /// Encodes a patch into its enclosing object and leaves omitted keys absent.
  public func encode<Key: CodingKey>(
    into container: inout KeyedEncodingContainer<Key>, forKey key: Key
  ) throws {
    switch self {
    case .omitted: break
    case .null: try container.encodeNil(forKey: key)
    case .value(let value): try container.encode(value, forKey: key)
    }
  }
}

/// A coding key for a dynamically named JSON object member.
public struct ACPJSONKey: CodingKey, Sendable {
  /// The name of the object member.
  public let stringValue: String
  /// JSON object keys have no integer index.
  public var intValue: Int? { nil }

  /// Creates a key for the given member name.
  public init(_ name: String) {
    stringValue = name
  }

  /// Creates a key for the given member name.
  public init(stringValue: String) {
    self.init(stringValue)
  }

  /// JSON object keys do not support integer indexes.
  public init?(intValue: Int) {
    return nil
  }
}
