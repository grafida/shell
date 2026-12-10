// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import os

/// The PHP worker running inside this process, talking protocol v1 over three in-process pipes:
///
///     host --(frames)--> worker      host owns the write end, PHP the read end
///     host <--(frames)-- worker      PHP owns the write end, a reader thread the read end
///     host <--(text)---- worker      the worker's log: drained into the console and a ring buffer of the last lines
///
/// Threads: PHP runs on its own 16 MiB thread (`PHPRuntime`); one reader thread decodes worker frames, another drains
/// the log; blocking writes go through `writeQueue`; all state lives on the serial `queue`. Every completion handler
/// runs on `queue`, never on the PHP thread. The shell side of the protocol allows one request in flight; `send`
/// queues the rest in order.
final class PHPWorker: @unchecked Sendable {
    struct Options {
        /// Path under the bundle's `payload/` folder (the Info.plist key `GrafidaShellWorkerScript`).
        var script: String
        /// `shell.json`: `id`; names the queues and the log subsystem.
        var identifier: String
        /// `shell.json`: `worker.readyTimeoutMs`.
        var readyTimeout: TimeInterval = 15
        /// `shell.json`: `worker.maxBodyBytes`; PHP gets the same value through `SHELL_MAX_BODY_BYTES`.
        var maxBodyBytes: UInt64 = FrameProtocol.defaultMaxBodyBytes
        var logCapacity = 200
        /// Write each log line to stderr as `[worker] ...`.
        #if DEBUG
        var echoLog = true
        #else
        var echoLog = false
        #endif

        init(script: String, identifier: String = "grafida.shell") {
            self.script = script
            self.identifier = identifier
        }

        init(configuration: ShellConfiguration) {
            self.init(script: configuration.workerScript, identifier: configuration.manifest.id)
            readyTimeout = TimeInterval(configuration.manifest.worker.readyTimeoutMs) / 1000
            maxBodyBytes = configuration.manifest.worker.maxBodyBytes
        }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case notStarted
        case couldNotStart(String)
        case readyTimeout
        case exited(status: Int32)
        case protocolViolation(String)
        case writeFailed(errno: Int32)
        case shutDown

        var description: String {
            switch self {
            case .notStarted: return "the worker was not started"
            case let .couldNotStart(why): return "the worker could not start: \(why)"
            case .readyTimeout: return "the worker did not announce itself (ready) in time"
            case let .exited(status): return "worker exited (status \(status))"
            case let .protocolViolation(why): return "worker protocol violation: \(why)"
            case let .writeFailed(code): return "cannot write to the worker (errno \(code))"
            case .shutDown: return "the worker was shut down"
            }
        }
    }

    typealias Completion = @Sendable (Result<ShellResponse, Failure>) -> Void

    let options: Options

    private let queue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let logger: Logger
    private let exitGroup = DispatchGroup()
    private let readersGroup = DispatchGroup()
    private let ring: LogRing

    // State on `queue`.
    private var session = ShellSession()
    private var started = false
    private var failure: Failure?
    private var readyInfo: ReadyInfo?
    private var readyWaiters: [@Sendable (Result<ReadyInfo, Failure>) -> Void] = []
    private var pending: [(ShellRequest, Completion)] = []
    private var inFlight: Completion?
    private var exitCode: Int32?
    private var startedAt: Date?
    private var readyAt: Date?
    private var rawHandler: (@Sendable (Frame) -> Void)?
    private var deathReported = false

    /// Called once, on the worker's queue, when the worker ends on its own after `ready` (it exited, broke the protocol or could not
    /// be written to); never for a `shutdown()` the host asked for.
    var onDeath: (@Sendable (Failure) -> Void)?

    // On `writeQueue`.
    private var inputFD: Int32 = -1

    init(options: Options) {
        self.options = options
        queue = DispatchQueue(label: "\(options.identifier).worker", qos: .userInitiated)
        writeQueue = DispatchQueue(label: "\(options.identifier).worker.write", qos: .userInitiated)
        logger = Logger(subsystem: options.identifier, category: "worker")
        ring = LogRing(capacity: options.logCapacity)
    }

    // MARK: Observation

    /// The last log lines (at most `Options.logCapacity`), oldest first.
    var logTail: [String] { ring.lines }

    /// Called for each worker log line, on the log thread.
    var onLogLine: (@Sendable (String) -> Void)? {
        get { ring.observer }
        set { ring.observer = newValue }
    }

    /// The worker's exit status, once it has exited.
    var exitStatus: Int32? { queue.sync { exitCode } }

    /// Time from `start()` to `ready`, once known.
    var handshakeLatency: TimeInterval? {
        queue.sync { startedAt.flatMap { start in readyAt.map { $0.timeIntervalSince(start) } } }
    }

    // MARK: Lifecycle

    /// Creates the pipes and the PHP thread. Throws when PHP was already started in this process (and restarts are
    /// not allowed) or the pipes cannot be created.
    func start() throws {
        try queue.sync {
            guard !started else { throw Failure.couldNotStart("already started") }

            // A write to a pipe whose reader has gone must fail with EPIPE, never kill the app.
            signal(SIGPIPE, SIG_IGN)

            var toWorker: [Int32] = [-1, -1]
            var fromWorker: [Int32] = [-1, -1]
            var logPipe: [Int32] = [-1, -1]

            guard pipe(&toWorker) == 0, pipe(&fromWorker) == 0, pipe(&logPipe) == 0 else {
                for fd in toWorker + fromWorker + logPipe where fd >= 0 { close(fd) }
                throw Failure.couldNotStart("pipe() failed (errno \(errno))")
            }

            for fd in [toWorker[1], fromWorker[1], logPipe[1]] {
                _ = fcntl(fd, F_SETNOSIGPIPE, 1)
            }

            started = true
            startedAt = Date()
            inputFD = toWorker[1]
            exitGroup.enter()
            readersGroup.enter()
            readersGroup.enter()

            // PHP owns toWorker[0], fromWorker[1] and logPipe[1] from here on (closed even if it refuses to run).
            let bridge = PHPRuntime.BridgeFDs(input: toWorker[0], output: fromWorker[1], log: logPipe[1])
            let accepted = PHPRuntime.shared.run(script: options.script, bridge: bridge, maxBodyBytes: options.maxBodyBytes) { [self] status in
                queue.async { self.exited(status: status) }
            }

            guard accepted else {
                for fd in [toWorker[1], fromWorker[0], logPipe[0]] { close(fd) }
                inputFD = -1
                started = false
                exitGroup.leave()
                readersGroup.leave()
                readersGroup.leave()
                throw Failure.couldNotStart("PHP already ran in this process")
            }

            startReader(fd: fromWorker[0])
            startLogReader(fd: logPipe[0])

            queue.asyncAfter(deadline: .now() + options.readyTimeout) { [self] in
                if readyInfo == nil && failure == nil {
                    terminate(.readyTimeout)
                }
            }
        }
    }

    /// Calls `completion` (on the worker's queue) with the `ready` frame, or with why there will be none.
    func whenReady(_ completion: @escaping @Sendable (Result<ReadyInfo, Failure>) -> Void) {
        queue.async { [self] in
            if let readyInfo {
                completion(.success(readyInfo))
            } else if let failure {
                completion(.failure(failure))
            } else {
                readyWaiters.append(completion)
            }
        }
    }

    /// Blocks until `ready` or failure. Do not call from the worker's own queue.
    func waitUntilReady() -> Result<ReadyInfo, Failure> {
        let semaphore = DispatchSemaphore(value: 0)
        let box = Box<Result<ReadyInfo, Failure>>(.failure(.notStarted))

        whenReady { result in
            box.value = result
            semaphore.signal()
        }
        semaphore.wait()

        return box.value
    }

    /// Queues a request; `completion` gets the response, or why there will be none (a request that was in flight when
    /// the worker died fails with `.exited` or `.protocolViolation`).
    func send(_ request: ShellRequest, completion: @escaping Completion) {
        queue.async { [self] in
            if let failure {
                completion(.failure(failure))
            } else if !started {
                completion(.failure(.notStarted))
            } else {
                pending.append((request, completion))
                pump()
            }
        }
    }

    func send(_ request: ShellRequest) async throws -> ShellResponse {
        try await withCheckedThrowingContinuation { continuation in
            send(request) { continuation.resume(with: $0) }
        }
    }

    /// Asks the worker to finish and exit: a `shutdown` frame, then EOF on its input. Requests still queued fail with
    /// `.shutDown`; the one in flight is answered first.
    func shutdown() {
        queue.async { [self] in
            if failure == nil { failure = .shutDown }

            let queued = pending
            pending = []
            queued.forEach { $0.1(.failure(.shutDown)) }

            writeQueue.async { [self] in
                if inputFD >= 0, let bytes = try? FrameEncoder.encode(.shutdown) {
                    _ = writeAll(fd: inputFD, bytes)
                }

                closeInputLocked()
            }
        }
    }

    /// EOF on the worker's input without a `shutdown` frame: the worker exits at once.
    func closeInput() {
        writeQueue.async { [self] in closeInputLocked() }
    }

    /// Blocks until PHP has returned from the worker script and both pipes it wrote to have been drained; its exit
    /// status, or nil on timeout.
    func waitForExit(timeout: TimeInterval) -> Int32? {
        let deadline = DispatchTime.now() + timeout

        guard exitGroup.wait(timeout: deadline) == .success, readersGroup.wait(timeout: deadline) == .success else {
            return nil
        }

        return exitStatus
    }

    // MARK: Raw access (conformance tests)

    /// Writes bytes to the worker's input exactly as given, whatever they are.
    func sendRaw(_ bytes: Data) {
        writeQueue.async { [self] in
            if inputFD >= 0 { _ = writeAll(fd: inputFD, bytes) }
        }
    }

    /// After `ready`, hands every worker frame to `handler` instead of the session (which would reject, for instance,
    /// a response nobody asked for).
    func setRawHandler(_ handler: (@Sendable (Frame) -> Void)?) {
        queue.sync { rawHandler = handler }
    }

    // MARK: Internals (on `queue`)

    private func pump() {
        guard failure == nil, readyInfo != nil, inFlight == nil, !pending.isEmpty else { return }

        let (request, completion) = pending.removeFirst()

        do {
            let id = try session.beginRequest()
            let bytes = try FrameEncoder.encode(.request(id: id, request))

            inFlight = completion
            writeQueue.async { [self] in
                guard inputFD >= 0 else {
                    queue.async { self.terminate(.writeFailed(errno: EBADF)) }
                    return
                }

                if let code = writeAll(fd: inputFD, bytes) {
                    queue.async { self.terminate(.writeFailed(errno: code)) }
                }
            }
        } catch {
            completion(.failure(.protocolViolation("\(error)")))
            pump()
        }
    }

    private func handle(_ frame: Frame) {
        if readyInfo != nil, let rawHandler {
            rawHandler(frame)
            return
        }

        do {
            switch try session.receive(frame) {
            case let .ready(info):
                readyInfo = info
                readyAt = Date()
                let waiters = readyWaiters
                readyWaiters = []
                waiters.forEach { $0(.success(info)) }
                pump()
            case let .response(_, response):
                let completion = inFlight
                inFlight = nil
                completion?(.success(response))
                pump()
            case .shutdown:
                // The worker is about to exit on its own; the exit status follows.
                break
            }
        } catch {
            terminate(.protocolViolation("\(error)"))
        }
    }

    private func readerEnded(_ error: ProtocolError?) {
        if let error {
            terminate(.protocolViolation(error.rawValue))
        }
    }

    private func exited(status: Int32) {
        exitCode = status
        terminate(.exited(status: status))
        exitGroup.leave()
    }

    /// Ends the session for everyone waiting. The first cause wins for requests made later.
    private func terminate(_ cause: Failure) {
        let intended = failure == .shutDown

        if failure == nil || failure == .shutDown { failure = cause }

        if readyInfo != nil, !intended, !deathReported {
            deathReported = true
            onDeath?(cause)
        }

        let waiters = readyWaiters
        readyWaiters = []
        waiters.forEach { $0(.failure(cause)) }

        let flying = inFlight
        inFlight = nil
        flying?(.failure(cause))

        let queued = pending
        pending = []
        queued.forEach { $0.1(.failure(cause)) }

        if case .exited = cause {} else {
            closeInput()
        }
    }

    // MARK: Pipes

    private func closeInputLocked() {
        if inputFD >= 0 {
            close(inputFD)
            inputFD = -1
        }
    }

    /// Returns nil on success or the errno.
    private func writeAll(fd: Int32, _ data: Data) -> Int32? {
        var offset = 0

        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32? in
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)

                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }

                offset += n
            }

            return nil
        }
    }

    private func startReader(fd: Int32) {
        let thread = Thread { [self] in
            var decoder = FrameDecoder(maxBodyBytes: options.maxBodyBytes)
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            var ended: ProtocolError?

            readLoop: while true {
                let n = read(fd, &buffer, buffer.count)

                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }

                if n == 0 {
                    do { try decoder.finish() } catch { ended = error as? ProtocolError ?? .truncated }
                    break
                }

                decoder.feed(buffer[0..<n])

                do {
                    while let frame = try decoder.next() {
                        queue.async { self.handle(frame) }
                    }
                } catch {
                    ended = error as? ProtocolError ?? .badHeader
                    break readLoop
                }
            }

            close(fd)
            queue.async { self.readerEnded(ended) }
            readersGroup.leave()
        }
        thread.name = "worker-frames"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }

    private func startLogReader(fd: Int32) {
        let thread = Thread { [self] in
            var buffer = [UInt8](repeating: 0, count: 16 << 10)
            var partial = [UInt8]()

            func emit(_ bytes: [UInt8]) {
                var text = String(decoding: bytes, as: UTF8.self)

                if text.hasSuffix("\r") { text.removeLast() }

                ring.append(text)

                if options.echoLog {
                    fputs("[worker] \(text)\n", stderr)
                }

                // A worker's stderr can carry what the user typed or fetched: private outside Debug builds.
                #if DEBUG
                logger.info("\(text, privacy: .public)")
                #else
                logger.info("\(text, privacy: .private)")
                #endif
            }

            while true {
                let n = read(fd, &buffer, buffer.count)

                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }

                if n == 0 { break }

                for byte in buffer[0..<n] {
                    if byte == 0x0A {
                        emit(partial)
                        partial.removeAll(keepingCapacity: true)
                    } else {
                        partial.append(byte)
                    }
                }
            }

            if !partial.isEmpty { emit(partial) }

            close(fd)
            readersGroup.leave()
        }
        thread.name = "worker-log"
        thread.qualityOfService = .userInitiated
        thread.stackSize = 1 << 20
        thread.start()
    }
}

/// The last N log lines.
final class LogRing: @unchecked Sendable {
    private let capacity: Int
    private let lock = NSLock()
    private var storage: [String] = []
    private var observerStorage: (@Sendable (String) -> Void)?

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var observer: (@Sendable (String) -> Void)? {
        get { lock.withLock { observerStorage } }
        set { lock.withLock { observerStorage = newValue } }
    }

    var lines: [String] { lock.withLock { storage } }

    func append(_ line: String) {
        let callback: (@Sendable (String) -> Void)? = lock.withLock {
            storage.append(line)

            if storage.count > capacity { storage.removeFirst(storage.count - capacity) }

            return observerStorage
        }

        callback?(line)
    }
}

/// A mutable cell for handing a result across threads inside tests and helpers.
final class Box<T>: @unchecked Sendable {
    var value: T

    init(_ value: T) {
        self.value = value
    }
}
