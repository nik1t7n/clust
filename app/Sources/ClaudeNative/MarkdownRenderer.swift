import AppKit
import Foundation

enum MarkdownSegment: Equatable {
    case prose(String)
    case mathProse(String)
    case codeBlock(language: String, code: String)
    case mermaid(String)
    case table(headers: [String], rows: [[String]])
}

/// Editorial Claude Code Desktop CoreText renderer + GFM Table + Fenced Code splitter.
@MainActor
enum MarkdownRenderer {
    // Prose follows --cds-font-size-prose / --cds-font-size-code; headings keep the
    // prose ratios Claude.app's .prose styles use.
    static var proseSize: CGFloat { ClaudeType.prose.size }
    static var bodyFont: NSFont { ClaudeFonts.nsFont(size: proseSize, cssWeight: 400) }
    static var boldFont: NSFont { ClaudeFonts.nsFont(size: proseSize, cssWeight: 600) }
    static var italicFont: NSFont { NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask) }
    static var codeFont: NSFont { ClaudeFonts.nsFont(size: ClaudeType.code.size, cssWeight: 400, mono: true) }
    static var inlineCodeFont: NSFont { ClaudeFonts.nsFont(size: proseSize * 0.875, cssWeight: 400, mono: true) }
    static var h1Font: NSFont { ClaudeFonts.nsFont(size: proseSize * 1.4, cssWeight: 600) }
    static var h2Font: NSFont { ClaudeFonts.nsFont(size: proseSize * 1.2, cssWeight: 600) }
    static var h3Font: NSFont { ClaudeFonts.nsFont(size: proseSize * 1.0667, cssWeight: 580) }

    /// Split markdown into alternating prose, GFM tables, and fenced code blocks.
    ///
    /// A pure function of the text, and the feed's row builder calls it for every message on every
    /// rebuild (once per streamed token): measured 2026-12-03 as 70 % of a streaming tick in a
    /// 300-message chat. Answers are remembered by text and the table is bounded; the streaming
    /// block passes `remember: false`, because each of its partial texts is asked for once.
    static func splitSegments(_ text: String, remember: Bool = true) -> [MarkdownSegment] {
        if let hit = segmentMemo[text] { return hit }
        let out = splitSegmentsUncached(text)
        guard remember else { return out }
        if segmentMemoBytes > 12_000_000 { segmentMemo.removeAll(keepingCapacity: true); segmentMemoBytes = 0 }
        segmentMemo[text] = out
        segmentMemoBytes += text.utf8.count
        return out
    }
    private static var segmentMemo: [String: [MarkdownSegment]] = [:]
    private static var segmentMemoBytes = 0

    private static func splitSegmentsUncached(_ text: String) -> [MarkdownSegment] {
        var segments: [MarkdownSegment] = []
        // HTML comments are invisible in markdown: removed everywhere, not only whole-line ones.
        let lines = HTMLComments.strip(text).components(separatedBy: "\n")
        var proseLines: [String] = []
        var codeLines: [String] = []
        var inFence = false
        var fenceLang = ""
        var i = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if containsLatexMath(joined) {
                    segments.append(.mathProse(joined))
                } else {
                    segments.append(.prose(joined))
                }
            }
            proseLines.removeAll(keepingCapacity: true)
        }

        func flushCode() {
            let body = codeLines.joined(separator: "\n")
            if fenceLang.lowercased() == "mermaid" {
                segments.append(.mermaid(body))
            } else {
                segments.append(.codeBlock(language: fenceLang, code: body))
            }
            codeLines.removeAll(keepingCapacity: true)
            fenceLang = ""
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if inFence {
                    flushCode()
                    inFence = false
                } else {
                    flushProse()
                    inFence = true
                    fenceLang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                }
                i += 1
                continue
            }

            if inFence {
                codeLines.append(line)
                i += 1
                continue
            }

            // Detect GFM table: header row containing `|` followed by separator row like `| --- | --- |`
            if i + 1 < lines.count,
               isTableRow(trimmed),
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                flushProse()
                let headers = parseTableCells(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if isTableRow(t) && !isTableSeparator(t) {
                        var cells = parseTableCells(t)
                        while cells.count < headers.count { cells.append("") }
                        if cells.count > headers.count { cells = Array(cells.prefix(headers.count)) }
                        rows.append(cells)
                        i += 1
                    } else {
                        break
                    }
                }
                if !headers.isEmpty {
                    segments.append(.table(headers: headers, rows: rows))
                }
                continue
            }

            proseLines.append(line)
            i += 1
        }

        if inFence {
            flushCode()
        } else {
            flushProse()
        }

        return segments
    }

    /// Detect real LaTeX math ($$...$$, \[...\], \(...\), \frac, \begin{...}, or inline $expr$ with math operators)
    /// while avoiding false positives on ordinary prices like "$100" or shell variables like "$HOME".
    private static let inlineMathRegex = try? NSRegularExpression(pattern: #"(?<!\\)\$([^\$\n]{2,140}?)(?<!\\)\$"#)

    static func containsLatexMath(_ text: String) -> Bool {
        if text.contains("$$") || text.contains("\\[") || text.contains("\\(")
            || text.contains("\\frac{") || text.contains("\\begin{") || text.contains("\\sqrt") {
            return true
        }
        // Check inline $...$ containing LaTeX backslash command or math operators (=, ^, _, \lambda, etc.)
        if let regex = Self.inlineMathRegex {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let inner = ns.substring(with: m.range(at: 1))
                // Skip pure currency / numbers like "$100"
                if inner.hasPrefix(" ") || inner.hasSuffix(" ") { continue }
                if inner.contains("\\") || inner.contains("^") || inner.contains("_")
                    || inner.contains("=") || inner.contains("≤") || inner.contains("≥")
                    || inner.contains("λ") || inner.contains("±") {
                    return true
                }
            }
        }
        return false
    }

    private static func isTableRow(_ line: String) -> Bool {
        guard line.contains("|") else { return false }
        let cells = parseTableCells(line)
        return cells.count >= 2
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        guard line.contains("|") && line.contains("-") else { return false }
        let stripped = line.replacingOccurrences(of: "|", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
        return stripped.isEmpty
    }

    private static func parseTableCells(_ line: String) -> [String] {
        var s = line
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    static func diffStats(oldString: String, newString: String) -> (added: Int, removed: Int) {
        let removed = oldString.isEmpty ? 0 : oldString.components(separatedBy: "\n").count
        let added = newString.isEmpty ? 0 : newString.components(separatedBy: "\n").count
        return (added, removed)
    }

    static func renderEditDiff(oldString: String, newString: String, isDark: Bool) -> NSAttributedString {
        let out = NSMutableAttributedString()
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = ClaudeType.code.lineHeight
        para.maximumLineHeight = ClaudeType.code.lineHeight

        let textColor = DT.C.cdsTextPrimaryNS
        let delBg = DT.C.cdsBgGitRemovedNS
        let addBg = DT.C.cdsBgGitAddedNS
        let delPrefix = DT.C.cdsTextGitRemovedNS
        let addPrefix = DT.C.cdsTextGitAddedNS

        let oldLines = oldString.components(separatedBy: "\n")
        for (i, line) in oldLines.enumerated() {
            let nl = (i < oldLines.count - 1 || !newString.isEmpty) ? "\n" : ""
            out.append(NSAttributedString(string: " - ", attributes: [
                .font: codeFont, .foregroundColor: delPrefix, .backgroundColor: delBg, .paragraphStyle: para
            ]))
            out.append(NSAttributedString(string: line + nl, attributes: [
                .font: codeFont, .foregroundColor: textColor, .backgroundColor: delBg, .paragraphStyle: para
            ]))
        }

        let newLines = newString.components(separatedBy: "\n")
        for (i, line) in newLines.enumerated() {
            let nl = i < newLines.count - 1 ? "\n" : ""
            out.append(NSAttributedString(string: " + ", attributes: [
                .font: codeFont, .foregroundColor: addPrefix, .backgroundColor: addBg, .paragraphStyle: para
            ]))
            out.append(NSAttributedString(string: line + nl, attributes: [
                .font: codeFont, .foregroundColor: textColor, .backgroundColor: addBg, .paragraphStyle: para
            ]))
        }

        return out
    }
}
