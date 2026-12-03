// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

import Foundation

/// A failure to read or write an ACP stdio frame.
public enum ACPFramingError: Error, Sendable, Equatable {
  /// The payload exceeds the configured byte limit.
  case frameTooLarge(maximumBytes: Int)
  /// The payload is not valid UTF-8.
  case invalidUTF8
  /// A payload contains an embedded line separator.
  case embeddedNewline
  /// The stream ended in the middle of a frame.
  case incompleteFrame
}

/// An incremental codec for UTF-8, newline-delimited ACP messages.
public struct ACPStdioFrameCodec: Sendable {
  /// The default payload limit, excluding the line separator.
  public static let defaultMaximumFrameBytes = 16 * 1024 * 1024

  /// The maximum number of bytes accepted in a payload.
  public let maximumFrameBytes: Int
  private var pending = Data()

  /// Creates a codec with a nonnegative payload limit.
  public init(maximumFrameBytes: Int = Self.defaultMaximumFrameBytes) {
    precondition(maximumFrameBytes >= 0)
    self.maximumFrameBytes = maximumFrameBytes
  }

  /// Appends stream bytes and returns the complete, nonempty lines in order.
  ///
  /// Throws when a line is oversized or contains invalid UTF-8.
  public mutating func append(_ chunk: Data) throws -> [Data] {
    var frames: [Data] = []
    var remaining = chunk[...]
    while let newline = remaining.firstIndex(of: 10) {
      let line = remaining[..<newline]
      try appendFragment(line)
      if pending.last == 13 { pending.removeLast() }
      if !pending.isEmpty {
        guard String(data: pending, encoding: .utf8) != nil else {
          throw ACPFramingError.invalidUTF8
        }
        frames.append(pending)
        pending = Data()
      }
      remaining = remaining[remaining.index(after: newline)...]
    }
    try appendFragment(remaining)
    return frames
  }

  /// Validates stream termination at a line boundary.
  public func finish() throws {
    guard pending.isEmpty else { throw ACPFramingError.incompleteFrame }
  }

  /// Encodes one UTF-8 payload followed by a line feed.
  ///
  /// Throws if the payload is oversized, contains a line separator, or is invalid UTF-8.
  public func encode(_ frame: Data) throws -> Data {
    guard frame.count <= maximumFrameBytes else {
      throw ACPFramingError.frameTooLarge(maximumBytes: maximumFrameBytes)
    }
    guard !frame.contains(10), !frame.contains(13) else { throw ACPFramingError.embeddedNewline }
    guard String(data: frame, encoding: .utf8) != nil else { throw ACPFramingError.invalidUTF8 }
    var line = frame
    line.append(10)
    return line
  }

  private mutating func appendFragment(_ fragment: Data) throws {
    let count = pending.count + fragment.count
    let endsWithCR = (fragment.last ?? pending.last) == 13
    guard count - (endsWithCR ? 1 : 0) <= maximumFrameBytes else {
      throw ACPFramingError.frameTooLarge(maximumBytes: maximumFrameBytes)
    }
    pending.append(fragment)
  }
}
