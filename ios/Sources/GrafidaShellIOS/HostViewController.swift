// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import UIKit
import WebKit

/// The one screen: a native "Starting..." view while the worker starts, then the web view with the SPA, or a native
/// error view (exit status, the worker's last log lines, "Try again").
final class HostViewController: UIViewController {
    private let host = ShellHost.shared

    private var webView: WKWebView?
    private var startingView: UIView?
    private var errorView: UIView?
    private var automation: Automation?
    private var firstLoadFinished = false

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .systemBackground
        automation = Automation.fromLaunchArguments()

        // The probes own the PHP runtime in this process; the host must not start a second worker.
        let probes = [ShellAppDelegate.runScriptArgument, RestartProbe.argument]

        // Likewise the unit tests (the app hosts them): each test starts its own workers.
        let underTest = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

        if underTest || CommandLine.arguments.contains(where: probes.contains) {
            return
        }

        // A worker that dies after `ready` is started again (`worker.restart` in shell.json) and the page is loaded afresh;
        // beyond that the native error view shows what the worker said last.
        host.onWorkerDied = { [weak self] failure, decision in
            switch decision {
            case .restart: self?.start()
            case .giveUp: self?.showError(failure)
            }
        }

        start()
    }

    // MARK: States

    private func start() {
        errorView?.removeFromSuperview()
        errorView = nil
        webView?.isHidden = true
        showStarting()

        host.startWorker { [weak self] result in
            guard let self else { return }

            switch result {
            case .success:
                self.showWeb()
            case let .failure(failure):
                self.showError(failure)
            }
        }
    }

    private func showStarting() {
        guard startingView == nil else { return }

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.startAnimating()

        let label = UILabel()
        label.text = "Starting\u{2026}"
        label.font = .preferredFont(forTextStyle: .title2)
        label.textColor = .secondaryLabel

        let stack = UIStackView(arrangedSubviews: [spinner, label])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])

        startingView = stack
    }

    private func hideStarting() {
        startingView?.removeFromSuperview()
        startingView = nil
    }

    private func showWeb() {
        hideStarting()

        guard let handler = host.handler else {
            showError(.couldNotStart(host.configurationProblem?.description ?? "the app is not configured"))

            return
        }

        webView?.isHidden = false

        if let webView {
            // A restarted worker: the page may hold half-finished state, so load it afresh.
            webView.load(URLRequest(url: URL(string: ShellPolicy.origin + ShellPolicy.startPath)!))

            return
        }

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(handler, forURLScheme: ShellPolicy.scheme)
        configuration.websiteDataStore = .default()
        Self.letTabReachLinks(configuration.preferences)

        if ShellPolicy.frameGuard {
            configuration.userContentController.addUserScript(
                WKUserScript(source: ShellPolicy.frameBuster(), injectionTime: .atDocumentStart, forMainFrameOnly: false)
            )
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        // The page is laid out over the whole web view: no inset for the home indicator (see the constraints below).
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        #if DEBUG
        webView.isInspectable = true
        #endif

        view.addSubview(webView)

        NSLayoutConstraint.activate([
            // Below the status bar, but down to the screen's bottom edge: stopping at the safe area left an empty strip
            // above the home indicator that made the page look cut off. The display's rounded corners clip a few pixels
            // of the page's bottom corners instead, and the home indicator floats over the page as in other apps.
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        self.webView = webView

        host.pageNotifier = { [weak webView] url in
            webView?.evaluateJavaScript(DeepLinks.dispatchScript(for: url), completionHandler: nil)
        }

        webView.load(URLRequest(url: URL(string: ShellPolicy.origin + ShellPolicy.startPath)!))
    }

    /// With a hardware keyboard, Tab moves only between text fields in an iOS web view unless WebKit's "tabs to links"
    /// preference is on (Safari's "Press Tab to highlight each item"). `WKPreferences.tabFocusesLinks` is public on macOS
    /// but declared for macOS only; iOS WebKit implements it (its setter answers at run time, iOS 27 simulator), so it is
    /// set through KVC behind `responds(to:)`. Should a WebKit lack it, Tab keeps the system's behaviour. Returns whether
    /// the preference is on.
    @discardableResult
    static func letTabReachLinks(_ preferences: WKPreferences) -> Bool {
        guard preferences.responds(to: NSSelectorFromString("setTabFocusesLinks:")) else { return false }

        preferences.setValue(true, forKey: "tabFocusesLinks")

        return (preferences.value(forKey: "tabFocusesLinks") as? Bool) == true
    }

    private func showError(_ failure: PHPWorker.Failure) {
        hideStarting()
        webView?.isHidden = true
        errorView?.removeFromSuperview()

        let title = UILabel()
        // The desktop shell's failure alert: the app's title, then "The application cannot start."
        title.text = host.configuration?.manifest.title
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? "The application"
        title.font = .preferredFont(forTextStyle: .title1)
        title.numberOfLines = 0

        let message = UILabel()
        message.text = "The application cannot start."
        message.font = .preferredFont(forTextStyle: .title3)
        message.numberOfLines = 0

        let reason = UILabel()
        reason.text = failure.description
        reason.font = .preferredFont(forTextStyle: .headline)
        reason.textColor = .secondaryLabel
        reason.numberOfLines = 0

        let log = UITextView()
        log.isEditable = false
        log.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        log.backgroundColor = .secondarySystemBackground
        log.layer.cornerRadius = 8
        let lines = host.worker?.logTail.suffix(30) ?? []
        log.text = lines.isEmpty ? "(the worker wrote nothing to its log)" : lines.joined(separator: "\n")

        var buttonConfiguration = UIButton.Configuration.filled()
        buttonConfiguration.title = "Try again"
        let button = UIButton(configuration: buttonConfiguration, primaryAction: UIAction { [weak self] _ in
            self?.host.restartPolicy.reset()
            self?.start()
        })

        let stack = UIStackView(arrangedSubviews: [title, message, reason, log, button])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -32),
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -32),
        ])

        errorView = stack
    }

    fileprivate func open(_ url: String) {
        host.open(url: url) { _ in }
    }
}

// MARK: Navigation policy

extension HostViewController: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url?.absoluteString else {
            decisionHandler(.cancel)

            return
        }

        let user = navigationAction.navigationType == .linkActivated || navigationAction.navigationType == .formSubmitted

        // Only the app's own pages may render in the main frame (`for_main_frame_response`).
        if navigationAction.targetFrame?.isMainFrame ?? false, ![.app, .blank].contains(ShellPolicy.classify(url)) {
            if user, case let .openExternally(external) = ShellPolicy.forNavigation(url: url, user: true) {
                open(external)
            }

            decisionHandler(.cancel)

            return
        }

        // A subframe may only be sent to the app's pages by a frame of the app (M1): a foreign frame's `location = ...`
        // or the initial load of an iframe it embeds would make WebKit request them with no `Origin`.
        let decision: ShellPolicy.Decision

        if let target = navigationAction.targetFrame, !target.isMainFrame {
            // `sourceFrame` is declared non-null; ask through KVC so a nil from WebKit stays nil.
            let source = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo
            let sourceIsApp = source.map { ShellPolicy.frameIsApp(protocol: $0.securityOrigin.protocol, host: $0.securityOrigin.host) }
            decision = ShellPolicy.forSubframeNavigation(url: url, user: user, sourceIsApp: sourceIsApp)
        } else {
            decision = ShellPolicy.forNavigation(url: url, user: user)
        }

        switch decision {
        case .allow:
            decisionHandler(.allow)
        case let .openExternally(external):
            open(external)
            decisionHandler(.cancel)
        case .refuse:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !firstLoadFinished else { return }

        firstLoadFinished = true
        host.mark("first page load finished")
        automation?.run(in: webView, host: host)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        #if DEBUG
        fputs("[host] navigation failed: \(error.localizedDescription)\n", stderr)
        #endif
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        #if DEBUG
        fputs("[host] provisional navigation failed: \(error.localizedDescription)\n", stderr)
        #endif
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        fputs("[host] web content process terminated; reloading\n", stderr)
        webView.reload()
    }
}

extension HostViewController: WKUIDelegate {
    /// `window.open` and `target=_blank`: never a new window; an http(s) URL goes to the system browser.
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url?.absoluteString,
           case let .openExternally(external) = ShellPolicy.forNewWindow(url: url, user: true) {
            open(external)
        }

        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }
}
