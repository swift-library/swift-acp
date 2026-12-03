// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

/// A request payload and its corresponding response type.
public protocol ACPRequest: Encodable, Sendable {
  /// The response payload decoded for this method.
  associatedtype Response: Decodable, Sendable
  /// The method sent on the wire.
  static var method: ACPMethod { get }
}

/// A notification payload that does not receive a response.
public protocol ACPNotification: Encodable, Sendable {
  /// The method sent on the wire.
  static var method: ACPMethod { get }
}

/// The negotiated ACP wire version.
public struct ACPProtocolVersion: RawRepresentable, Hashable, Sendable, Codable {
  /// The unsigned version number sent on the wire.
  public let rawValue: UInt16

  /// Creates a version from its wire value.
  public init(rawValue: UInt16) { self.rawValue = rawValue }

  /// ACP protocol version 1.
  public static let v1 = Self(rawValue: 1)
}

/// A signed 32-bit JSON-RPC error code.
public struct ACPErrorCode: RawRepresentable, Hashable, Sendable, Codable {
  /// The numeric code sent on the wire.
  public let rawValue: Int32

  /// Creates an error code, including codes not named by ACP.
  public init(rawValue: Int32) { self.rawValue = rawValue }

  /// The input is malformed JSON.
  public static let parseError = Self(rawValue: -32_700)

  /// The input is not a valid JSON-RPC message.
  public static let invalidRequest = Self(rawValue: -32_600)

  /// The receiving peer does not handle this method.
  public static let methodNotFound = Self(rawValue: -32_601)

  /// The request parameters could not be decoded.
  public static let invalidParams = Self(rawValue: -32_602)

  /// The receiving peer failed while handling the request.
  public static let internalError = Self(rawValue: -32_603)

  /// The request was cancelled.
  public static let requestCancelled = Self(rawValue: -32_800)

  /// The operation requires authentication.
  public static let authenticationRequired = Self(rawValue: -32_000)

  /// The requested resource was not found.
  public static let resourceNotFound = Self(rawValue: -32_002)
}

/// A JSON-RPC method name.
public struct ACPMethod: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable, Codable {
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque session identifier.
public struct ACPSessionID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque tool call identifier.
public struct ACPToolCallID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque terminal identifier.
public struct ACPTerminalID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque permission option identifier.
public struct ACPPermissionOptionID: RawRepresentable, ExpressibleByStringLiteral, Hashable,
  Sendable, Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque elicitation identifier.
public struct ACPElicitationID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque authentication method identifier.
public struct ACPAuthMethodID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque session mode identifier.
public struct ACPSessionModeID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque session configuration identifier.
public struct ACPSessionConfigID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque session configuration value identifier.
public struct ACPSessionConfigValueID: RawRepresentable, ExpressibleByStringLiteral, Hashable,
  Sendable, Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque session configuration group identifier.
public struct ACPSessionConfigGroupID: RawRepresentable, ExpressibleByStringLiteral, Hashable,
  Sendable, Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque message identifier.
public struct ACPMessageID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque plan identifier.
public struct ACPPlanID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable, Codable {
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque compaction identifier.
public struct ACPCompactionID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque ACP-mediated MCP server identifier.
public struct ACPMcpServerAcpID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque MCP request identifier.
public struct ACPMcpRequestID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque provider identifier.
public struct ACPProviderID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable,
  Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}

/// An opaque cursor identifier.
public struct ACPCursorID: RawRepresentable, ExpressibleByStringLiteral, Hashable, Sendable, Codable
{
  /// The string sent on the wire.
  public let rawValue: String

  /// Creates a value from its wire representation.
  public init(rawValue: String) { self.rawValue = rawValue }

  /// Creates a value from a string literal.
  public init(stringLiteral value: String) { self.init(rawValue: value) }
}
