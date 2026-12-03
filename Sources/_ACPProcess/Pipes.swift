// SPDX-License-Identifier: Apache-2.0 WITH Swift-exception
// Copyright (c) 2026 Xudong Xu

#if os(macOS) || os(Linux)
  import Dispatch
  import Foundation
  import Synchronization

  #if os(macOS)
    import Darwin
  #else
    import Glibc
  #endif

  package struct POSIXFailure: Error, CustomStringConvertible {
    package let operation: String
    package let code: Int32

    package init(_ operation: String, _ code: Int32) {
      self.operation = operation
      self.code = code
    }

    package var description: String { "\(operation) (errno \(code))" }
  }

  package func duplicateDescriptor(_ fd: Int32) throws -> Int32 {
    let descriptor = fcntl(fd, F_DUPFD_CLOEXEC, 3)
    guard descriptor >= 0 else { throw POSIXFailure("fcntl(F_DUPFD_CLOEXEC)", errno) }
    return descriptor
  }

  package final class POSIXReader: Sendable {
    private struct State {
      var stopping = false
      var stopped = false
      var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    package init(
      owning fd: Int32,
      receive: @escaping @Sendable (Data) -> Void,
      finish: @escaping @Sendable ((any Error)?) -> Void
    ) {
      Thread.detachNewThread { [self] in
        let error = readPipe(fd, receive: receive)
        _ = close(fd)
        finish(error)
        let waiters = state.withLock { state in
          state.stopped = true
          let waiters = state.waiters
          state.waiters.removeAll()
          return waiters
        }
        for waiter in waiters { waiter.resume() }
      }
    }

    package func stop() { state.withLock { $0.stopping = true } }

    package func wait() async {
      await withCheckedContinuation { waiter in
        let stopped = state.withLock { state in
          if !state.stopped { state.waiters.append(waiter) }
          return state.stopped
        }
        if stopped { waiter.resume() }
      }
    }

    private func readPipe(_ fd: Int32, receive: @Sendable (Data) -> Void) -> (any Error)? {
      var buffer = [UInt8](repeating: 0, count: 16_384)
      while !state.withLock({ $0.stopping }) {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let ready = poll(&descriptor, 1, 50)
        if ready == 0 { continue }
        if ready < 0 {
          if errno == EINTR { continue }
          return POSIXFailure("poll", errno)
        }
        let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if count == 0 { return nil }
        if count < 0 {
          if errno == EINTR || errno == EAGAIN { continue }
          return POSIXFailure("read", errno)
        }
        receive(Data(buffer.prefix(count)))
      }
      return nil
    }
  }

  package final class POSIXWriter: Sendable {
    private let queue = DispatchQueue(label: "swift-acp.pipe-writer")
    private let descriptor: Mutex<Int32?>
    private let stopped = Mutex(false)

    package init(owning fd: Int32) throws {
      #if os(macOS)
        guard fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
          throw POSIXFailure("fcntl(F_SETNOSIGPIPE)", errno)
        }
      #endif
      descriptor = Mutex(fd)
    }

    deinit {
      if let fd = descriptor.withLock({ $0 }) { _ = close(fd) }
    }

    package func send(_ bytes: Data) async throws {
      try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, any Error>) in
        queue.async {
          guard !self.stopped.withLock({ $0 }), let fd = self.descriptor.withLock({ $0 }) else {
            reply.resume(throwing: POSIXFailure("write", EBADF))
            return
          }
          do {
            try self.writePipe(fd, bytes)
            reply.resume()
          } catch {
            reply.resume(throwing: error)
          }
        }
      }
    }

    package func stop() async {
      stopped.withLock { $0 = true }
      await withCheckedContinuation { reply in
        queue.async {
          let fd = self.descriptor.withLock { fd -> Int32? in
            defer { fd = nil }
            return fd
          }
          if let fd { _ = close(fd) }
          reply.resume()
        }
      }
    }

    private func writePipe(_ fd: Int32, _ data: Data) throws {
      #if os(Linux)
        var mask = sigset_t()
        var previous = sigset_t()
        sigemptyset(&mask)
        sigaddset(&mask, SIGPIPE)
        let maskError = pthread_sigmask(SIG_BLOCK, &mask, &previous)
        guard maskError == 0 else { throw POSIXFailure("pthread_sigmask", maskError) }
        defer { _ = pthread_sigmask(SIG_SETMASK, &previous, nil) }
        var pending = sigset_t()
        sigpending(&pending)
      #endif
      try data.withUnsafeBytes { bytes in
        guard let base = bytes.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
          if stopped.withLock({ $0 }) { throw POSIXFailure("write", EBADF) }
          var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
          let ready = poll(&descriptor, 1, 50)
          if ready == 0 { continue }
          if ready < 0 {
            if errno == EINTR { continue }
            throw POSIXFailure("poll", errno)
          }
          let count = write(fd, base.advanced(by: offset), min(bytes.count - offset, 512))
          if count > 0 {
            offset += count
          } else if count < 0 {
            let code = errno
            if code == EINTR || code == EAGAIN { continue }
            #if os(Linux)
              if code == EPIPE && sigismember(&pending, SIGPIPE) == 0 {
                var timeout = timespec(tv_sec: 0, tv_nsec: 0)
                while sigtimedwait(&mask, nil, &timeout) == -1 && errno == EINTR {}
              }
            #endif
            throw POSIXFailure("write", code)
          } else {
            throw POSIXFailure("write", EIO)
          }
        }
      }
    }
  }
#endif
