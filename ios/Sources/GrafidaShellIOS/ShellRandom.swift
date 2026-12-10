// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import Security

enum ShellRandom {
    /// `bytes` random bytes from the system's generator, as lower-case hex.
    static func hex(bytes: Int) -> String {
        var buffer = [UInt8](repeating: 0, count: bytes)

        guard SecRandomCopyBytes(kSecRandomDefault, bytes, &buffer) == errSecSuccess else {
            // Never hand out a predictable id or token.
            fatalError("the system's random number generator failed")
        }

        return buffer.map { String(format: "%02x", $0) }.joined()
    }
}
