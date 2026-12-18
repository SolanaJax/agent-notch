import Foundation

/// Strict JSON that keeps a file's key order and number spelling, for editing
/// someone else's settings file without disturbing what is not ours.
///
/// Foundation's parser loses both: it sorts or shuffles keys and rewrites numbers.
/// Claude Code writes its settings with two-space indentation in insertion order,
/// and `rendered` writes the same way, so a file Claude Code wrote comes back byte
/// for byte apart from the change. Strict on purpose: comments, trailing commas and
/// anything else Claude Code itself would reject are refused, not repaired. So is an
/// object with a key written twice: Claude Code reads only the last copy, so an edit
/// to either copy could be undone or hidden by the other, and no edit is safe.
///
/// Every key and string is compared as its exact Unicode scalars (`isExactly`), as
/// JSON and JavaScript compare them. Swift's own `==` takes two spellings of one
/// accented letter, `é` and `e` with a combining accent, for the same text, and even
/// the Kelvin sign for `K`: a file edited from one spelling to the other would read as
/// unchanged, and its old copy could be put back over the edit.
public indirect enum OrderedJSON: Sendable, Equatable {
    case object([(key: String, value: OrderedJSON)])
    case array([OrderedJSON])
    case string(String)
    /// The number as written, so `1.50` stays `1.50`.
    case number(String)
    case bool(Bool)
    case null

    public static func == (lhs: OrderedJSON, rhs: OrderedJSON) -> Bool {
        switch (lhs, rhs) {
        case (.object(let a), .object(let b)): a.count == b.count && zip(a, b).allSatisfy { $0.key.isExactly($1.key) && $0.value == $1.value }
        case (.array(let a), .array(let b)): a == b
        case (.string(let a), .string(let b)): a.isExactly(b)
        case (.number(let a), .number(let b)): a.isExactly(b)
        case (.bool(let a), .bool(let b)): a == b
        case (.null, .null): true
        default: false
        }
    }

    /// Equal as data: object keys in any order. Numbers must be spelt the same:
    /// compared as doubles, two integers past 2^53 that differ read as equal, and a
    /// file whose edit was only such a number would be taken for the old one.
    public func sameContent(as other: OrderedJSON) -> Bool {
        switch (self, other) {
        case (.object(let a), .object(let b)):
            guard a.count == b.count else { return false }
            return a.allSatisfy { pair in b.contains { $0.key.isExactly(pair.key) && $0.value.sameContent(as: pair.value) } }
                && b.allSatisfy { pair in a.contains { $0.key.isExactly(pair.key) && $0.value.sameContent(as: pair.value) } }
        case (.array(let a), .array(let b)):
            return a.count == b.count && zip(a, b).allSatisfy { $0.sameContent(as: $1) }
        default:
            return self == other
        }
    }

    // MARK: Access

    public subscript(key: String) -> OrderedJSON? {
        guard case .object(let pairs) = self else { return nil }
        return pairs.last { $0.key.isExactly(key) }?.value
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var objectPairs: [(key: String, value: OrderedJSON)]? {
        if case .object(let pairs) = self { return pairs }
        return nil
    }

    public var arrayValue: [OrderedJSON]? {
        if case .array(let items) = self { return items }
        return nil
    }

    /// The object with `key` set, in place when present and appended when not; nil
    /// removes it. Unchanged when this is not an object.
    public func setting(_ key: String, to value: OrderedJSON?) -> OrderedJSON {
        guard case .object(var pairs) = self else { return self }
        if let index = pairs.firstIndex(where: { $0.key.isExactly(key) }) {
            if let value {
                pairs[index].value = value
            } else {
                pairs.remove(at: index)
            }
        } else if let value {
            pairs.append((key, value))
        }
        return .object(pairs)
    }

    // MARK: Parse

    public struct ParseError: Error, Equatable {
        public let offset: Int
        /// Set when the error is a key written twice in one object.
        public var duplicateKey: String?
    }

    public static func parse(_ data: Data) throws -> OrderedJSON {
        var parser = Parser(bytes: Array(data))
        parser.skipSpace()
        let value = try parser.value(depth: 0)
        parser.skipSpace()
        guard parser.index == parser.bytes.count else { throw ParseError(offset: parser.index) }
        return value
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        /// Deep enough for any settings file, shallow enough that a hostile one
        /// cannot exhaust the stack.
        static let maximumDepth = 128

        mutating func skipSpace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        func fail() -> ParseError { ParseError(offset: index) }

        mutating func expect(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard index + expected.count <= bytes.count, Array(bytes[index..<index + expected.count]) == expected else { throw fail() }
            index += expected.count
        }

        mutating func value(depth: Int) throws -> OrderedJSON {
            guard depth < Self.maximumDepth, index < bytes.count else { throw fail() }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try object(depth: depth)
            case UInt8(ascii: "["): return try array(depth: depth)
            case UInt8(ascii: "\""): return .string(try string())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return .number(try number())
            }
        }

        mutating func object(depth: Int) throws -> OrderedJSON {
            index += 1
            var pairs: [(key: String, value: OrderedJSON)] = []
            /// By their exact bytes, not as Swift `String`s, which would hash two
            /// spellings of one accented key as one.
            var keys = Set<[UInt8]>()
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
            while true {
                skipSpace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw fail() }
                let start = index
                let key = try string()
                // Two spellings of one accented key are two keys, to Claude Code as
                // here: neither hides the other.
                guard keys.insert(Array(key.utf8)).inserted else { throw ParseError(offset: start, duplicateKey: key) }
                skipSpace()
                try expect(":")
                skipSpace()
                pairs.append((key, try value(depth: depth + 1)))
                skipSpace()
                guard index < bytes.count else { throw fail() }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(pairs) }
                throw fail()
            }
        }

        mutating func array(depth: Int) throws -> OrderedJSON {
            index += 1
            var items: [OrderedJSON] = []
            skipSpace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skipSpace()
                items.append(try value(depth: depth + 1))
                skipSpace()
                guard index < bytes.count else { throw fail() }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw fail()
            }
        }

        mutating func string() throws -> String {
            index += 1
            var scalars = String.UnicodeScalarView()
            var raw: [UInt8] = []
            func flush() throws {
                guard !raw.isEmpty else { return }
                guard let text = String(bytes: raw, encoding: .utf8) else { throw fail() }
                scalars.append(contentsOf: text.unicodeScalars)
                raw.removeAll()
            }
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") {
                    index += 1
                    try flush()
                    return String(scalars)
                }
                guard byte >= 0x20 else { throw fail() }
                if byte != UInt8(ascii: "\\") {
                    raw.append(byte)
                    index += 1
                    continue
                }
                try flush()
                index += 1
                guard index < bytes.count else { throw fail() }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800..<0xDC00).contains(code), index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                        index += 2
                        let low = try hex4()
                        guard (0xDC00..<0xE000).contains(low) else { throw fail() }
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    }
                    // A lone surrogate cannot be held in a Swift string.
                    guard let scalar = Unicode.Scalar(code) else { throw fail() }
                    scalars.append(scalar)
                default:
                    throw fail()
                }
            }
            throw fail()
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count, let text = String(bytes: bytes[index..<index + 4], encoding: .ascii),
                  text.allSatisfy(\.isHexDigit), let code = UInt32(text, radix: 16) else { throw fail() }
            index += 4
            return code
        }

        mutating func number() throws -> String {
            let start = index
            func digits() -> Int {
                let from = index
                while index < bytes.count, (0x30...0x39).contains(bytes[index]) { index += 1 }
                return index - from
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
            guard index < bytes.count else { throw fail() }
            if bytes[index] == UInt8(ascii: "0") {
                index += 1
            } else {
                guard digits() > 0 else { throw fail() }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
                index += 1
                guard digits() > 0 else { throw fail() }
            }
            if index < bytes.count, bytes[index] == UInt8(ascii: "e") || bytes[index] == UInt8(ascii: "E") {
                index += 1
                if index < bytes.count, bytes[index] == UInt8(ascii: "+") || bytes[index] == UInt8(ascii: "-") { index += 1 }
                guard digits() > 0 else { throw fail() }
            }
            return String(decoding: bytes[start..<index], as: UTF8.self)
        }
    }

    // MARK: Render

    /// Two-space indentation and `"key": value`, as `JSON.stringify(value, null, 2)`
    /// writes it, which is how Claude Code saves its settings.
    public func rendered() -> String {
        var out = ""
        render(into: &out, indent: 0)
        return out
    }

    private func render(into out: inout String, indent: Int) {
        let pad = String(repeating: "  ", count: indent + 1)
        let closing = String(repeating: "  ", count: indent)
        switch self {
        case .object(let pairs):
            guard !pairs.isEmpty else { out += "{}"; return }
            out += "{\n"
            for (offset, pair) in pairs.enumerated() {
                out += pad + Self.quoted(pair.key) + ": "
                pair.value.render(into: &out, indent: indent + 1)
                out += offset == pairs.count - 1 ? "\n" : ",\n"
            }
            out += closing + "}"
        case .array(let items):
            guard !items.isEmpty else { out += "[]"; return }
            out += "[\n"
            for (offset, item) in items.enumerated() {
                out += pad
                item.render(into: &out, indent: indent + 1)
                out += offset == items.count - 1 ? "\n" : ",\n"
            }
            out += closing + "]"
        case .string(let value): out += Self.quoted(value)
        case .number(let value): out += value
        case .bool(let value): out += value ? "true" : "false"
        case .null: out += "null"
        }
    }

    /// Escapes what JSON requires and nothing more, as `JSON.stringify` does.
    static func quoted(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

extension String {
    /// The same Unicode scalars in the same order: equal as JSON, a shell or a file's
    /// bytes see it. Swift's `==` also counts canonically equivalent spellings as
    /// equal, which no JSON reader does.
    func isExactly(_ other: String) -> Bool {
        utf8.elementsEqual(other.utf8)
    }

    /// Holds `other` as a run of the same Unicode scalars, as a shell or `grep` would
    /// find it. Swift's `contains` matches whole characters, and misses a word with a
    /// combining mark written after it.
    func containsExactly(_ other: String) -> Bool {
        let needle = Array(other.unicodeScalars), hay = Array(unicodeScalars)
        guard !needle.isEmpty else { return true }
        guard hay.count >= needle.count else { return false }
        return (0...(hay.count - needle.count)).contains { start in hay[start..<start + needle.count].elementsEqual(needle) }
    }
}
