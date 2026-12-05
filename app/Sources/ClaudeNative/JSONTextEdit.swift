import Foundation

/// Sets one value in a JSON object text without touching anything else in the file: key order,
/// indentation, other members and a trailing newline stay byte for byte. Claude.app patches the
/// user settings file with a parse, spread and `JSON.stringify(..., null, 2)` round trip; Swift's
/// `JSONSerialization` would reorder the owner's keys, so the edit is done on the text instead.
/// Structure only (strings, braces, brackets), so it holds for any file, not for a known layout.
enum JSONTextEdit {
    /// Returns `text` with the member at `path` set to the raw JSON `literal` (`true`, `false`,
    /// `"x"`, ...), creating missing objects on the way; nil when `text` is not a JSON object or
    /// the result does not parse again.
    static func set(_ text: String, path: [String], literal: String) -> String? {
        guard !path.isEmpty else { return nil }
        let b = Array(text.utf8)
        guard let open = skipSpace(b, 0), b[open] == UInt8(ascii: "{") else { return nil }
        guard let out = setIn(b, objectAt: open, path: path[...], literal: literal, depth: 1) else { return nil }
        guard let result = String(bytes: out, encoding: .utf8),
              let data = result.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return nil }
        return result
    }

    /// A new file holding only the member.
    static func fresh(path: [String], literal: String) -> String {
        newObject(path: path[...], literal: literal, depth: 1) + "\n"
    }

    // MARK: scanner

    private static let ws: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]

    private static func skipSpace(_ b: [UInt8], _ from: Int) -> Int? {
        var i = from
        while i < b.count, ws.contains(b[i]) { i += 1 }
        return i < b.count ? i : nil
    }

    /// Index just after the string that starts at `i` (a quote).
    private static func skipString(_ b: [UInt8], _ i: Int) -> Int? {
        var j = i + 1
        while j < b.count {
            if b[j] == UInt8(ascii: "\\") { j += 2; continue }
            if b[j] == UInt8(ascii: "\"") { return j + 1 }
            j += 1
        }
        return nil
    }

    /// Index just after the value that starts at `i`.
    private static func skipValue(_ b: [UInt8], _ i: Int) -> Int? {
        guard i < b.count else { return nil }
        switch b[i] {
        case UInt8(ascii: "\""): return skipString(b, i)
        case UInt8(ascii: "{"), UInt8(ascii: "["):
            var depth = 0, j = i
            while j < b.count {
                let c = b[j]
                if c == UInt8(ascii: "\"") { guard let e = skipString(b, j) else { return nil }; j = e; continue }
                if c == UInt8(ascii: "{") || c == UInt8(ascii: "[") { depth += 1 }
                if c == UInt8(ascii: "}") || c == UInt8(ascii: "]") { depth -= 1; if depth == 0 { return j + 1 } }
                j += 1
            }
            return nil
        default:
            var j = i
            while j < b.count, !ws.contains(b[j]), b[j] != UInt8(ascii: ","), b[j] != UInt8(ascii: "}"), b[j] != UInt8(ascii: "]") { j += 1 }
            return j
        }
    }

    private struct Member { let key: String; let keyStart: Int; let value: Range<Int> }

    /// The members of the object whose `{` is at `open`, and the index of its `}`.
    private static func members(_ b: [UInt8], objectAt open: Int) -> (list: [Member], close: Int)? {
        var out: [Member] = []
        guard var i = skipSpace(b, open + 1) else { return nil }
        while true {
            if b[i] == UInt8(ascii: "}") { return (out, i) }
            guard b[i] == UInt8(ascii: "\""), let keyEnd = skipString(b, i),
                  let key = String(bytes: b[(i + 1)..<(keyEnd - 1)], encoding: .utf8),
                  let colon = skipSpace(b, keyEnd), b[colon] == UInt8(ascii: ":"),
                  let vStart = skipSpace(b, colon + 1), let vEnd = skipValue(b, vStart) else { return nil }
            out.append(Member(key: unescape(key), keyStart: i, value: vStart..<vEnd))
            guard var next = skipSpace(b, vEnd) else { return nil }
            if b[next] == UInt8(ascii: ",") { guard let n = skipSpace(b, next + 1) else { return nil }; next = n }
            else if b[next] != UInt8(ascii: "}") { return nil }
            i = next
        }
    }

    private static func setIn(_ b: [UInt8], objectAt open: Int, path: ArraySlice<String>, literal: String, depth: Int) -> [UInt8]? {
        guard let (list, close) = members(b, objectAt: open), let key = path.first else { return nil }
        let rest = path.dropFirst()
        if let m = list.first(where: { $0.key == key }) {
            var replacement: [UInt8]
            if rest.isEmpty {
                replacement = Array(literal.utf8)
            } else if b[m.value.lowerBound] == UInt8(ascii: "{") {
                guard let inner = setIn(b, objectAt: m.value.lowerBound, path: rest, literal: literal, depth: depth + 1) else { return nil }
                // `inner` is the whole text again; splice by length difference.
                return inner
            } else {
                replacement = Array(newObject(path: rest, literal: literal, depth: depth + 1).utf8)
            }
            return Array(b[..<m.value.lowerBound]) + replacement + Array(b[m.value.upperBound...])
        }
        // Missing: append a member after the last one (or inside an empty object).
        let indent = list.first.map { memberIndent(b, before: $0) } ?? String(repeating: "  ", count: depth)
        let closeIndent = String(repeating: "  ", count: depth - 1)
        let value = rest.isEmpty ? literal : newObject(path: rest, literal: literal, depth: depth + 1)
        let member = "\"\(escape(key))\": \(value)"
        if let last = list.last {
            let head = Array(b[..<last.value.upperBound])
            let tail = Array(b[last.value.upperBound...])
            return head + Array(",\n\(indent)\(member)".utf8) + tail
        }
        let head = Array(b[...open])
        let tail = Array(b[close...])
        return head + Array("\n\(indent)\(member)\n\(closeIndent)".utf8) + tail
    }

    private static func newObject(path: ArraySlice<String>, literal: String, depth: Int) -> String {
        let pad = String(repeating: "  ", count: depth)
        let close = String(repeating: "  ", count: depth - 1)
        guard let key = path.first else { return literal }
        let inner = path.count == 1 ? literal : newObject(path: path.dropFirst(), literal: literal, depth: depth + 1)
        return "{\n\(pad)\"\(escape(key))\": \(inner)\n\(close)}"
    }

    /// The whitespace between the last line break and the first member's key.
    private static func memberIndent(_ b: [UInt8], before m: Member) -> String {
        var s = m.keyStart
        var indent: [UInt8] = []
        while s > 0, b[s - 1] == 0x20 || b[s - 1] == 0x09 { s -= 1; indent.insert(b[s], at: 0) }
        return s > 0 && b[s - 1] == 0x0A ? String(decoding: indent, as: UTF8.self) : "  "
    }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }
}
