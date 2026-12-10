// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// The members of the app's `shell.json` the iOS host reads. The desktop shell validates the whole file against
/// `schema/shell.schema.json` and refuses unknown members; this decoder takes the subset it needs and ignores the rest
/// (window, menu, webview, dev, logDir and so on have no meaning on iPadOS). The defaults are the desktop's
/// (`src/manifest.rs`).
struct ShellManifest: Decodable, Equatable {
    struct DeepLinks: Decodable, Equatable {
        var schemes: [String] = []

        init(schemes: [String] = []) { self.schemes = schemes }
    }

    struct Worker: Decodable, Equatable {
        struct Restart: Decodable, Equatable {
            var max = 3
            var windowSeconds = 60

            init(max: Int = 3, windowSeconds: Int = 60) {
                self.max = max
                self.windowSeconds = windowSeconds
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                max = try container.decodeIfPresent(Int.self, forKey: .max) ?? 3
                windowSeconds = try container.decodeIfPresent(Int.self, forKey: .windowSeconds) ?? 60
            }

            private enum CodingKeys: String, CodingKey { case max, windowSeconds }
        }

        var readyTimeoutMs = 15_000
        var maxBodyBytes = FrameProtocol.defaultMaxBodyBytes
        var restart = Restart()

        init() {}

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            readyTimeoutMs = try container.decodeIfPresent(Int.self, forKey: .readyTimeoutMs) ?? 15_000
            maxBodyBytes = try container.decodeIfPresent(UInt64.self, forKey: .maxBodyBytes) ?? FrameProtocol.defaultMaxBodyBytes
            restart = try container.decodeIfPresent(Restart.self, forKey: .restart) ?? Restart()
        }

        private enum CodingKeys: String, CodingKey { case readyTimeoutMs, maxBodyBytes, restart }
    }

    /// Present as `{}` or with members: the app wants system notifications. Nothing else about it matters here.
    struct Notifications: Decodable, Equatable {
        init() {}
        init(from decoder: any Decoder) throws {}
    }

    /// `webview.frameGuard` (default on): only the app's own frames may show or request its pages.
    struct WebView: Decodable, Equatable {
        var frameGuard = true

        init() {}

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            frameGuard = try container.decodeIfPresent(Bool.self, forKey: .frameGuard) ?? true
        }

        private enum CodingKeys: String, CodingKey { case frameGuard }
    }

    var id: String
    var title: String
    var scheme: String
    var startPath = "/"
    var noStorePaths: [String] = []
    var deepLinks: DeepLinks?
    var notifications: Notifications?
    var worker = Worker()
    var webview = WebView()

    enum LoadError: Error, Equatable, CustomStringConvertible {
        case missing
        case unreadable(String)
        case invalid(String)

        var description: String {
            switch self {
            case .missing: return "shell.json is missing from the app bundle"
            case let .unreadable(why): return "shell.json cannot be read: \(why)"
            case let .invalid(why): return "shell.json is invalid: \(why)"
            }
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        scheme = try container.decode(String.self, forKey: .scheme)
        startPath = try container.decodeIfPresent(String.self, forKey: .startPath) ?? "/"
        noStorePaths = try container.decodeIfPresent([String].self, forKey: .noStorePaths) ?? []
        deepLinks = try container.decodeIfPresent(DeepLinks.self, forKey: .deepLinks)
        notifications = try container.decodeIfPresent(Notifications.self, forKey: .notifications)
        worker = try container.decodeIfPresent(Worker.self, forKey: .worker) ?? Worker()
        webview = try container.decodeIfPresent(WebView.self, forKey: .webview) ?? WebView()

        guard startPath.hasPrefix("/") else {
            throw DecodingError.dataCorruptedError(forKey: .startPath, in: container, debugDescription: "startPath must start with /")
        }

        guard !scheme.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .scheme, in: container, debugDescription: "scheme is empty")
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, scheme, startPath, noStorePaths, deepLinks, notifications, worker, webview
    }

    init(id: String, title: String, scheme: String) {
        self.id = id
        self.title = title
        self.scheme = scheme
    }

    static func decode(_ data: Data) throws -> ShellManifest {
        do {
            return try JSONDecoder().decode(ShellManifest.self, from: data)
        } catch let DecodingError.keyNotFound(key, _) {
            throw LoadError.invalid("the member \"\(key.stringValue)\" is required")
        } catch let DecodingError.dataCorrupted(context) {
            throw LoadError.invalid(context.debugDescription)
        } catch let DecodingError.typeMismatch(_, context) {
            throw LoadError.invalid("\(context.codingPath.map(\.stringValue).joined(separator: ".")): wrong type")
        } catch {
            throw LoadError.invalid("\(error)")
        }
    }

    /// `shell.json` at the root of `bundle`.
    static func load(from bundle: Bundle) throws -> ShellManifest {
        guard let url = bundle.url(forResource: "shell", withExtension: "json") else { throw LoadError.missing }

        do {
            return try decode(Data(contentsOf: url))
        } catch let error as LoadError {
            throw error
        } catch {
            throw LoadError.unreadable(error.localizedDescription)
        }
    }
}

/// Everything the host needs from the app: the manifest plus the iOS-only build-time settings, which live in the app's
/// Info.plist because the desktop manifest parser rejects unknown members.
struct ShellConfiguration: Equatable {
    /// Info.plist: the worker script, a path under `payload/` (for example `app/src/worker.php`). Required.
    static let workerScriptKey = "GrafidaShellWorkerScript"

    var manifest: ShellManifest
    var workerScript: String

    /// The version reported to the page (`/_native/info`, `shell`). The shell's own version with `-ios`; a release of
    /// grafida/shell bumps it together with Cargo.toml.
    static let shellVersion = "0.6.0-ios"

    enum Problem: Error, Equatable, CustomStringConvertible {
        case manifest(ShellManifest.LoadError)
        case workerScriptMissing

        var description: String {
            switch self {
            case let .manifest(error): return error.description
            case .workerScriptMissing: return "the Info.plist key \(ShellConfiguration.workerScriptKey) (the worker script under payload/) is missing"
            }
        }
    }

    init(manifest: ShellManifest, workerScript: String) {
        self.manifest = manifest
        self.workerScript = workerScript
    }

    /// Reads the app bundle. Fails with a message fit for the host's error view.
    static func load(from bundle: Bundle = .main) -> Result<ShellConfiguration, Problem> {
        let manifest: ShellManifest

        do {
            manifest = try ShellManifest.load(from: bundle)
        } catch let error as ShellManifest.LoadError {
            return .failure(.manifest(error))
        } catch {
            return .failure(.manifest(.unreadable("\(error)")))
        }

        guard let script = (bundle.object(forInfoDictionaryKey: workerScriptKey) as? String)?.trimmingCharacters(in: .whitespaces),
              !script.isEmpty
        else { return .failure(.workerScriptMissing) }

        return .success(ShellConfiguration(manifest: manifest, workerScript: script))
    }

    /// Debug-log warnings about a bundle that does not match its manifest. Never fatal.
    static func warnings(for manifest: ShellManifest, bundleIdentifier: String?, urlSchemes: [String]) -> [String] {
        var warnings: [String] = []

        if let bundleIdentifier, bundleIdentifier != manifest.id {
            warnings.append("the bundle id \(bundleIdentifier) differs from the manifest id \(manifest.id)")
        }

        let registered = Set(urlSchemes.map { $0.lowercased() })

        for scheme in manifest.deepLinks?.schemes ?? [] where !registered.contains(scheme.lowercased()) {
            warnings.append("the deep-link scheme \(scheme) is not in CFBundleURLTypes")
        }

        return warnings
    }

    /// The URL schemes in an Info.plist's `CFBundleURLTypes`.
    static func urlSchemes(in bundle: Bundle) -> [String] {
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []

        return types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
    }

    /// Hands the manifest's values to the process-wide policy.
    func apply() {
        ShellPolicy.configure(scheme: manifest.scheme, noStorePaths: manifest.noStorePaths, startPath: manifest.startPath, frameGuard: manifest.webview.frameGuard)
        DeepLinks.configure(schemes: manifest.deepLinks?.schemes ?? [])
    }
}
