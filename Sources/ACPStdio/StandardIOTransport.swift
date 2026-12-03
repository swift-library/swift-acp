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

  /// Serves NDJSON frames on the process's standard input and standard output.
  public final class ACPStandardIOTransport: ACPMessageTransport {
    private let frames: StdioFrames
    private let reader: POSIXReader
    private let writer: POSIXWriter
    private let closing = Mutex<Task<Void, Never>?>(nil)

    /// Duplicates stdin and stdout for transport ownership.
    ///
    /// When redirection is enabled, subsequent writes to process stdout go to stderr.
    /// Create the transport before the process writes any protocol or diagnostic output.
    public init(
      redirectStdoutToStderr: Bool = false,
      maximumFrameBytes: Int = ACPStdioFrameCodec.defaultMaximumFrameBytes
    ) throws {
      precondition(maximumFrameBytes >= 0)
      let input = try duplicateDescriptor(STDIN_FILENO)
      do {
        let output = try duplicateDescriptor(STDOUT_FILENO)
        let writer: POSIXWriter
        do {
          writer = try POSIXWriter(owning: output)
        } catch {
          closeStdioDescriptor(output)
          throw error
        }
        if redirectStdoutToStderr && dup2(STDERR_FILENO, STDOUT_FILENO) == -1 {
          throw POSIXFailure("dup2", errno)
        }
        self.writer = writer
      } catch {
        closeStdioDescriptor(input)
        throw error
      }
      let frames = StdioFrames(maximumFrameBytes: maximumFrameBytes)
      self.frames = frames
      reader = POSIXReader(
        owning: input, receive: { frames.receive($0) }, finish: { frames.finish($0) })
    }

    deinit { _ = shutdown() }

    /// Returns the single stream of complete stdin frames.
    public func makeIncoming() -> AsyncThrowingStream<Data, any Error> { frames.incoming.stream }

    /// Writes an NDJSON frame to the original stdout.
    public func send(_ frame: Data) async throws {
      guard closing.withLock({ $0 == nil }) else { throw ACPWire.closed }
      try await writer.send(frames.encode(frame))
    }

    /// Stops reading and closes the transport's duplicated descriptors.
    public func close() async { await shutdown().value }

    private func shutdown() -> Task<Void, Never> {
      let reader = self.reader
      let writer = self.writer
      return closing.withLock { closing in
        if let closing { return closing }
        let task = Task.detached {
          reader.stop()
          await writer.stop()
          await reader.wait()
        }
        closing = task
        return task
      }
    }
  }

  private func closeStdioDescriptor(_ fd: Int32) { _ = close(fd) }
#endif
