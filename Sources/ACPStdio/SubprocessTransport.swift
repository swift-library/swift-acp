// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import ACPRuntime
  import Foundation
  import Synchronization
  import _ACPProcess

  #if os(macOS)
    import Darwin
  #else
    import Glibc
  #endif

  /// Chooses the environment passed to an ACP subprocess.
  public enum ACPEnvironmentPolicy: Sendable {
    /// Inherits the parent environment and replaces keys supplied in the overlay.
    case inherit(merging: [String: String] = [:])
    /// Passes only the supplied environment entries.
    case replace([String: String])

    var values: [String: String] {
      switch self {
      case .inherit(let overlay):
        return ProcessInfo.processInfo.environment.merging(overlay) { _, rhs in rhs }
      case .replace(let values): return values
      }
    }
  }

  /// Process launch, framing, and shutdown options.
  public struct ACPSubprocessConfiguration: Sendable {
    /// The local executable file to spawn directly.
    public var executable: URL
    /// The subprocess arguments, excluding the executable name.
    public var arguments: [String]
    /// How to construct the environment passed to the subprocess.
    public var environment: ACPEnvironmentPolicy
    /// The grace period before escalating shutdown to SIGKILL.
    public var shutdownGracePeriod: Duration
    /// The maximum NDJSON payload size in bytes.
    public var maximumFrameBytes: Int
    /// An optional transformation applied before stderr text is exposed to callers.
    public var stderrRedactor: (@Sendable (String) -> String)?
    /// An optional asynchronous stderr observer. Slow observers may miss older chunks.
    public var stderrHandler: (@Sendable (String) async -> Void)?

    /// Configures an executable in its own process group with piped standard streams.
    public init(
      executable: URL, arguments: [String] = [], environment: ACPEnvironmentPolicy = .inherit(),
      shutdownGracePeriod: Duration = .seconds(2),
      maximumFrameBytes: Int = ACPStdioFrameCodec.defaultMaximumFrameBytes,
      stderrRedactor: (@Sendable (String) -> String)? = nil,
      stderrHandler: (@Sendable (String) async -> Void)? = nil
    ) {
      self.executable = executable
      self.arguments = arguments
      self.environment = environment
      self.shutdownGracePeriod = shutdownGracePeriod
      self.maximumFrameBytes = maximumFrameBytes
      self.stderrRedactor = stderrRedactor
      self.stderrHandler = stderrHandler
    }
  }

  /// An NDJSON transport backed by a dedicated subprocess and its process group.
  public final class ACPSubprocessTransport: ACPMessageTransport {
    private let frames: StdioFrames
    private let child: POSIXChild
    private let writer: POSIXWriter
    private let output: POSIXReader
    private let stderr: POSIXReader
    private let tail: StderrTail
    private let callback: Task<Void, Never>?
    private let grace: Duration
    private let redactor: (@Sendable (String) -> String)?
    private let closing = Mutex<Task<ACPTransportCloseInfo, Never>?>(nil)

    /// Starts a child process. Throws if spawning or pipe setup fails.
    public init(configuration: ACPSubprocessConfiguration) throws {
      guard configuration.executable.isFileURL,
        configuration.maximumFrameBytes >= 0, configuration.shutdownGracePeriod >= .zero
      else { throw POSIXFailure("invalid subprocess configuration", EINVAL) }
      let launch = try POSIXChild.launch(
        executable: configuration.executable.path, arguments: configuration.arguments,
        environment: configuration.environment.values)
      do {
        writer = try POSIXWriter(owning: launch.stdin)
      } catch {
        _ = closeDescriptor(launch.stdin)
        _ = closeDescriptor(launch.stdout)
        _ = closeDescriptor(launch.stderr)
        let child = launch.child
        child.killGroup()
        Task.detached { _ = await child.reap() }
        throw error
      }
      child = launch.child
      let frames = StdioFrames(maximumFrameBytes: configuration.maximumFrameBytes)
      self.frames = frames
      grace = configuration.shutdownGracePeriod
      redactor = configuration.stderrRedactor
      let tail = StderrTail()
      self.tail = tail

      let chunks = configuration.stderrHandler.map { _ in
        AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(64))
      }
      if let chunks, let handler = configuration.stderrHandler {
        let redactor = self.redactor
        callback = Task.detached {
          for await chunk in chunks.stream {
            guard !Task.isCancelled else { break }
            let text = String(decoding: chunk, as: UTF8.self)
            await handler(redactor?(text) ?? text)
          }
        }
      } else {
        callback = nil
      }

      output = POSIXReader(
        owning: launch.stdout, receive: { frames.receive($0) }, finish: { frames.finish($0) })
      stderr = POSIXReader(owning: launch.stderr) { bytes in
        tail.append(bytes)
        chunks?.continuation.yield(bytes)
      } finish: { _ in
        chunks?.continuation.finish()
      }
    }

    deinit { _ = shutdown() }

    /// Returns the single stream of complete stdout frames.
    public func makeIncoming() -> AsyncThrowingStream<Data, any Error> { frames.incoming.stream }

    /// Writes a single UTF-8 NDJSON message to the child.
    public func send(_ frame: Data) async throws {
      guard closing.withLock({ $0 == nil }) else { throw ACPWire.closed }
      try await writer.send(frames.encode(frame))
    }

    /// Shuts down the process group and waits for the direct child to be reaped.
    public func close() async { _ = await shutdown().value }

    /// Returns the observed process exit status and the redacted stderr tail, when available.
    public func closeInfo() async -> ACPTransportCloseInfo {
      guard let task = closing.withLock({ $0 }) else {
        let text = tail.text()
        let tail = text.map { redactor?($0) ?? $0 }
        switch child.exitResult {
        case .success(let status): return .init(exitStatus: status, stderrTail: tail)
        case .failure(let error): return .init(stderrTail: tail, underlying: error.description)
        case nil: return .init(stderrTail: tail)
        }
      }
      return await task.value
    }

    private func shutdown() -> Task<ACPTransportCloseInfo, Never> {
      let child = self.child
      let output = self.output
      let stderr = self.stderr
      let writer = self.writer
      let tail = self.tail
      let redactor = self.redactor
      let callback = self.callback
      let ended = frames.ended
      let grace = self.grace
      return closing.withLock { closing in
        if let closing { return closing }
        let task = Task.detached {
          // A child may close stdout before completing its own exit sequence.
          if ended {
            await Self.wait(grace: grace) { child.exitResult == nil && child.groupExists }
          }
          if child.groupExists {
            child.terminateGroup()
            await Self.wait(grace: grace) { child.hasLiveGroupMembers }
          }
          if child.groupExists { child.killGroup() }
          let result = await child.reap()
          await writer.stop()
          output.stop()
          await output.wait()
          let drainLimit = Task {
            do {
              try await Task.sleep(for: .milliseconds(100))
              stderr.stop()
            } catch {}
          }
          await stderr.wait()
          drainLimit.cancel()
          callback?.cancel()
          let text = tail.text().map { redactor?($0) ?? $0 }
          switch result {
          case .success(let status):
            return ACPTransportCloseInfo(exitStatus: status, stderrTail: text)
          case .failure(let error):
            return ACPTransportCloseInfo(stderrTail: text, underlying: error.description)
          }
        }
        closing = task
        return task
      }
    }

    private static func wait(grace: Duration, while waiting: () -> Bool) async {
      let clock = ContinuousClock()
      let deadline = clock.now.advanced(by: grace)
      while waiting() && clock.now < deadline {
        try? await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(20))))
      }
    }
  }

  private func closeDescriptor(_ fd: Int32) -> Int32 { close(fd) }
#endif
