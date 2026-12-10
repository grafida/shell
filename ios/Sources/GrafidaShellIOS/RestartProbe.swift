// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// `--restart-probe [N]`: can PHP run the worker N times in one process? Each round starts a worker, completes the
/// handshake, asks the start path, closes the input, waits for the exit, and prints one `PROBE {json}` line with the exit
/// status and the process's memory footprint, then the app exits.
enum RestartProbe {
    static let argument = "--restart-probe"

    static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)

        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }

        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    static func run(rounds: Int, configuration: ShellConfiguration) -> Int32 {
        PHPRuntime.allowRepeatedRuns = true

        var failures: Int32 = 0

        for round in 1...rounds {
            var options = PHPWorker.Options(configuration: configuration)
            options.echoLog = false
            let worker = PHPWorker(options: options)
            let started = Date()
            var line: [String: Any] = ["round": round, "footprintBefore": memoryFootprint()]

            do {
                try worker.start()

                switch worker.waitUntilReady() {
                case let .success(info):
                    line["ready"] = ["protocol": info.protocolVersion, "app": info.app ?? "", "version": info.version ?? ""]
                    line["handshakeMs"] = Int((worker.handshakeLatency ?? 0) * 1000)

                    let semaphore = DispatchSemaphore(value: 0)
                    let box = Box<String>("no answer")

                    worker.send(ShellRequest(method: "GET", url: ShellPolicy.origin + ShellPolicy.startPath)) { result in
                        switch result {
                        case let .success(response): box.value = "\(response.status) " + String(decoding: response.body, as: UTF8.self)
                        case let .failure(error): box.value = "error: \(error)"
                        }
                        semaphore.signal()
                    }

                    _ = semaphore.wait(timeout: .now() + 20)
                    line["apiApp"] = box.value
                case let .failure(error):
                    line["error"] = "\(error)"
                    failures += 1
                }

                worker.closeInput()
                let status = worker.waitForExit(timeout: 20)
                line["exit"] = status.map { Int($0) } ?? -999

                if status != 0 { failures += 1 }
            } catch {
                line["error"] = "\(error)"
                failures += 1
            }

            line["totalMs"] = Int(Date().timeIntervalSince(started) * 1000)
            line["footprintAfter"] = memoryFootprint()
            line["logTail"] = Array(worker.logTail.suffix(5))

            if let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                print("PROBE \(text)")
                fflush(stdout)
            }
        }

        return failures
    }
}
