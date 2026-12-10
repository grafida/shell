// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import WebKit

/// Answers `shell://app/...` for the web view: `/_native/*` natively, everything else through the PHP worker as a
/// request frame. All WebKit calls happen on the main thread; the worker's completions hop back to it. A task that
/// WebKit stopped is never touched again (WebKit raises an exception if one is).
final class ShellSchemeHandler: NSObject, WKURLSchemeHandler {
    /// `shell.json`: `worker.maxBodyBytes`.
    let maxBodyBytes: Int

    /// The worker answering requests; replaced when the user restarts it.
    var worker: PHPWorker?
    var native: NativeEndpoints

    /// Tasks WebKit has started and not stopped, and that we have not finished (main thread only).
    private var active = Set<ObjectIdentifier>()

    /// File tokens issued by the picker; resolved into `x-shell-file-path` for the worker.
    let tokens: TokenStore

    init(native: NativeEndpoints, tokens: TokenStore = TokenStore(), maxBodyBytes: Int = Int(FrameProtocol.defaultMaxBodyBytes)) {
        self.native = native
        self.tokens = tokens
        self.maxBodyBytes = maxBodyBytes
    }

    // MARK: WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let id = ObjectIdentifier(urlSchemeTask as AnyObject)
        active.insert(id)

        let request = urlSchemeTask.request

        guard let url = request.url?.absoluteString else {
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: 400, code: "bad_request"), verbatim: true)

            return
        }

        let method = request.httpMethod ?? "GET"
        let headers = ShellPolicy.headerMap(from: request.allHTTPHeaderFields)

        if ShellPolicy.frameGuard, !ShellPolicy.frameMayRequest(requestFrame(of: urlSchemeTask)) {
            #if DEBUG
            fputs("[host] \(method) \(url) from a foreign frame refused\n", stderr)
            #endif
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: 403, code: "cross_origin"), verbatim: true)

            return
        }

        if case let .reject(status, code) = ShellPolicy.gate(url: url, headers: headers) {
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: status, code: code), verbatim: true)

            return
        }

        guard let body = Self.readBody(of: request, limit: maxBodyBytes) else {
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: 413, code: "body_too_large"), verbatim: true)

            return
        }

        if let endpoint = ShellPolicy.nativeEndpoint(in: url) {
            native.handle(method: method, endpoint: endpoint, body: body) { [weak self] response in
                DispatchQueue.main.async {
                    self?.finish(urlSchemeTask, response, verbatim: true)
                }
            }

            return
        }

        guard let worker else {
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: 503, code: "worker_unavailable"), verbatim: true)

            return
        }

        // The page never names a path: a file token becomes the path header, and a path header from the page is dropped.
        let workerHeaders: HeaderMap

        switch FileHeaders.rewrite(headers, store: tokens) {
        case let .success(rewritten):
            workerHeaders = rewritten
        case let .failure(rejection):
            finish(urlSchemeTask, ShellPolicy.errorResponse(status: 400, code: rejection.code), verbatim: true)

            return
        }

        #if DEBUG
        fputs("[host] worker request \(method) \(url)\n", stderr)
        #endif

        let shellRequest = ShellRequest(method: method, url: url, headers: workerHeaders, body: body)

        // The app may go to the background while the worker is answering: ask for time to finish the request.
        let background = BackgroundTask.begin("worker request")

        worker.send(shellRequest) { [weak self] result in
            DispatchQueue.main.async {
                defer { background.end() }

                switch result {
                case let .success(response):
                    self?.finish(urlSchemeTask, response, url: url)
                case let .failure(failure):
                    self?.finish(
                        urlSchemeTask,
                        ShellPolicy.errorResponse(status: 503, code: "worker_unavailable", detail: failure.description),
                        verbatim: true
                    )
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        active.remove(ObjectIdentifier(urlSchemeTask as AnyObject))
    }

    // MARK: Helpers

    /// "WebKit names no frame" has been logged.
    private var frameUnknownNoted = false

    /// The frame that made the task's request. The public `WKURLSchemeTask` says nothing about who asked, so this
    /// reads WebKit's private `_frame` (a `WKFrameInfo`) behind `responds(to:)`, as the macOS shell does. A private
    /// API: fine for an experimental host that is not distributed through a store; revisit before any store
    /// distribution. Should the selector go, the request is let through and that is logged once, rather than the app
    /// going dark.
    private func requestFrame(of task: any WKURLSchemeTask) -> ShellPolicy.RequestFrame {
        let object = task as AnyObject
        let selector = NSSelectorFromString("_frame")

        guard object.responds(to: selector) else {
            if !frameUnknownNoted {
                frameUnknownNoted = true
                fputs("[host] WebKit names no frame for scheme requests: foreign-frame requests cannot be refused\n", stderr)
            }

            return .unavailable
        }

        guard let frame = object.perform(selector)?.takeUnretainedValue() as? WKFrameInfo else {
            fputs("[host] a scheme request names no frame: refused\n", stderr)

            return .none
        }

        return .frame(isMainFrame: frame.isMainFrame, protocol: frame.securityOrigin.protocol, host: frame.securityOrigin.host)
    }

    /// Completes the task unless WebKit stopped it meanwhile. `verbatim`: the shell's own answers keep their headers
    /// as they are; the worker's get the no-store and framing rules.
    private func finish(_ task: any WKURLSchemeTask, _ response: ShellResponse, url: String? = nil, verbatim: Bool = false) {
        guard active.remove(ObjectIdentifier(task as AnyObject)) != nil else { return }

        let fields = verbatim
            ? response.headers.mapValues { $0.joined(separator: ", ") }
            : ShellPolicy.responseFields(for: response.headers, url: url ?? "")

        let http = HTTPURLResponse(
            url: task.request.url ?? URL(string: ShellPolicy.origin)!,
            statusCode: response.status,
            httpVersion: "HTTP/1.1",
            headerFields: fields
        )

        task.didReceive(http ?? URLResponse(url: task.request.url!, mimeType: nil, expectedContentLength: response.body.count, textEncodingName: nil))

        if !response.body.isEmpty {
            task.didReceive(response.body)
        }

        task.didFinish()
    }

    /// The request's body: `httpBody`, or the stream read to its end. `nil` when it exceeds `limit` (reading stops there).
    static func readBody(of request: URLRequest, limit: Int) -> Data? {
        if let data = request.httpBody {
            return data.count > limit ? nil : data
        }

        guard let stream = request.httpBodyStream else { return Data() }

        stream.open()
        defer { stream.close() }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)

            if count <= 0 { break }

            data.append(buffer, count: count)

            if data.count > limit { return nil }
        }

        return data
    }
}
