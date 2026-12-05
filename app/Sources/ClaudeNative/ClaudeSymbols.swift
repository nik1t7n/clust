import SwiftUI

/// Icons in the views still drawn with SwiftUI, named the way they were (SF Symbol names), drawn
/// with Claude.app's own glyphs.
///
/// Why (2026-12-05): the owner saw icons that did not match Claude.app. Claude.app draws every icon
/// with its Anthropicons font (`ClaudeIcon`); the SwiftUI views kept ~55 SF Symbols, whose shapes and
/// strokes differ. Those views pass icon names around as strings (tool lists, menu rows, chips), so
/// one translation here turns every such name into the Claude glyph for the same meaning, instead of
/// retyping each call site. AppKit views use `CIcon(glyph:)` directly and have no SF path at all.
/// uilint refuses `Image(systemName:)` outside the font-missing fallback, and a name missing from
/// this table is logged once and drawn as a placeholder, so a new one shows up at once.
extension CI {
    init?(sfSymbol name: String) {
        guard let g = Self.bySymbol[name] else { return nil }
        self = g
    }

    private static let bySymbol: [String: CI] = [
        "xmark": .x, "plus": .add, "plus.circle": .addCircle, "plus.circle.fill": .addCircle,
        "checkmark": .check, "checkmark.circle": .checkCircle, "checkmark.circle.fill": .checkCircleFilled,
        "circle": .circle,
        "chevron.down": .caretDown, "chevron.up": .caretUp, "chevron.left": .caretLeft, "chevron.right": .caretRight,
        "arrow.down": .arrowDown, "arrow.up": .arrowUp, "arrow.up.right": .arrowUpRight,
        "arrow.up.right.square": .arrowOutSquare, "arrow.clockwise": .arrowClockwise,
        "arrow.counterclockwise": .arrowCounterClockwise, "arrow.triangle.branch": .gitBranch,
        "magnifyingglass": .search, "text.magnifyingglass": .search,
        "folder": .folder, "folder.badge.plus": .folderPlus, "folder.badge.gearshape": .folder,
        "doc.text": .file, "doc.plaintext": .file, "doc.richtext": .file, "doc.on.doc": .copy,
        "chevron.left.forwardslash.chevron.right": .code, "terminal": .commandLine,
        "plus.forwardslash.minus": .changesPlusMinus, "square.grid.2x2": .grid, "diamond": .tasks, "globe": .globe,
        "sidebar.left": .sidebar, "sidebar.right": .sidebarRight,
        "rectangle.compress.vertical": .collapse, "rectangle.expand.vertical": .expand,
        "laptopcomputer": .laptop, "display": .computer, "desktopcomputer": .computer, "cpu": .token,
        "shield.lefthalf.filled": .lockShield, "questionmark.circle": .help,
        "exclamationmark.triangle": .warning, "exclamationmark.triangle.fill": .warningFilled,
        "point.3.connected.trianglepath.dotted": .mcp, "brain": .extendedThinking,
        "person": .user, "sparkle": .lightbulb, "wrench.and.screwdriver": .wrench,
        "paintpalette": .palette, "circle.lefthalf.filled": .computer, "sun.max": .sun, "moon": .moon,
        "moon.zzz": .moonStars, "archivebox": .archive, "bubble.left": .chat,
        "bubble.left.and.text.bubble.right": .chats, "gearshape": .settings, "keyboard": .keyboard,
        "square.and.pencil": .create, "chart.bar.xaxis": .chart, "rectangle.stack": .slides,
        "tablecells": .table, "trash": .trash, "pencil": .edit, "pin": .pin, "clock": .clock,
        "mic": .microphone, "paperclip": .attachment, "ellipsis": .dotsHorizontal, "list.bullet": .listBullet,
        "square.and.arrow.up": .share, "stop.fill": .stopFilled, "arrow.up.circle": .arrowUpCircle,
    ]
}

/// A Claude glyph named by its old SF Symbol name, `px` CSS px square, tinted by the foreground style.
struct ClaudeSymbol: View {
    let name: String
    var px: CGFloat = 16  // CSS px, zoomed in ClaudeIcon // zoom:raw

    init(_ name: String, px: CGFloat = 16) {
        self.name = name
        self.px = px
    }

    var body: some View {
        if let g = CI(sfSymbol: name) {
            ClaudeIcon(glyph: g, px: px, fallback: name)
        } else {
            ClaudeIcon(glyph: .placeholder, px: px, fallback: name)
                .onAppear { ClaudeSymbolMisses.note(name) }
        }
    }
}

@MainActor
enum ClaudeSymbolMisses {
    private static var seen = Set<String>()
    static func note(_ name: String) {
        guard seen.insert(name).inserted else { return }
        NSLog("ClaudeSymbol: no Claude glyph for SF Symbol %@ (add it to CI.bySymbol)", name)
    }
}
