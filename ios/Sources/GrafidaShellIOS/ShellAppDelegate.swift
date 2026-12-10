// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UIKit

/// The application delegate of a Grafida shell app. An app subclasses nothing and adds nothing to it:
///
///     @main final class AppDelegate: ShellAppDelegate {}
///
/// and names `ShellSceneDelegate` as its scene delegate (or relies on `configurationForConnecting`, which does).
open class ShellAppDelegate: UIResponder, UIApplicationDelegate {
    /// Debug hook: `--run-script <path under payload/>` runs one PHP script with no bridge, prints what it writes to stdout,
    /// and exits with its status. The host starts no worker.
    static let runScriptArgument = "--run-script"

    public override init() {
        super.init()
    }

    open func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: Self.runScriptArgument), index + 1 < CommandLine.arguments.count {
            let script = CommandLine.arguments[index + 1]

            PHPRuntime.shared.run(script: script) { status in
                fflush(stdout)
                exit(status)
            }
        }

        if let index = CommandLine.arguments.firstIndex(of: RestartProbe.argument), case let .success(configuration) = ShellConfiguration.load() {
            let rounds = CommandLine.arguments.dropFirst(index + 1).first.flatMap { Int($0) } ?? 5

            // The probe needs the manifest's policy (start path, scheme) before the host exists.
            configuration.apply()

            Thread.detachNewThread {
                let failures = RestartProbe.run(rounds: rounds, configuration: configuration)
                fflush(stdout)
                exit(failures == 0 ? 0 : 1)
            }
        }
        #endif

        // A worker that dies before `ready` can be started again from the error view (PHP can run again).
        PHPRuntime.allowRepeatedRuns = true

        // Notification taps can launch the app: the delegate must be set before launch finishes. Only an app that opted
        // in (`notifications` in shell.json) gets a delegate.
        if ShellHost.shared.configuration?.manifest.notifications != nil {
            ShellHost.shared.notifications.install()
        }

        return true
    }

    open func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = ShellSceneDelegate.self

        return configuration
    }
}
