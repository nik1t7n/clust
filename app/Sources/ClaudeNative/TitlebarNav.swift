import SwiftUI

/// Title row controls in Claude.app's order and sizes (renderer `df-titlebar`):
/// traffic-light spacer, sidebar toggle, back, forward; with the sidebar open, then search,
/// new session and the Code mode pill on the right. With the sidebar folded, the toggle and
/// arrows move into the main title row (`df-collapsed-chrome`) in the same place, so the
/// controls never jump when the sidebar opens or closes.
///
/// Buttons are CDS ghost icon buttons of size `sm`: a square of `--cds-h-control--sm`, a
/// 20 px Anthropicons glyph (`md`), text-primary ink, disabled ink for unavailable arrows.

/// Leading inset of the first title row control: the window buttons' right edge plus 12 px,
/// measured on Claude.app at 120% (green button edge to toggle edge, 14.4 pt), or the row's
/// own 8 px padding in full screen where macOS hides the buttons.
struct TitleRowLeading: ViewModifier {
    @ObservedObject private var chrome = WindowChrome.shared
    func body(content: Content) -> some View {
        // Full screen: the toggle's left edge sits 15.2 pt from the window edge on the
        // reference (reference/main/chat_default, 120%), i.e. 13 css px.
        content.padding(.leading, chrome.isFullScreen ? 13.z : chrome.spacer + 12.z)
    }
}

struct TitleNavCluster: View {
    @Environment(AppState.self) var state

    var body: some View {
        // Pitch 33.5 pt at 120% on the reference = control 31.6 pt + gap-0.5.
        HStack(spacing: 2.z) {
            Button {
                withAnimation(ClaudeMotion.panel) {
                    state.isPeekingSidebar = false
                    state.showSidebar.toggle()
                }
            } label: {
                ClaudeIcon(glyph: .sidebar, fallback: "sidebar.left")
            }
            .buttonStyle(TitleIconButtonStyle(isActive: !state.showSidebar && state.isPeekingSidebar))
            .claudeOnHover { if !state.showSidebar { state.setHoveringSidebarTrigger($0) } }
            .claudeTooltip(state.showSidebar ? "Hide sidebar" : "Show sidebar", shortcut: "⌘B")
            .accessibilityLabel(state.showSidebar ? "Hide sidebar" : "Show sidebar")

            Button { state.navigateBack() } label: {
                ClaudeIcon(glyph: .caretLeft, fallback: "chevron.left")
            }
            .buttonStyle(TitleIconButtonStyle())
            .disabled(!state.canGoBack)
            .claudeTooltip("Back", shortcut: "⌘[")
            .accessibilityLabel("Back")

            Button { state.navigateForward() } label: {
                ClaudeIcon(glyph: .caretRight, fallback: "chevron.right")
            }
            .buttonStyle(TitleIconButtonStyle())
            .disabled(!state.canGoForward)
            .claudeTooltip("Forward", shortcut: "⌘]")
            .accessibilityLabel("Forward")
        }
    }
}

/// Right side of the sidebar title row: search, new session, Code mode pill, as in the owner's
/// screenshot of the current Claude.app (2026-12-03). reference/sidebar/open (an older capture)
/// shows a Chats/Code switcher instead; the live app wins, and this client has no Chats mode.
struct SidebarTitleActions: View {
    @Environment(AppState.self) var state

    var body: some View {
        HStack(spacing: 2.z) {
            Button { state.showQuickSwitcher = true } label: {
                ClaudeIcon(glyph: .search, fallback: "magnifyingglass")
            }
            .buttonStyle(TitleIconButtonStyle())
            .claudeTooltip("Search", shortcut: "⇧⌘K")
            .accessibilityLabel("Search")

            Button { state.openNewTab() } label: {
                ClaudeIcon(glyph: .create, fallback: "square.and.pencil")
            }
            .buttonStyle(TitleIconButtonStyle())
            .claudeTooltip("New session", shortcut: "⌘N")
            .accessibilityLabel("New session")

            // The Code segment of Claude's mode switcher, selected: this client is Code only.
            ClaudeIcon(glyph: .code, fallback: "chevron.left.forwardslash.chevron.right")
                .foregroundStyle(DT.C.cdsTextPrimary)
                .frame(width: DT.L.cdsHControlSm, height: DT.L.cdsHControlSm)
                .background(
                    RoundedRectangle(cornerRadius: 7.z, style: .continuous)
                        .fill(ClaudeHover.selected)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7.z, style: .continuous)
                        .strokeBorder(ClaudeTheme.borderSubtle, lineWidth: 1)
                )
                .claudeTooltip("Code")
                .accessibilityElement()
                .accessibilityLabel("Code")
                .accessibilityAddTraits(.isSelected)
        }
    }
}

/// CDS ghost icon button, size sm.
struct TitleIconButtonStyle: ButtonStyle {
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        TitleIconBody(configuration: configuration, isActive: isActive)
    }

    private struct TitleIconBody: View {
        let configuration: Configuration
        let isActive: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let side = DT.L.cdsHControlSm
            let shape = RoundedRectangle(cornerRadius: 7.z, style: .continuous)
            configuration.label
                .foregroundStyle(isEnabled ? DT.C.cdsTextPrimary : DT.C.cdsTextButtonDisabled)
                .frame(width: side, height: side)
                .background(shape.fill(fill))
                .contentShape(shape)
                .claudeOnHover { hovering = $0 && isEnabled }
                .animation(ClaudeMotion.fade, value: hovering)
        }

        private var fill: Color {
            if configuration.isPressed { return ClaudeHover.selected }
            if isActive || hovering { return ClaudeHover.buttonFill }
            return .clear
        }
    }
}

extension View {
    func titleRowLeading() -> some View { modifier(TitleRowLeading()) }
}
