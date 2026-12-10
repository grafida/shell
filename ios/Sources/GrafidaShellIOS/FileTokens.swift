// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// File tokens: what the file picker hands the page instead of a path (the Rust shell's `tokens.rs`). A token is `<session>-<secret>`: the
/// session part (16 hex characters) is random per process, the secret part (32 hex characters) per pick. The page can only use a token to name
/// a file picked in this session; a token from an earlier session is recognisably stale rather than merely unknown.
final class TokenStore: @unchecked Sendable {
    enum Failure: String, Error {
        case unknown = "unknown_file_token"
        case stale = "stale_file_token"
    }

    private let lock = NSLock()
    private let session = ShellRandom.hex(bytes: 8)
    private var picked: [String: String] = [:]

    func issue(path: String) -> String {
        let token = "\(session)-\(ShellRandom.hex(bytes: 16))"

        lock.lock()
        picked[token] = path
        lock.unlock()

        return token
    }

    func resolve(_ token: String) -> Result<String, Failure> {
        lock.lock()
        defer { lock.unlock() }

        if let path = picked[token] { return .success(path) }

        if let dash = token.firstIndex(of: "-") {
            let other = String(token[..<dash])
            let secret = String(token[token.index(after: dash)...])

            if other != session, Self.isHex(other, length: 16), Self.isHex(secret, length: 32) { return .failure(.stale) }
        }

        return .failure(.unknown)
    }

    private static func isHex(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) || ($0 >= 0x41 && $0 <= 0x46) }
    }
}

/// The rewrite the shell applies to every request that is not `/_native/*` (`bridge.rs`, rule 4): any `x-shell-file-path` the page sent is
/// dropped, and an `x-shell-file` token is resolved into `x-shell-file-path` (`400` for an unknown, stale or repeated token, without contacting
/// the worker). The token header never reaches the worker.
enum FileHeaders {
    static let tokenHeader = "x-shell-file"
    static let pathHeader = "x-shell-file-path"

    struct Rejection: Error, Equatable {
        let code: String
    }

    static func rewrite(_ headers: HeaderMap, store: TokenStore) -> Result<HeaderMap, Rejection> {
        var headers = headers
        headers[pathHeader] = nil

        guard let tokens = headers.removeValue(forKey: tokenHeader) else { return .success(headers) }

        guard tokens.count == 1 else { return .failure(Rejection(code: "bad_file_token")) }

        switch store.resolve(tokens[0].trimmingCharacters(in: .whitespaces)) {
        case let .success(path):
            // A path that cannot travel in a header (it would split it; CRLF is one Character in Swift, hence the scalars) is refused rather than altered.
            guard !path.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else { return .failure(Rejection(code: "unsupported_path")) }

            headers[pathHeader] = [path]

            return .success(headers)
        case let .failure(failure):
            return .failure(Rejection(code: failure.rawValue))
        }
    }
}
