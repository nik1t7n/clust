import AppKit
import Foundation

/// Claude.app's code theme: the shiki `pierre-dark` / `pierre-light` themes bundled in ion
/// (assets/v1/c15c77ef9 and cb4f243f3), one colour per scope family: keyword, string,
/// constant.numeric, comment, entity.name.type, entity.name.function, editor.foreground.
enum PierreCode {
    private static func hex(_ v: UInt32) -> NSColor {
        // Shiki pierre-dark / pierre-light theme extracted from Claude.app ion/assets/v1/{c15c77ef9,cb4f243f3}.
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255, // color:raw
                blue: CGFloat(v & 0xff) / 255, alpha: 1)
    }
    static func base(_ d: Bool) -> NSColor { hex(d ? 0xfafafa : 0x0a0a0a) }
    static func keyword(_ d: Bool) -> NSColor { hex(d ? 0xff678d : 0xd32a61) }
    static func string(_ d: Bool) -> NSColor { hex(d ? 0x5ecc71 : 0x199f43) }
    static func number(_ d: Bool) -> NSColor { hex(d ? 0x68cdf2 : 0x1ca1c7) }
    static func comment(_ d: Bool) -> NSColor { hex(0x737373) }
    static func type(_ d: Bool) -> NSColor { hex(d ? 0xd568ea : 0xa631be) }
    static func function(_ d: Bool) -> NSColor { hex(d ? 0x9d6afb : 0x693acf) }
}

/// Lightweight, fast regex syntax highlighter using `PierreCode`.
@MainActor
enum SyntaxHighlighter {
    static func highlight(code: String, language: String, isDark: Bool, font: NSFont) -> NSAttributedString {
        let baseColor = PierreCode.base(isDark)
        let keywordColor = PierreCode.keyword(isDark)
        let stringColor = PierreCode.string(isDark)
        let numberColor = PierreCode.number(isDark)
        let commentColor = PierreCode.comment(isDark)
        let typeColor = PierreCode.type(isDark)
        let funcColor = PierreCode.function(isDark)

        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3.0
        para.tabStops = []
        para.defaultTabInterval = 24

        let out = NSMutableAttributedString(
            string: code,
            attributes: [
                .font: font,
                .foregroundColor: baseColor,
                .paragraphStyle: para
            ]
        )

        let nsCode = code as NSString
        let fullRange = NSRange(location: 0, length: nsCode.length)
        // Skip regex highlighting on gigantic blocks to guarantee 120 FPS
        guard nsCode.length <= 24_000 else { return out }

        func apply(_ pattern: String, color: NSColor, options: NSRegularExpression.Options = [], italic: Bool = false) {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: options) else { return }
            for m in rx.matches(in: code, range: fullRange) {
                let r = m.numberOfRanges > 1 && m.range(at: 1).location != NSNotFound ? m.range(at: 1) : m.range
                out.addAttribute(.foregroundColor, value: color, range: r)
                if italic {
                    let ital = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                    out.addAttribute(.font, value: ital, range: r)
                }
            }
        }

        let lang = language.lowercased()

        // Numbers
        apply(#"\b(?:0x[0-9a-fA-F_]+|[0-9][0-9_]*(?:\.[0-9_]+)?)\b"#, color: numberColor)

        // Types (PascalCase identifiers)
        apply(#"\b([A-Z][A-Za-z0-9_]{1,32})\b"#, color: typeColor)

        // Function calls
        apply(#"\b([a-z_][A-Za-z0-9_]*)\s*\("#, color: funcColor)

        // Keywords
        let keywords: String
        switch lang {
        case "json":
            apply(#""([^"\\]|\\.)*"\s*:"#, color: funcColor)
            keywords = #"\b(?:true|false|null)\b"#
        case "bash", "sh", "zsh", "shell":
            keywords = #"\b(?:if|then|else|elif|fi|for|in|do|done|while|case|esac|function|local|export|return|exit|echo|cd|set|unset|true|false)\b"#
        case "python", "py":
            keywords = #"\b(?:def|class|return|if|elif|else|for|while|in|not|and|or|import|from|as|with|try|except|finally|raise|yield|async|await|lambda|pass|break|continue|True|False|None|self)\b"#
        case "rust", "rs":
            keywords = #"\b(?:fn|let|mut|pub|struct|enum|impl|trait|for|in|while|loop|if|else|match|return|use|mod|crate|super|self|Self|where|async|await|move|ref|const|static|type|unsafe|extern|as|true|false)\b"#
        case "swift":
            keywords = #"\b(?:func|let|var|struct|class|enum|protocol|extension|import|return|if|else|guard|switch|case|default|for|in|while|repeat|try|catch|throw|throws|async|await|private|fileprivate|internal|public|static|final|override|init|self|Self|nil|true|false|some|any|weak|mutating|@MainActor|@Published|@State|@Binding|@EnvironmentObject|@Environment)\b"#
        default:
            keywords = #"\b(?:function|const|let|var|return|if|else|for|while|switch|case|break|continue|class|interface|type|enum|import|export|from|default|async|await|try|catch|finally|throw|new|this|super|true|false|null|undefined|fn|pub|struct|impl|def|func|guard)\b"#
        }
        apply(keywords, color: keywordColor)

        // Strings (override keywords inside strings)
        apply(#""(?:\\.|[^"\\\n])*""#, color: stringColor)
        apply(#"'(?:\\.|[^'\\\n])*'"#, color: stringColor)
        apply(#"`(?:\\.|[^`\\])*`"#, color: stringColor)

        // Comments (highest priority)
        if ["python", "py", "bash", "sh", "zsh", "shell", "yaml", "yml", "toml", "ruby", "rb"].contains(lang) {
            apply(#"#[^\n]*"#, color: commentColor, italic: true)
        } else {
            apply(#"//[^\n]*"#, color: commentColor, italic: true)
            apply(#"/\*[\s\S]*?\*/"#, color: commentColor, italic: true)
        }

        return out
    }
}
