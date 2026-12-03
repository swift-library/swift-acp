// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

/// A JSON-RPC request identifier.
public enum ACPRequestID: Sendable, Hashable, Codable {
  /// A signed integer identifier.
  case integer(Int64)
  /// A string identifier.
  case string(String)
  /// An explicitly null identifier.
  case null

  /// Decodes a string, integer, or explicit null.
  public init(from decoder: any Decoder) throws {
    let value = try decoder.singleValueContainer()
    if value.decodeNil() {
      self = .null
    } else if let integer = try? value.decode(Int64.self) {
      self = .integer(integer)
    } else {
      self = .string(try value.decode(String.self))
    }
  }

  /// Encodes the identifier directly as a JSON scalar.
  public func encode(to encoder: any Encoder) throws {
    var value = encoder.singleValueContainer()
    switch self {
    case .integer(let integer): try value.encode(integer)
    case .string(let string): try value.encode(string)
    case .null: try value.encodeNil()
    }
  }
}

/// An error returned by a JSON-RPC peer.
public struct ACPRPCError: Error, Sendable, Equatable, Hashable, Codable {
  /// The standard or peer-defined error code.
  public let code: ACPErrorCode
  /// The peer's human-readable error message.
  public let message: String
  /// Optional details accompanying the error.
  public let data: ACPJSONValue?

  /// Creates a wire error with optional diagnostic data.
  public init(code: ACPErrorCode, message: String, data: ACPJSONValue? = nil) {
    self.code = code
    self.message = message
    self.data = data
  }
}

private enum RPCKey: String, CodingKey {
  case jsonrpc
  case id
  case method
  case params
  case result
  case error
}

struct ACPResponseHeader: Decodable {
  let id: ACPRequestID?

  init(from decoder: any Decoder) throws {
    let object = try decoder.container(keyedBy: RPCKey.self)
    // Outcome values can contain JSON numbers outside ACPJSONValue's range.
    id = object.contains(.method) ? nil : try object.decode(ACPRequestID.self, forKey: .id)
  }
}

extension KeyedDecodingContainer<RPCKey> {
  fileprivate func validateVersion() throws {
    guard try decode(String.self, forKey: .jsonrpc) == "2.0" else {
      throw ACPRPCError(code: .invalidRequest, message: "Expected JSON-RPC 2.0")
    }
  }
}

/// A JSON-RPC method invocation with an explicit request identifier.
public struct ACPJSONRPCRequest: Sendable, Hashable, Codable {
  /// The identifier the response must echo.
  public let id: ACPRequestID
  /// The method to invoke.
  public let method: ACPMethod
  /// Optional raw parameters.
  public let params: ACPJSONValue?

  /// Creates a request with an identifier and optional parameters.
  public init(id: ACPRequestID, method: ACPMethod, params: ACPJSONValue? = nil) {
    self.id = id
    self.method = method
    self.params = params
  }

  /// Decodes a JSON-RPC 2.0 request and requires an explicit identifier key.
  public init(from decoder: any Decoder) throws {
    let object = try decoder.container(keyedBy: RPCKey.self)
    try object.validateVersion()
    id = try object.decode(ACPRequestID.self, forKey: .id)
    method = try object.decode(ACPMethod.self, forKey: .method)
    params = try object.contains(.params) ? object.decode(ACPJSONValue.self, forKey: .params) : nil
  }

  /// Encodes a JSON-RPC 2.0 request, including an explicit null identifier when supplied.
  public func encode(to encoder: any Encoder) throws {
    var object = encoder.container(keyedBy: RPCKey.self)
    try object.encode("2.0", forKey: .jsonrpc)
    try object.encode(id, forKey: .id)
    try object.encode(method, forKey: .method)
    try object.encodeIfPresent(params, forKey: .params)
  }
}

/// A JSON-RPC method invocation without a request identifier.
public struct ACPJSONRPCNotification: Sendable, Hashable, Codable {
  /// The notification method.
  public let method: ACPMethod
  /// Optional raw parameters.
  public let params: ACPJSONValue?

  /// Creates a notification with optional parameters.
  public init(method: ACPMethod, params: ACPJSONValue? = nil) {
    self.method = method
    self.params = params
  }

  /// Decodes a JSON-RPC 2.0 notification and rejects an identifier key.
  public init(from decoder: any Decoder) throws {
    let object = try decoder.container(keyedBy: RPCKey.self)
    try object.validateVersion()
    guard !object.contains(.id) else {
      throw ACPRPCError(code: .invalidRequest, message: "A notification must omit its identifier")
    }
    method = try object.decode(ACPMethod.self, forKey: .method)
    params = try object.contains(.params) ? object.decode(ACPJSONValue.self, forKey: .params) : nil
  }

  /// Encodes a JSON-RPC 2.0 notification.
  public func encode(to encoder: any Encoder) throws {
    var object = encoder.container(keyedBy: RPCKey.self)
    try object.encode("2.0", forKey: .jsonrpc)
    try object.encode(method, forKey: .method)
    try object.encodeIfPresent(params, forKey: .params)
  }
}

/// The outcome of a JSON-RPC request.
public struct ACPJSONRPCResponse: Sendable, Hashable, Codable {
  /// The identifier of the corresponding request.
  public let id: ACPRequestID
  /// The result value or wire error.
  public let outcome: Result<ACPJSONValue, ACPRPCError>

  /// Creates a successful response.
  public init(id: ACPRequestID, result: ACPJSONValue) {
    self.id = id
    outcome = .success(result)
  }

  /// Creates an error response.
  public init(id: ACPRequestID, error: ACPRPCError) {
    self.id = id
    outcome = .failure(error)
  }

  /// Decodes a response with exactly one outcome key.
  public init(from decoder: any Decoder) throws {
    let object = try decoder.container(keyedBy: RPCKey.self)
    try object.validateVersion()
    id = try object.decode(ACPRequestID.self, forKey: .id)
    switch (object.contains(.result), object.contains(.error)) {
    case (true, false): outcome = .success(try object.decode(ACPJSONValue.self, forKey: .result))
    case (false, true): outcome = .failure(try object.decode(ACPRPCError.self, forKey: .error))
    default:
      throw ACPRPCError(code: .invalidRequest, message: "Expected exactly one of result and error")
    }
  }

  /// Encodes a JSON-RPC 2.0 response and its outcome.
  public func encode(to encoder: any Encoder) throws {
    var object = encoder.container(keyedBy: RPCKey.self)
    try object.encode("2.0", forKey: .jsonrpc)
    try object.encode(id, forKey: .id)
    switch outcome {
    case .success(let result): try object.encode(result, forKey: .result)
    case .failure(let error): try object.encode(error, forKey: .error)
    }
  }
}

/// An individual JSON-RPC 2.0 message.
public enum ACPJSONRPCMessage: Sendable, Hashable, Codable {
  /// A method invocation expecting a response.
  case request(ACPJSONRPCRequest)
  /// A method invocation without a response.
  case notification(ACPJSONRPCNotification)
  /// A response to an earlier request.
  case response(ACPJSONRPCResponse)

  /// Decodes one message and rejects top-level arrays with an invalid-request error.
  public init(from decoder: any Decoder) throws {
    guard let object = try? decoder.container(keyedBy: RPCKey.self) else {
      throw ACPRPCError(code: .invalidRequest, message: "Expected an individual JSON-RPC object")
    }
    if object.contains(.method) {
      guard !object.contains(.result), !object.contains(.error) else {
        throw ACPRPCError(
          code: .invalidRequest, message: "A method message cannot include an outcome")
      }
      if object.contains(.id) {
        self = .request(try ACPJSONRPCRequest(from: decoder))
      } else {
        self = .notification(try ACPJSONRPCNotification(from: decoder))
      }
    } else {
      self = .response(try ACPJSONRPCResponse(from: decoder))
    }
  }

  /// Encodes the underlying message without a case wrapper.
  public func encode(to encoder: any Encoder) throws {
    switch self {
    case .request(let request): try request.encode(to: encoder)
    case .notification(let notification): try notification.encode(to: encoder)
    case .response(let response): try response.encode(to: encoder)
    }
  }
}
