// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UIKit

/// The scene delegate: one window whose root is the host view controller; links from the system go to the host's queue.
open class ShellSceneDelegate: UIResponder, UIWindowSceneDelegate {
    public var window: UIWindow?

    public override init() {
        super.init()
    }

    open func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = HostViewController()
        window.makeKeyAndVisible()
        self.window = window

        // A cold start by URL: the link is queued before the page exists, and the page drains it when it subscribes.
        deliver(connectionOptions.urlContexts)

        #if DEBUG
        // `--queue-url <url>`: queue a link before the page exists, as a cold start by URL does (a headless stand-in: the
        // simulator's `openurl` asks a question nobody can answer).
        if let index = CommandLine.arguments.firstIndex(of: "--queue-url"), index + 1 < CommandLine.arguments.count {
            ShellHost.shared.receive(url: CommandLine.arguments[index + 1])
        }
        #endif
    }

    open func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        deliver(URLContexts)
    }

    private func deliver(_ contexts: Set<UIOpenURLContext>) {
        for context in contexts {
            ShellHost.shared.receive(url: context.url.absoluteString)
        }
    }
}
