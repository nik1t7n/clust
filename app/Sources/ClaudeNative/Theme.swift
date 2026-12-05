import AppKit
import SwiftUI

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }
    var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    var icon: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light: return "sun.max"
        case .dark: return "moon"
        }
    }
}

/// Semantic colours used by the views. Every value comes from the generated
/// `DT` tokens (tools/re -> design/tokens.json -> Generated/DesignTokens.swift),
/// i.e. Claude.app's own CSS variables for the default (unthemed) v2 palette, so a
/// Claude.app update is a regeneration, not a hunt for hex literals.
enum ClaudeTheme {
    // Brand (spinners, mascot, brand marks) - clay
    static let accentNS = DT.C.cdsClayNS
    static let accentPressedNS = DT.C.cdsFillBrandNS
    static let accent = Color(nsColor: accentNS)
    static let accentPressed = Color(nsColor: accentPressedNS)

    // Accent of the owner's Claude.app theme. The bundle's cds-fill-accent is blue, but every accent
    // surface in the owner's screenshots (usage ring arc, Remote Control and settings switches,
    // the permission-picker check) measures (157,109,35) = #9D6D23, and the model-picker check and
    // the "Bypass permissions" label (213,147,51) = #D59333: the theme remaps the accent role to
    // amber, the same way for every consumer, so one pair of tokens serves them all.
    static let themeAccentFillNS = NSColor(srgbRed: 157 / 255, green: 109 / 255, blue: 35 / 255, alpha: 1)
    static let themeAccentFill = Color(nsColor: themeAccentFillNS)
    static let themeAccentText = Color(nsColor: NSColor(srgbRed: 213 / 255, green: 147 / 255, blue: 51 / 255, alpha: 1))

    // Interactive accent (focus rings, links, menu checkmarks) - blue
    static let interactive = DT.C.cdsFillAccent
    static let planAccentNS = DT.C.cdsTextProNS
    static let planAccent = Color(nsColor: planAccentNS)

    // Surfaces
    static let bg000NS = DT.C.cdsSurfacePopoverNS     // composer, menus, popovers, cards
    static let bgSurface = Color(nsColor: bg000NS)
    static let bg100NS = DT.C.cdsSurface1NS           // transcript canvas
    static let bgCanvas = Color(nsColor: bg100NS)
    static let bg200NS = DT.C.cdsSurfaceSidebarNS     // sidebar
    static let bgSidebar = Color(nsColor: bg200NS)
    static let bgPanelNS = DT.C.cdsSurfacePanelNS     // right panels, drawer
    static let bgPanel = Color(nsColor: bgPanelNS)
    static let bg300NS = DT.C.cdsFillGhostHoverNS     // hover fill (translucent)
    static let bgHover = Color(nsColor: bg300NS)
    static let bgSelected = DT.C.cdsFillGhostSelected
    static let bgUserBubbleNS = DT.C.cdsBgUserMessageNS
    static let bgUserBubble = Color(nsColor: bgUserBubbleNS)
    static let bgCodeNS = DT.C.cdsFillCardNS
    static let bgCode = Color(nsColor: bgCodeNS)
    static let bgCodeHeaderNS = DT.C.cdsFillCardHoverNS

    // Lines
    static let borderSubtleNS = DT.C.cdsBorderLineMutedNS
    static let borderSubtle = Color(nsColor: borderSubtleNS)
    static let borderMediumNS = DT.C.cdsBorderStrongNS
    static let borderMedium = Color(nsColor: borderMediumNS)

    // Text
    static let textPrimaryNS = DT.C.cdsTextPrimaryNS
    static let textPrimary = Color(nsColor: textPrimaryNS)
    static let textBodyNS = DT.C.cdsTextPrimaryNS
    static let textBody = Color(nsColor: textBodyNS)
    static let textSecondaryNS = DT.C.cdsTextSecondaryNS
    static let textSecondary = Color(nsColor: textSecondaryNS)
    static let textMutedNS = DT.C.cdsTextMutedNS
    static let textMuted = Color(nsColor: textMutedNS)

    // Semantic
    static let successNS = DT.C.cdsTextSuccessNS
    static let success = Color(nsColor: successNS)
    static let dangerNS = DT.C.cdsTextDangerNS
    static let danger = Color(nsColor: dangerNS)
    static let warning = DT.C.cdsTextWarning
    static let diffAddBgNS = DT.C.cdsBgGitAddedNS
    static let diffDelBgNS = DT.C.cdsBgGitRemovedNS
}

// MARK: - Typography
//
// Claude.app's type scale (`--cds-font-size-*` / `--cds-leading-*`, CSS px). Views pick
// a role, never a point size, so the whole scale follows the extracted tokens and the
// UI zoom. Weights are CSS numbers (400 regular, 435 control, 500 medium, 520 header,
// 580 semibold, 600 bold) mapped onto the variable system / Anthropic fonts.

enum ClaudeType: CaseIterable {
    case micro, caption, footnote, code, body, heading, prose, title, pageTitle, display

    var size: CGFloat {
        switch self {
        case .micro: return DT.L.cdsFontSizeCaption * 0.885   // badges/counters (Tailwind text-[10px])
        case .caption: return DT.L.cdsFontSizeCaption
        case .footnote: return DT.L.cdsFontSizeFootnote
        case .code: return DT.L.cdsFontSizeCode
        case .body: return DT.L.cdsFontSizeBody
        case .heading: return DT.L.cdsFontSizeHeading
        case .prose: return DT.L.cdsFontSizeProse
        case .title: return DT.L.cdsFontSizeTitle
        case .pageTitle: return DT.L.cdsFontSizePageTitle
        case .display: return DT.L.cdsFontSizeDisplay
        }
    }

    var lineHeight: CGFloat {
        switch self {
        case .micro, .caption: return DT.L.cdsLeadingCaption
        case .footnote: return DT.L.cdsLeadingFootnote
        case .code: return DT.L.cdsLeadingCode
        case .body: return DT.L.cdsLeadingBody
        case .heading: return DT.L.cdsLeadingHeading
        case .prose: return DT.L.cdsLeadingProse
        case .title: return DT.L.cdsLeadingTitle
        case .pageTitle: return DT.L.cdsLeadingPageTitle
        case .display: return DT.L.cdsLeadingDisplay
        }
    }

    /// Extra spacing between lines to reach the CSS line-height. It is the CSS line-height minus
    /// the font's real natural line (ascender + descender + leading); the old `size * 1.2`
    /// guess is wrong for SF and Anthropic Sans (about 1.19 and 1.32), which made every
    /// role up to 10 percent too tight or too loose. Code uses the mono face.
    var lineSpacing: CGFloat {
        let f = ClaudeFonts.nsFont(size: size, cssWeight: 400, mono: self == .code)
        return max(0, lineHeight - (f.ascender - f.descender + f.leading))
    }

    var defaultWeight: CGFloat {
        switch self {
        case .heading: return CGFloat(DT.N.cdsFontWeightHeader)
        default: return CGFloat(DT.N.cdsFontWeightBody)
        }
    }

    /// Nearest role for a legacy literal point size (used by the one-off migration).
    static func nearest(_ pt: CGFloat) -> ClaudeType {
        switch pt {
        case ..<10.5: return .micro
        case ..<11.6: return .caption
        case ..<12.8: return .footnote
        case ..<13.9: return .body
        case ..<14.6: return .heading
        case ..<17: return .prose
        case ..<21.5: return .title
        case ..<24.5: return .pageTitle
        default: return .display
        }
    }
}

enum InterfaceFont: String, CaseIterable, Identifiable {
    case system, anthropic
    var id: String { rawValue }
    var label: String { self == .system ? "System" : "Anthropic Sans" }

    static var current: InterfaceFont {
        InterfaceFont(rawValue: Prefs.store.string(forKey: "interfaceFont") ?? "") ?? .system
    }
}

enum ClaudeFonts {
    /// Registers fonts converted by tools/re/extract_fonts.py (~/.claude-native/fonts).
    /// Missing fonts are fine: the system font is used instead.
    static func registerBundledFonts() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude-native/fonts")
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "ttf" {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    private static let anthropicSansPS = "AnthropicInterfaceBeta26303Roman-Regular"
    private static let anthropicMonoPS = "AnthropicMonoWebWeb-Regular"

    /// CSS weight (100...900) -> NSFont.Weight for the system font.
    static func systemWeight(_ css: CGFloat) -> NSFont.Weight {
        let stops: [(CGFloat, CGFloat)] = [(100, -0.8), (200, -0.6), (300, -0.4), (400, 0), (500, 0.23), (600, 0.3), (700, 0.4), (800, 0.56), (900, 0.62)]
        let c = min(900, max(100, css))
        for i in 0..<(stops.count - 1) where c <= stops[i + 1].0 {
            let (a, wa) = stops[i], (b, wb) = stops[i + 1]
            return NSFont.Weight(rawValue: wa + (wb - wa) * (c - a) / (b - a))
        }
        return .black
    }

    static func nsFont(size: CGFloat, cssWeight: CGFloat, mono: Bool = false) -> NSFont {
        if mono {
            if InterfaceFont.current == .anthropic, let f = variable(anthropicMonoPS, size: size, weight: cssWeight) { return f }
            return NSFont.monospacedSystemFont(ofSize: size, weight: systemWeight(cssWeight))
        }
        if InterfaceFont.current == .anthropic, let f = variable(anthropicSansPS, size: size, weight: cssWeight) { return f }
        return NSFont.systemFont(ofSize: size, weight: systemWeight(cssWeight))
    }

    private static func variable(_ ps: String, size: CGFloat, weight: CGFloat) -> NSFont? {
        guard let base = NSFont(name: ps, size: size) else { return nil }
        let wght = 0x77676874 // 'wght'
        let desc = base.fontDescriptor.addingAttributes([
            NSFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String): [wght: weight]
        ])
        return NSFont(descriptor: desc, size: size)
    }
}

extension Font.Weight {
    /// CSS weight of a SwiftUI weight, so legacy `.medium` etc. keep their meaning.
    var cssWeight: CGFloat {
        switch self {
        case .ultraLight: return 200
        case .thin: return 250
        case .light: return 300
        case .regular: return 400
        case .medium: return 500
        case .semibold: return 580
        case .bold: return 600
        case .heavy: return 800
        case .black: return 900
        default: return 400
        }
    }
}

extension Font {
    /// Claude type role. `weight` overrides the role's CSS weight; `mono` uses the code font.
    static func claude(_ role: ClaudeType, weight: Font.Weight? = nil, mono: Bool = false) -> Font {
        let css = weight?.cssWeight ?? (mono ? 400 : role.defaultWeight)
        return Font(ClaudeFonts.nsFont(size: role.size, cssWeight: css, mono: mono))
    }

    /// Exact CSS weight (e.g. 435 for controls).
    static func claude(_ role: ClaudeType, css: CGFloat, mono: Bool = false) -> Font {
        Font(ClaudeFonts.nsFont(size: role.size, cssWeight: css, mono: mono))
    }
}

extension NSAppearance {
    var isDark: Bool {
        bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }
}
