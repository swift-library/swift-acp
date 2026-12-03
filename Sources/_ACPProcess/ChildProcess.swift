// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import Foundation
  import Synchronization

  #if os(macOS)
    import Darwin
  #else
    import Glibc
  #endif

  package final class POSIXChild: Sendable {
    package struct Launch {
      package let child: POSIXChild
      package let stdin: Int32
      package let stdout: Int32
      package let stderr: Int32
    }

    private typealias Exit = Result<Int32, POSIXFailure>

    private struct State {
      var observed: Exit?
      var reaping = false
      var reaped: Exit?
      var waiters: [CheckedContinuation<Exit, Never>] = []
    }

    private static let launchLock = Mutex(())
    private let pid: pid_t
    private let state = Mutex(State())

    private init(pid: pid_t) {
      self.pid = pid
      Thread.detachNewThread { [self] in observeExit() }
    }

    private func observeExit() {
      // The unreaped leader reserves the group ID even if only descendants remain.
      var information = siginfo_t()
      var status: Int32
      repeat {
        status = waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT)
      } while status == -1 && errno == EINTR
      let result: Exit
      if status == -1 {
        result = .failure(POSIXFailure("waitid", errno))
      } else {
        #if os(macOS)
          let code = information.si_status
        #else
          let code = information._sifields._sigchld.si_status
        #endif
        result = .success(information.si_code == CLD_EXITED ? code : 128 + code)
      }
      let shouldReap = state.withLock { state in
        state.observed = result
        return state.reaping
      }
      if shouldReap { reapObservedChild() }
    }

    private func reapObservedChild() {
      // The shutdown transition disables all PID operations before allowing waitpid.
      var status: Int32 = 0
      var completed: pid_t
      repeat { completed = waitpid(pid, &status, 0) } while completed == -1 && errno == EINTR
      let result: Exit
      if completed == -1 {
        result = .failure(POSIXFailure("waitpid", errno))
      } else {
        let signal = status & 0x7F
        result = .success(signal == 0 ? (status >> 8) & 0xFF : 128 + signal)
      }
      let waiters = state.withLock { state in
        state.reaped = result
        let waiters = state.waiters
        state.waiters.removeAll()
        return waiters
      }
      for waiter in waiters { waiter.resume(returning: result) }
    }

    package static func launch(
      executable: String, arguments: [String], environment: [String: String]
    ) throws -> Launch {
      try launchLock.withLock { _ in
        var descriptors: [Int32] = []
        var retain: Set<Int32> = []
        defer { for fd in descriptors where !retain.contains(fd) { _ = close(fd) } }
        for _ in 0..<3 {
          var pair = [Int32](repeating: -1, count: 2)
          guard pipe(&pair) == 0 else { throw POSIXFailure("pipe", errno) }
          defer { for fd in pair { _ = close(fd) } }
          for fd in pair { descriptors.append(try duplicateDescriptor(fd)) }
        }

        #if os(macOS)
          var actions: posix_spawn_file_actions_t?
          var attributes: posix_spawnattr_t?
        #else
          var actions = posix_spawn_file_actions_t()
          var attributes = posix_spawnattr_t()
        #endif

        try check(posix_spawn_file_actions_init(&actions), "posix_spawn_file_actions_init")
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes), "posix_spawnattr_init")
        defer { posix_spawnattr_destroy(&attributes) }
        for (index, destination) in [(0, STDIN_FILENO), (3, STDOUT_FILENO), (5, STDERR_FILENO)] {
          try check(
            posix_spawn_file_actions_adddup2(&actions, descriptors[index], destination),
            "posix_spawn_file_actions_adddup2")
        }
        for fd in descriptors {
          try check(
            posix_spawn_file_actions_addclose(&actions, fd), "posix_spawn_file_actions_addclose")
        }
        try check(posix_spawnattr_setpgroup(&attributes, 0), "posix_spawnattr_setpgroup")
        try check(
          posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)),
          "posix_spawnattr_setflags")

        let env = environment.keys.sorted().map { "\($0)=\(environment[$0]!)" }
        var pid: pid_t = 0
        try withStrings([executable] + arguments) { argv in
          try withStrings(env) { envp in
            try check(
              posix_spawn(&pid, executable, &actions, &attributes, argv, envp), "posix_spawn")
          }
        }
        retain = [descriptors[1], descriptors[2], descriptors[4]]
        return Launch(
          child: POSIXChild(pid: pid), stdin: descriptors[1], stdout: descriptors[2],
          stderr: descriptors[4])
      }
    }

    package var exitResult: Result<Int32, POSIXFailure>? {
      state.withLock { $0.reaped ?? $0.observed }
    }

    package var groupExists: Bool {
      state.withLock { state in
        guard canSignal(state) else { return false }
        return kill(-pid, 0) == 0 || errno == EPERM
      }
    }

    package var hasLiveGroupMembers: Bool {
      guard groupExists else { return false }
      #if os(Linux)
        // The reserved zombie leader keeps the kernel's group probe positive.
        if case .success = exitResult {
          return liveGroupMembersInProc() ?? true
        }
      #endif
      return true
    }

    #if os(Linux)
      private func liveGroupMembersInProc() -> Bool? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: "/proc"),
          entries.contains(String(pid))
        else { return nil }
        for entry in entries {
          guard let member = pid_t(entry), member > 0, member != pid else { continue }
          let stat: String
          do {
            stat = String(
              decoding: try Data(contentsOf: URL(fileURLWithPath: "/proc/\(entry)/stat")),
              as: UTF8.self)
          } catch {
            if (error as? CocoaError)?.code == .fileReadNoSuchFile { continue }
            return nil
          }
          // The command name may contain spaces and parentheses. State is field 3.
          guard let commandEnd = stat.lastIndex(of: ")") else { return nil }
          let fields = stat[stat.index(after: commandEnd)...].split(separator: " ")
          guard fields.count > 2, let group = pid_t(fields[2]) else { return nil }
          guard group == pid else { continue }
          if fields[0] != "Z" && fields[0] != "X" { return true }
          // A zombie thread-group leader can still have live sibling threads (field 20).
          guard fields.count > 17, let threads = Int(fields[17]) else { return nil }
          if threads > 1 { return true }
        }
        return false
      }
    #endif

    package func terminateGroup() { signalGroup(SIGTERM) }

    package func killGroup() { signalGroup(SIGKILL) }

    package func reap() async -> Result<Int32, POSIXFailure> {
      await withCheckedContinuation { waiter in
        let (result, startReaping) = state.withLock { state -> (Exit?, Bool) in
          if let result = state.reaped { return (result, false) }
          state.waiters.append(waiter)
          guard !state.reaping else { return (nil, false) }
          state.reaping = true
          return (nil, state.observed != nil)
        }
        if let result { waiter.resume(returning: result) }
        if startReaping { Thread.detachNewThread { [self] in reapObservedChild() } }
      }
    }

    private func signalGroup(_ signal: Int32) {
      state.withLock { state in
        if canSignal(state) { _ = kill(-pid, signal) }
      }
    }

    private func canSignal(_ state: State) -> Bool {
      guard !state.reaping else { return false }
      if case .failure = state.observed { return false }
      return true
    }

    private static func check(_ code: Int32, _ operation: String) throws {
      if code != 0 { throw POSIXFailure(operation, code) }
    }

    private static func withStrings<Result>(
      _ values: [String],
      _ use: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> Result
    ) throws -> Result {
      var pointers: [UnsafeMutablePointer<CChar>?] = []
      defer { for pointer in pointers { free(pointer) } }
      for value in values {
        guard !value.utf8.contains(0), let pointer = strdup(value) else {
          throw POSIXFailure("prepare process arguments", EINVAL)
        }
        pointers.append(pointer)
      }
      pointers.append(nil)
      return try pointers.withUnsafeMutableBufferPointer { try use($0.baseAddress!) }
    }
  }
#endif
