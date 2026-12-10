// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import GrafidaPHP

/// Runs PHP in this process. The embed SAPI cannot be restarted, so `run` works once per process.
final class PHPRuntime: @unchecked Sendable {
    static let shared = PHPRuntime()

    /// The three descriptors behind `grafida_bridge_streams()`; PHP owns them after `run`.
    struct BridgeFDs {
        var input: Int32
        var output: Int32
        var log: Int32
    }

    /// PHP's stack: the worker's call depth plus the C stack of libxml2/curl/sqlite needs more than a secondary
    /// thread's default 512 KiB.
    static let stackSize = 16 << 20

    /// Lifts the once-per-process guard here and in C. Off by default: only the restart probe (`--restart-probe`) and the
    /// tests turn it on, to find out what a second run costs.
    nonisolated(unsafe) static var allowRepeatedRuns = false

    private let lock = NSLock()
    private var started = false

    private init() {}

    /// The bundle's `payload/` folder (the PHP app, and its php.ini when it ships one).
    var payloadURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("payload", isDirectory: true)
    }

    /// The INI the embedded PHP runs with: `payload/php.ini` when the app ships one, else the package's default.
    var iniURL: URL {
        let own = payloadURL.appendingPathComponent("php.ini")

        if FileManager.default.fileExists(atPath: own.path) { return own }

        return Bundle.module.url(forResource: "php", withExtension: "ini") ?? own
    }

    /// Starts the PHP thread. Returns false if PHP was already started in this process (the descriptors are then closed:
    /// they belong to PHP in every case).
    /// `script` is a path relative to `payload/`; `maxBodyBytes` is the shell's body limit, which the worker reads from
    /// `SHELL_MAX_BODY_BYTES`. `completion` runs on the PHP thread with the script's exit status
    /// (-1 when PHP could not start).
    @discardableResult
    func run(script: String, bridge: BridgeFDs? = nil, maxBodyBytes: UInt64 = FrameProtocol.defaultMaxBodyBytes, completion: @escaping @Sendable (Int32) -> Void) -> Bool {
        lock.lock()
        let first = !started
        started = true
        lock.unlock()

        guard first || PHPRuntime.allowRepeatedRuns else {
            if let bridge {
                close(bridge.input)
                close(bridge.output)
                close(bridge.log)
            }

            return false
        }

        grafida_php_allow_rerun(PHPRuntime.allowRepeatedRuns ? 1 : 0)

        let payload = payloadURL.path
        setenv("GRAFIDA_PAYLOAD", payload, 1)
        // shell.json's worker.maxBodyBytes
        setenv("SHELL_MAX_BODY_BYTES", String(maxBodyBytes), 1)

        let iniPath = iniURL.path
        let scriptPath = payloadURL.appendingPathComponent(script).path
        let fds = bridge ?? BridgeFDs(input: -1, output: -1, log: -1)

        let thread = Thread {
            // PHP keeps argv for the process lifetime: the strings are deliberately never freed.
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(scriptPath), nil]
            let status = argv.withUnsafeMutableBufferPointer { buffer in
                grafida_php_run(iniPath, scriptPath, fds.input, fds.output, fds.log, 1, buffer.baseAddress)
            }
            completion(status)
        }
        thread.name = "PHP"
        thread.stackSize = PHPRuntime.stackSize
        thread.qualityOfService = .userInitiated
        thread.start()

        return true
    }
}
