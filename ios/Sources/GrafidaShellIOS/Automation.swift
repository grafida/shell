// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import UIKit
import WebKit

/// Debug builds only: `--automation <name>` evaluates `payload/automation/<name>.js` in the page once the page has drawn its
/// layout (`payload/automation/_ready.js`, when the app ships one, is an expression that turns true then; without it the
/// page's `load` event counts), prints `AUTOMATION {json}` to stdout and writes the same line to `automation-result.json` in the app's
/// temporary directory. With `--automation-exit` the app then exits. Release builds compile this to nothing.
final class Automation {
    static let argument = "--automation"
    static let exitArgument = "--automation-exit"

    #if DEBUG
    /// `automation-on-launch.txt` in the app's tmp directory: the script to run on the next launch that has no arguments.
    static var launchRequestURL: URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("automation-on-launch.txt") }

    let name: String
    let exitAfter: Bool

    private init(name: String, exitAfter: Bool) {
        self.name = name
        self.exitAfter = exitAfter
    }

    static func fromLaunchArguments() -> Automation? {
        let arguments = CommandLine.arguments

        let name: String

        if let index = arguments.firstIndex(of: argument), index + 1 < arguments.count {
            name = arguments[index + 1]
        } else if let queued = try? String(contentsOf: launchRequestURL, encoding: .utf8) {
            // A launch by URL cannot carry arguments: a name left in the app's tmp directory (never exits afterwards).
            name = queued.trimmingCharacters(in: .whitespacesAndNewlines)
            try? FileManager.default.removeItem(at: launchRequestURL)
        } else {
            return nil
        }

        // A name is a file stem, never a path.
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }

        return Automation(name: name, exitAfter: arguments.contains(exitArgument))
    }

    func run(in webView: WKWebView, host: ShellHost) {
        // Native routines have no script: they act on the host itself.
        if name == "worker-death" {
            waitForLayout(in: webView, host: host, deadline: Date().addingTimeInterval(30)) { [self] drawn in
                guard drawn else {
                    finish(["error": "the page did not draw its layout within 30 s"])

                    return
                }

                runWorkerDeath(in: webView, host: host, round: 1, results: [])
            }

            return
        }

        let url = PHPRuntime.shared.payloadURL.appendingPathComponent("automation/\(name).js")

        guard let script = try? String(contentsOf: url, encoding: .utf8) else {
            finish(["error": "no such automation script: \(name)"])

            return
        }

        waitForLayout(in: webView, host: host, deadline: Date().addingTimeInterval(30)) { [self] drawn in
            guard drawn else {
                finish(["error": "the page did not draw its layout within 30 s"])

                return
            }

            // `--open-url <url>`: the app opens its own URL through the system, so it comes back through the scene delegate
            // exactly as a link from another app does (`simctl openurl` shows a system confirmation nobody can answer headless).
            if let index = CommandLine.arguments.firstIndex(of: "--open-url"), index + 1 < CommandLine.arguments.count,
               let target = URL(string: CommandLine.arguments[index + 1]) {
                UIApplication.shared.open(target, options: [:]) { accepted in
                    fputs("[host] open-url accepted=\(accepted)\n", stderr)
                }
            }

            webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case let .success(value):
                    self.finish(["result": value ?? NSNull()])
                case let .failure(error):
                    self.finish(["error": "\(error.localizedDescription)"])
                }
            }
        }
    }

    /// Sends the worker a malformed frame four times in a row, each time after the previous restart finished: the host should restart it
    /// and reload the page three times, and show its error view the fourth time (at most 3 restarts in 60 s).
    private func runWorkerDeath(in webView: WKWebView, host: ShellHost, round: Int, results: [[String: Any]]) {
        guard round <= 4, let old = host.worker else {
            finish(["result": results])

            return
        }

        let deathsBefore = host.deathCount
        let started = Date()

        // Not a frame at all: the worker's reader refuses it (`bad_magic`) and the worker ends with a failure status.
        old.sendRaw(Data(repeating: 0xFF, count: 16))

        func settle() {
            let elapsed = Int(Date().timeIntervalSince(started) * 1000)
            var entry: [String: Any] = ["round": round, "ms": elapsed]

            if host.deathCount > deathsBefore, host.workerState == .failed {
                entry["outcome"] = "error view"
                self.runWorkerDeath(in: webView, host: host, round: round + 1, results: results + [entry])
            } else if host.deathCount > deathsBefore, host.worker !== old, host.workerState == .ready {
                // The page is reloaded once the new worker is ready: wait for its layout and ask the new worker something.
                self.waitForLayout(in: webView, host: host, deadline: Date().addingTimeInterval(20)) { drawn in
                    webView.callAsyncJavaScript("return (await fetch(startPath)).status", arguments: ["startPath": ShellPolicy.startPath], in: nil, in: .page) { result in
                        entry["outcome"] = "restarted"
                        entry["pageDrawn"] = drawn
                        if case let .success(status) = result { entry["startPathStatus"] = status }
                        self.runWorkerDeath(in: webView, host: host, round: round + 1, results: results + [entry])
                    }
                }
            } else if Date().timeIntervalSince(started) > 40 {
                entry["outcome"] = "timeout"
                self.finish(["result": results + [entry]])
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { settle() }
            }
        }

        settle()
    }

    /// `payload/automation/_ready.js` when the app ships one, else "the document finished loading".
    private static func readyExpression() -> String {
        let url = PHPRuntime.shared.payloadURL.appendingPathComponent("automation/_ready.js")

        if let expression = try? String(contentsOf: url, encoding: .utf8) {
            return "(\(expression.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: ";")))) === true"
        }

        return "document.readyState === 'complete'"
    }

    private func waitForLayout(in webView: WKWebView, host: ShellHost, deadline: Date, completion: @escaping (Bool) -> Void) {
        webView.evaluateJavaScript(Self.readyExpression()) { value, _ in
            if (value as? Bool) == true {
                host.mark("page drew its layout")
                completion(true)
            } else if Date() > deadline {
                completion(false)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.waitForLayout(in: webView, host: host, deadline: deadline, completion: completion)
                }
            }
        }
    }

    private func finish(_ object: [String: Any]) {
        var object = object
        object["automation"] = name

        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])) ?? Data("{}".utf8)
        let line = "AUTOMATION " + String(decoding: data, as: UTF8.self)

        print(line)
        fflush(stdout)

        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("automation-result.json")
        try? Data(line.utf8).write(to: file)

        if exitAfter {
            exit(0)
        }
    }
    #else
    static func fromLaunchArguments() -> Automation? { nil }
    func run(in webView: WKWebView, host: ShellHost) {}
    #endif
}
