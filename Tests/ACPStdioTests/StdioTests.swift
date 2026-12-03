// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import ACPRuntime
  import ACPStdio
  import Foundation
  import Testing

  #if os(macOS)
    import Darwin
  #else
    import Glibc
  #endif

  @Suite(.timeLimit(.minutes(1)))
  struct ACPStdioTests {
    @Test func subprocessRoundTripKeepsStrayPrintOffTheWire() async throws {
      let fixture = try #require(fixtureExecutable())
      let transport = try ACPSubprocessTransport(
        configuration: .init(
          executable: fixture, shutdownGracePeriod: .milliseconds(150)))
      let connection = ACPConnection(transport: transport)
      let value = try await connection.sendRawRequest(
        "echo", params: .object(["question": .string("hello")]), timeout: .seconds(4))
      #expect(value == .object(["question": .string("hello")]))
      await connection.close()
      let info = await transport.closeInfo()
      #expect(info.stderrTail?.contains("stray output from subprocess") == true)
      #expect(info.exitStatus != nil)
    }

    @Test func closingStdoutBeforeExitingKeepsRealExitStatus() async throws {
      let transport = try shell("exec 1>&-; sleep 0.06; exit 23", grace: .milliseconds(400))
      var frames = transport.makeIncoming().makeAsyncIterator()
      #expect(try await frames.next() == nil)
      await transport.close()
      #expect(await transport.closeInfo().exitStatus == 23)
    }

    @Test func brokenStdinIsAWriteErrorWithoutSIGPIPE() async throws {
      let transport = try shell("exec 0<&-; printf '{}\\n'; sleep 3")
      var frames = transport.makeIncoming().makeAsyncIterator()
      #expect(try await frames.next() == Data("{}".utf8))
      await #expect(throws: (any Error).self) { try await transport.send(Data("{}".utf8)) }
      await transport.close()
    }

    @Test func drainsStderrWhileItsObserverIsStalled() async throws {
      let began = AsyncStream<Void>.makeStream()
      let release = AsyncStream<Void>.makeStream()
      let transport = try shell(
        "head -c 1048576 /dev/zero | tr '\\000' x >&2; printf 'SECRET' >&2; printf '{}\\n'",
        redactor: { $0.replacingOccurrences(of: "SECRET", with: "[redacted]") },
        handler: { _ in
          began.continuation.yield(())
          var gate = release.stream.makeAsyncIterator()
          _ = await gate.next()
        })
      defer { release.continuation.finish() }
      var observed = began.stream.makeAsyncIterator()
      _ = await observed.next()
      var frames = transport.makeIncoming().makeAsyncIterator()
      #expect(try await frames.next() == Data("{}".utf8))
      await transport.close()
      let tail = try #require(await transport.closeInfo().stderrTail)
      #expect(tail.hasSuffix("[redacted]"))
      #expect(!tail.contains("SECRET"))
      #expect(tail.utf8.count <= 64 * 1024 + 8)
    }

    @Test func closingKillsTheChildProcessGroup() async throws {
      let transport = try shell(
        "trap '' TERM; sleep 30 & grandchild=$!; printf '{\"pid\":%s}\\n' \"$grandchild\"; wait",
        grace: .milliseconds(100))
      var frames = transport.makeIncoming().makeAsyncIterator()
      let frame = try #require(try await frames.next())
      let value = try JSONDecoder().decode(ACPJSONObject.self, from: frame)
      guard case .int(let raw) = value["pid"], let pid = Int32(exactly: raw) else {
        Issue.record("Missing grandchild PID")
        await transport.close()
        return
      }
      #expect(kill(pid, 0) == 0)
      await transport.close()
      #expect(await transport.closeInfo().exitStatus == 137)
      try await expectTerminated(pid)
    }

    @Test(arguments: [false, true])
    func retainedTransportReservesNaturallyExitedLeaderUntilShutdown(_ explicitClose: Bool)
      async throws
    {
      var transport: ACPSubprocessTransport? = try shell(
        #"printf '{"leader":%s}\n' "$$"; exit 23"#, grace: .milliseconds(50))
      let child = try await processIDs(try #require(transport))
      let leader = try #require(child.leader)
      let status = try await observedExit(try #require(transport))
      #expect(status == 23)
      #expect(kill(leader, 0) == 0)
      if explicitClose {
        await transport?.close()
        #expect(await transport?.closeInfo().exitStatus == 23)
        #expect(kill(leader, 0) == -1)
      }
      transport = nil
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(2))
      while kill(leader, 0) == 0 && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
      }
      #expect(kill(leader, 0) == -1)
    }

    @Test func closesSurvivingDescendantAfterLeaderHasExited() async throws {
      let transport = try shell(
        #"trap '' TERM; sleep 30 & grandchild=$!; printf '{"leader":%s,"descendant":%s}\n' "$$" "$grandchild"; exit 23"#,
        grace: .milliseconds(50))
      let child = try await processIDs(transport)
      let leader = try #require(child.leader)
      let descendant = try #require(child.descendant)
      #expect(try await observedExit(transport) == 23)
      #expect(kill(leader, 0) == 0)
      #expect(kill(descendant, 0) == 0)
      await transport.close()
      #expect(await transport.closeInfo().exitStatus == 23)
      #expect(kill(leader, 0) == -1)
      try await expectTerminated(descendant)
    }

    #if os(Linux)
      @Test func exitedLeaderAloneDoesNotConsumeShutdownGrace() async throws {
        let transport = try shell(
          #"printf '{"leader":%s}\n' "$$"; exit 23"#, grace: .seconds(4))
        let child = try await processIDs(transport)
        let leader = try #require(child.leader)
        #expect(try await observedExit(transport) == 23)
        #expect(kill(leader, 0) == 0)
        let clock = ContinuousClock()
        let start = clock.now
        await transport.close()
        #expect(start.duration(to: clock.now) < .seconds(2))
        #expect(await transport.closeInfo().exitStatus == 23)
        #expect(kill(leader, 0) == -1)
      }
    #endif

    @Test func replacedEnvironmentReachesTheChild() async throws {
      // The verification runner supplies HOME, and a non-login shell does not set it itself.
      try #require(ProcessInfo.processInfo.environment["HOME"] != nil)
      let transport = try shell(
        #"printf '{"value":"%s","home":"%s"}\n' "$ACP_TEST_VALUE" "${HOME+present}""#,
        environment: .replace(["ACP_TEST_VALUE": "isolated"]))
      var frames = transport.makeIncoming().makeAsyncIterator()
      let frame = try #require(try await frames.next())
      let value = try JSONDecoder().decode(ACPJSONObject.self, from: frame)
      #expect(value["value"] == .string("isolated"))
      #expect(value["home"] == .string(""))
      await transport.close()
    }

    private func processIDs(_ transport: ACPSubprocessTransport) async throws
      -> (leader: Int32?, descendant: Int32?)
    {
      var frames = transport.makeIncoming().makeAsyncIterator()
      let frame = try #require(try await frames.next())
      let json = try JSONDecoder().decode(ACPJSONObject.self, from: frame)
      func pid(_ key: String) -> Int32? {
        guard case .int(let raw) = json[key] else { return nil }
        return Int32(exactly: raw)
      }
      return (pid("leader"), pid("descendant"))
    }

    private func observedExit(_ transport: ACPSubprocessTransport) async throws -> Int32 {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(2))
      var status = await transport.closeInfo().exitStatus
      while status == nil && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
        status = await transport.closeInfo().exitStatus
      }
      return try #require(status)
    }

    private func expectTerminated(_ pid: Int32) async throws {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: .seconds(2))
      while kill(pid, 0) == 0 && clock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
      }
      #if os(macOS)
        #expect(kill(pid, 0) == -1)
      #else
        // PID 1 in an isolated CI container may retain an already-terminated zombie.
        if kill(pid, 0) == 0 {
          let stat = try String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)
          #expect(stat.split(separator: ")").last?.split(separator: " ").first == "Z")
        }
      #endif
    }

    private func shell(
      _ command: String, grace: Duration = .milliseconds(150),
      environment: ACPEnvironmentPolicy = .inherit(),
      redactor: (@Sendable (String) -> String)? = nil,
      handler: (@Sendable (String) async -> Void)? = nil
    ) throws -> ACPSubprocessTransport {
      try ACPSubprocessTransport(
        configuration: .init(
          executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", command],
          environment: environment, shutdownGracePeriod: grace,
          stderrRedactor: redactor, stderrHandler: handler))
    }

    private func fixtureExecutable() -> URL? {
      var root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
      for _ in 0..<6 {
        let candidate = root.appending(path: "_ACPStdioFixture")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        root.deleteLastPathComponent()
      }
      let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
      for configuration in ["debug", "release"] {
        let candidate = repository.appending(path: ".build/\(configuration)/_ACPStdioFixture")
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
      }
      return nil
    }
  }
#endif
