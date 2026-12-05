import Foundation

/// HTML comments are invisible in every markdown pipeline Claude.app has (the prose renderer
/// drops them, `<!-- attach -->` / `<!-- reply -->` are protocol markers it parses out of the
/// user's text first). The clone had a per-line gate in two places that only caught a comment
/// alone on its line. This is the one general rule: remove every comment span, one-line or
/// multi-line, anywhere in a text, except inside fenced code and inline code where the
/// characters are the user's own.
enum HTMLComments {
    static func strip(_ text: String) -> String {
        guard text.contains("<!--") else { return text }
        var out: [String] = []
        var inFence = false
        var inComment = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inComment, trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                out.append(line)
                continue
            }
            if inFence {
                out.append(line)
                continue
            }
            var rest = Substring(line)
            var kept = ""
            var touched = inComment
            while !rest.isEmpty {
                if inComment {
                    if let end = rest.range(of: "-->") {
                        rest = rest[end.upperBound...]
                        inComment = false
                    } else {
                        rest = ""
                    }
                } else if rest.first == "`" {
                    // Inline code: copy through the closing backtick untouched.
                    let after = rest.dropFirst()
                    if let close = after.firstIndex(of: "`") {
                        kept += rest[..<after.index(after: close)]
                        rest = after[after.index(after: close)...]
                    } else {
                        kept += rest
                        rest = ""
                    }
                } else if rest.hasPrefix("<!--") {
                    rest = rest.dropFirst(4)
                    inComment = true
                    touched = true
                } else {
                    kept.append(rest.removeFirst())
                }
            }
            // A line that held only a comment leaves no blank line behind.
            if touched, kept.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            out.append(kept)
        }
        return out.joined(separator: "\n")
    }
}

/// A user message as Claude.app reads it (bundle `c4d199b75` `et`, `K`, `L`): the composer
/// sends quoted selections as `<!-- reply N -->` / `<!-- reply -->` followed by `> ` lines and
/// the user's own comment, and attached context as `<!-- attach: label | tab:id -->` plus `> `
/// lines. The bubble shows the quotes as quotes, attachments as chips and the rest as text;
/// the markers themselves never reach the screen. Any other comment is dropped by
/// `HTMLComments`.
struct UserPrompt: Equatable {
    struct Part: Equatable {
        enum Kind { case text, quote }
        let kind: Kind
        let text: String
    }

    struct Attachment: Equatable {
        let label: String?
        let text: String
    }

    var parts: [Part]
    var attachments: [Attachment]

    /// The words as the user wrote them, for Copy.
    var plainText: String {
        parts.filter { $0.kind == .text }.map(\.text).joined(separator: "\n\n")
    }

    var isEmpty: Bool { parts.isEmpty && attachments.isEmpty }

    private static let attachMarker = try! NSRegularExpression(
        pattern: #"^<!-- attach(?:: ([^|\n\r]*?))?(?: \| tab:\S+)? -->\n((?:>(?: .*|)(?:\n|$))+)\n*"#,
        options: [.anchorsMatchLines]
    )
    private static let replyMarker = try! NSRegularExpression(
        pattern: #"^<!-- reply(?: [1-9][0-9]?)? -->\n"#,
        options: [.anchorsMatchLines]
    )

    static func parse(_ raw: String) -> UserPrompt {
        var text = raw
        var attachments: [Attachment] = []

        if text.contains("<!-- attach") {
            let ns = text as NSString
            var cut: [NSRange] = []
            for m in attachMarker.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let label = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces) : nil
                attachments.append(Attachment(label: (label?.isEmpty ?? true) ? nil : label, text: unquote(ns.substring(with: m.range(at: 2)))))
                cut.append(m.range)
            }
            for r in cut.reversed() { text = (text as NSString).replacingCharacters(in: r, with: "") }
        }

        var parts: [Part] = []
        if text.contains("<!-- reply") {
            let ns = text as NSString
            let marks = replyMarker.matches(in: text, range: NSRange(location: 0, length: ns.length))
            if !marks.isEmpty {
                parts += textParts(ns.substring(to: marks[0].range.location))
                for (i, m) in marks.enumerated() {
                    let start = m.range.location + m.range.length
                    let end = i + 1 < marks.count ? marks[i + 1].range.location : ns.length
                    var quote: [String] = []
                    var body: [String] = []
                    var inQuote = true
                    for line in ns.substring(with: NSRange(location: start, length: end - start)).components(separatedBy: "\n") {
                        if inQuote, line.hasPrefix(">") {
                            quote.append(line.hasPrefix("> ") ? String(line.dropFirst(2)) : String(line.dropFirst()))
                        } else {
                            inQuote = false
                            body.append(line)
                        }
                    }
                    let q = quote.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !q.isEmpty { parts.append(Part(kind: .quote, text: q)) }
                    parts += textParts(body.joined(separator: "\n"))
                }
                return UserPrompt(parts: parts, attachments: attachments)
            }
        }
        return UserPrompt(parts: textParts(text), attachments: attachments)
    }

    private static func textParts(_ s: String) -> [Part] {
        let t = HTMLComments.strip(s).trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? [] : [Part(kind: .text, text: t)]
    }

    private static func unquote(_ block: String) -> String {
        block.components(separatedBy: "\n")
            .map { $0.hasPrefix("> ") ? String($0.dropFirst(2)) : ($0.hasPrefix(">") ? String($0.dropFirst()) : $0) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
