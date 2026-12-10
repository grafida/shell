// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import UIKit
import WebKit

/// The app-wide owner of the worker, the open-URL queue and the native endpoints. One per process.
final class ShellHost: NativeHost {
    static let shared = ShellHost()

    let openURLs = OpenURLQueue()
    let tokens = TokenStore()
    private var picker: FilePicker?
    let launchedAt = Date()

    /// Tells the page that a URL is waiting (set by the view controller once the web view exists).
    var pageNotifier: ((String) -> Void)?

    /// What the view controller should do about a worker that died after `ready`.
    enum DeathDecision { case restart, giveUp }

    enum WorkerState { case starting, ready, failed }

    /// Called on the main thread when the running worker dies by itself.
    var onWorkerDied: ((PHPWorker.Failure, DeathDecision) -> Void)?
    var restartPolicy: RestartPolicy
    private(set) var workerState = WorkerState.starting
    private(set) var deathCount = 0

    private(set) var worker: PHPWorker?
    /// nil when the app's `shell.json` or Info.plist is unusable (`configurationProblem` says why): the view controller
    /// then shows its error view and starts nothing.
    private(set) var handler: ShellSchemeHandler?

    let configuration: ShellConfiguration?
    let configurationProblem: ShellConfiguration.Problem?

    /// Milestones for the timing log: name to seconds since launch.
    private(set) var milestones: [(String, TimeInterval)] = []

    private init() {
        switch ShellConfiguration.load(from: .main) {
        case let .success(configuration):
            self.configuration = configuration
            configurationProblem = nil
            let manifest = configuration.manifest
            restartPolicy = RestartPolicy(maxRestarts: manifest.worker.restart.max, window: TimeInterval(manifest.worker.restart.windowSeconds))
            configuration.apply()

            #if DEBUG
            for warning in ShellConfiguration.warnings(for: manifest, bundleIdentifier: Bundle.main.bundleIdentifier, urlSchemes: ShellConfiguration.urlSchemes(in: .main)) {
                fputs("[host] warning: \(warning)\n", stderr)
            }
            #endif
        case let .failure(problem):
            configuration = nil
            configurationProblem = problem
            restartPolicy = RestartPolicy()
        }

        notifications.onLink = { [weak self] url in self?.receive(url: url) }

        if let configuration {
            var native = NativeEndpoints(host: self, queue: openURLs, shellVersion: ShellConfiguration.shellVersion, tokens: tokens)
            native.notificationsEnabled = configuration.manifest.notifications != nil
            handler = ShellSchemeHandler(native: native, tokens: tokens, maxBodyBytes: Int(clamping: configuration.manifest.worker.maxBodyBytes))
        }
    }

    func mark(_ name: String) {
        let elapsed = Date().timeIntervalSince(launchedAt)
        milestones.append((name, elapsed))
        fputs(String(format: "[host] %@ at %.0f ms\n", name, elapsed * 1000), stderr)
    }

    /// Starts a fresh worker (stopping a previous one that is still alive) and reports the handshake on the main thread.
    func startWorker(completion: @escaping (Result<ReadyInfo, PHPWorker.Failure>) -> Void) {
        guard let configuration else {
            completion(.failure(.couldNotStart(configurationProblem?.description ?? "the app is not configured")))

            return
        }

        let previous = worker

        DispatchQueue.global(qos: .userInitiated).async {
            if let previous {
                previous.shutdown()

                if previous.waitForExit(timeout: 5) == nil {
                    DispatchQueue.main.async {
                        completion(.failure(.couldNotStart("the previous worker is still running")))
                    }

                    return
                }
            }

            let worker = PHPWorker(options: PHPWorker.Options(configuration: configuration))

            worker.onDeath = { [weak self, weak worker] failure in
                DispatchQueue.main.async {
                    guard let self, let worker, self.worker === worker else { return }

                    self.workerDied(failure)
                }
            }

            DispatchQueue.main.async {
                self.workerState = .starting
                self.worker = worker
                self.handler?.worker = worker
                self.mark("worker starting")

                do {
                    try worker.start()
                } catch let failure as PHPWorker.Failure {
                    completion(.failure(failure))

                    return
                } catch {
                    completion(.failure(.couldNotStart("\(error)")))

                    return
                }

                worker.whenReady { result in
                    DispatchQueue.main.async {
                        if case .success = result {
                            self.workerState = .ready
                            self.mark("worker ready")
                        } else {
                            self.workerState = .failed
                        }

                        completion(result)
                    }
                }
            }
        }
    }

    private func workerDied(_ failure: PHPWorker.Failure) {
        deathCount += 1
        let decision: DeathDecision = restartPolicy.allowRestart(at: Date()) ? .restart : .giveUp

        if decision == .giveUp { workerState = .failed }

        fputs("[host] worker died (\(failure)); \(decision == .restart ? "restarting" : "giving up")\n", stderr)
        onWorkerDied?(failure, decision)
    }

    /// A URL the system handed the app (a deep link, or a clicked notification's link). Only URLs of the manifest's `deepLinks.schemes` are kept; they are
    /// queued first, so one that arrives before the page exists is not lost, and the page is nudged afterwards.
    /// Main thread.
    @discardableResult
    func receive(url: String) -> Bool {
        guard let accepted = DeepLinks.accept(url) else {
            fputs("[host] ignored a URL that is not a deep link\n", stderr)

            return false
        }

        openURLs.push(accepted)
        fputs("[host] deep link queued (\(accepted.utf8.count) bytes)\n", stderr)
        pageNotifier?(accepted)

        return true
    }

    // MARK: NativeHost

    func webViewVersion() -> String {
        "WKWebView (iOS \(UIDevice.current.systemVersion))"
    }

    let notifications = NotificationService()

    func notificationStatus(completion: @escaping (NotificationRules.Permission) -> Void) {
        notifications.status(completion: completion)
    }

    func requestNotificationPermission(completion: @escaping (NotificationRules.Permission) -> Void) {
        notifications.requestPermission(completion: completion)
    }

    func admitNotification() -> Bool {
        notifications.admit()
    }

    func showNotification(_ notification: NotificationRules.Prepared, completion: @escaping (Result<Void, NotificationService.Refusal>) -> Void) {
        notifications.show(notification, completion: completion)
    }

    func pickFiles(extensions: [String], multiple: Bool, completion: @escaping (FilePicker.Result) -> Void) {
        guard picker == nil else {
            completion(.busy)

            return
        }

        guard let presenter = Self.topViewController() else {
            completion(.failed("no window to present the picker from"))

            return
        }

        let picker = FilePicker()
        self.picker = picker

        picker.present(types: FilePicker.contentTypes(forExtensions: extensions), multiple: multiple, from: presenter) { [weak self] result in
            self?.picker = nil
            completion(result)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var top = scene?.windows.first { $0.isKeyWindow }?.rootViewController ?? scene?.windows.first?.rootViewController

        while let presented = top?.presentedViewController { top = presented }

        return top
    }

    func open(url: String, completion: @escaping (Bool) -> Void) {
        guard let target = URL(string: url) else {
            completion(false)

            return
        }

        UIApplication.shared.open(target, options: [:], completionHandler: completion)
    }
}
