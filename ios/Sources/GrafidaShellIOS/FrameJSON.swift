// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation

/// A parsed JSON value. Numbers keep their raw token, so the frame layer can tell `17` from `17.0`, `1.7e1` and
/// `9007199254740993`, which `JSONSerialization` would all turn into one `NSNumber`.
indirect enum JSONValue: Equatable {
    case null
    case bool(Bool)
    case number(String)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

/// A strict RFC 8259 parser over the header's bytes: UTF-8 only, no BOM, no trailing garbage, no lone surrogates,
/// nesting up to 512 (what the PHP decoder accepts). Any failure is `bad_json`.
enum FrameJSON {
    struct Failure: Error {}

    static let maxDepth = 512

    static func parse(_ bytes: [UInt8]) throws -> JSONValue {
        guard isValidUTF8(bytes) else { throw Failure() }

        var parser = Parser(bytes: bytes)
        try parser.skipWhitespace()
        let value = try parser.parseValue(depth: 1)
        try parser.skipWhitespace()

        guard parser.index == bytes.count else { throw Failure() }

        return value
    }

    /// Strict UTF-8: no overlong forms, no surrogates, nothing above U+10FFFF.
    static func isValidUTF8(_ bytes: [UInt8]) -> Bool {
        var i = 0
        let n = bytes.count

        while i < n {
            let b0 = bytes[i]

            if b0 < 0x80 {
                i += 1
                continue
            }

            let need: Int
            let minimum: UInt32
            var scalar: UInt32

            switch b0 {
            case 0xC2...0xDF: need = 1; minimum = 0x80; scalar = UInt32(b0 & 0x1F)
            case 0xE0...0xEF: need = 2; minimum = 0x800; scalar = UInt32(b0 & 0x0F)
            case 0xF0...0xF4: need = 3; minimum = 0x10000; scalar = UInt32(b0 & 0x07)
            default: return false
            }


            for k in 1...need {
                guard i + k < n else { return false }
                let b = bytes[i + k]
                guard b & 0xC0 == 0x80 else { return false }
                scalar = scalar << 6 | UInt32(b & 0x3F)
            }

            if scalar < minimum || scalar > 0x10FFFF || (0xD800...0xDFFF).contains(scalar) { return false }

            i += need + 1
        }

        return true
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func skipWhitespace() throws {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) {
                index += 1
            }
        }

        mutating func parseValue(depth: Int) throws -> JSONValue {
            guard depth <= FrameJSON.maxDepth, index < bytes.count else { throw Failure() }

            switch bytes[index] {
            case UInt8(ascii: "{"): return try parseObject(depth: depth)
            case UInt8(ascii: "["): return try parseArray(depth: depth)
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try parseNumber()
            }
        }

        mutating func expect(_ literal: String) throws {
            let expected = Array(literal.utf8)

            guard index + expected.count <= bytes.count, Array(bytes[index..<index + expected.count]) == expected else {
                throw Failure()
            }

            index += expected.count
        }

        mutating func parseObject(depth: Int) throws -> JSONValue {
            index += 1
            var members: [String: JSONValue] = [:]

            try skipWhitespace()

            if index < bytes.count, bytes[index] == UInt8(ascii: "}") {
                index += 1
                return .object(members)
            }

            while true {
                try skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw Failure() }
                let key = try parseString()
                try skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw Failure() }
                index += 1
                try skipWhitespace()
                members[key] = try parseValue(depth: depth + 1)
                try skipWhitespace()
                guard index < bytes.count else { throw Failure() }

                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                    continue
                }

                guard bytes[index] == UInt8(ascii: "}") else { throw Failure() }
                index += 1

                return .object(members)
            }
        }

        mutating func parseArray(depth: Int) throws -> JSONValue {
            index += 1
            var items: [JSONValue] = []

            try skipWhitespace()

            if index < bytes.count, bytes[index] == UInt8(ascii: "]") {
                index += 1
                return .array(items)
            }

            while true {
                try skipWhitespace()
                items.append(try parseValue(depth: depth + 1))
                try skipWhitespace()
                guard index < bytes.count else { throw Failure() }

                if bytes[index] == UInt8(ascii: ",") {
                    index += 1
                    continue
                }

                guard bytes[index] == UInt8(ascii: "]") else { throw Failure() }
                index += 1

                return .array(items)
            }
        }

        mutating func parseNumber() throws -> JSONValue {
            let start = index

            func digits(_ p: inout Parser) -> Int {
                var count = 0
                while p.index < p.bytes.count, (0x30...0x39).contains(p.bytes[p.index]) {
                    p.index += 1
                    count += 1
                }
                return count
            }

            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }

            guard index < bytes.count else { throw Failure() }

            if bytes[index] == UInt8(ascii: "0") {
                index += 1
            } else {
                guard (0x31...0x39).contains(bytes[index]) else { throw Failure() }
                _ = digits(&self)
            }

            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                guard digits(&self) > 0 else { throw Failure() }
            }

            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                index += 1

                if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }

                guard digits(&self) > 0 else { throw Failure() }
            }

            return .number(String(decoding: bytes[start..<index], as: UTF8.self))
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count else { throw Failure() }

            var value: UInt32 = 0

            for _ in 0..<4 {
                let b = bytes[index]
                let digit: UInt32

                switch b {
                case 0x30...0x39: digit = UInt32(b - 0x30)
                case 0x41...0x46: digit = UInt32(b - 0x41 + 10)
                case 0x61...0x66: digit = UInt32(b - 0x61 + 10)
                default: throw Failure()
                }

                value = value << 4 | digit
                index += 1
            }

            return value
        }

        mutating func parseString() throws -> String {
            index += 1 // opening quote
            var out = [UInt8]()

            while true {
                guard index < bytes.count else { throw Failure() }

                let b = bytes[index]
                index += 1

                switch b {
                case UInt8(ascii: "\""):
                    return String(decoding: out, as: UTF8.self)
                case 0x00..<0x20:
                    throw Failure()
                case UInt8(ascii: "\\"):
                    guard index < bytes.count else { throw Failure() }
                    let e = bytes[index]
                    index += 1

                    switch e {
                    case UInt8(ascii: "\""): out.append(0x22)
                    case UInt8(ascii: "\\"): out.append(0x5C)
                    case UInt8(ascii: "/"): out.append(0x2F)
                    case UInt8(ascii: "b"): out.append(0x08)
                    case UInt8(ascii: "f"): out.append(0x0C)
                    case UInt8(ascii: "n"): out.append(0x0A)
                    case UInt8(ascii: "r"): out.append(0x0D)
                    case UInt8(ascii: "t"): out.append(0x09)
                    case UInt8(ascii: "u"):
                        var code = try hex4()

                        if (0xD800...0xDBFF).contains(code) {
                            // A high surrogate must be followed by an escaped low one.
                            guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else {
                                throw Failure()
                            }

                            index += 2
                            let low = try hex4()

                            guard (0xDC00...0xDFFF).contains(low) else { throw Failure() }

                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        } else if (0xDC00...0xDFFF).contains(code) {
                            throw Failure()
                        }

                        guard let scalar = Unicode.Scalar(code) else { throw Failure() }
                        out.append(contentsOf: Array(String(Character(scalar)).utf8))
                    default:
                        throw Failure()
                    }
                default:
                    out.append(b)
                }
            }
        }
    }
}
