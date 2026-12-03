// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import ACPRuntime
  import ACPStdio
  import Foundation

  @main
  struct ACPStdioFixture {
    static func main() async throws {
      let transport = try ACPStandardIOTransport(redirectStdoutToStderr: true)
      print("stray output from subprocess")
      _ = fflush(nil)
      let connection = ACPConnection(transport: transport)
      let closed = AsyncStream<Void>.makeStream()
      await connection.observeClose { _ in closed.continuation.finish() }
      await connection.registerRawRequest("echo") { $0.params ?? .null }
      await connection.start()
      var reader = closed.stream.makeAsyncIterator()
      _ = await reader.next()
      await connection.close()
    }
  }
#else
  @main
  struct ACPStdioFixture {
    static func main() {}
  }
#endif
