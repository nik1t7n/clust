import SwiftUI

/// Fixed-max-height box with an inner scroll, the way Claude.app clamps text blocks.
///
/// Claude.app (bundle 18.21953.0, `cb6930dae` component `Z`): the box is a `div` with
/// `max-h-[400px] overflow-y-auto` (default clamp), command previews use
/// `max-h-[calc(var(--cds-leading-code)*10.5)]`. Where the text may be long it also gets
/// `scroll-fade-y scroll-fade-size-3`: a vertical mask whose top fade grows with the scroll
/// offset (0 at the top) and whose bottom fade shrinks to 0 at the end, 12 px tall, eased
/// over 8 stops. The box is only as tall as its content until the clamp is reached.
/// While a block streams, the box stays pinned to its end until the user scrolls away.
///
/// One component for thinking text, command, command output and tool input. Do not clamp
/// at call sites with ad-hoc ScrollViews.
struct ClaudeClampedScroll<Content: View>: View {
    var maxHeight: CGFloat = ClaudeClamp.output
    var fades: Bool = true
    var stickToBottom: Bool = false
    @ViewBuilder var content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var remaining: CGFloat = 0

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(stickToBottom ? .bottom : .top)
        .defaultScrollAnchor(stickToBottom ? .bottom : nil, for: .sizeChanges)
        .onScrollGeometryChange(for: ScrollEdges.self) { geo in
            ScrollEdges(
                top: max(0, geo.contentOffset.y),
                bottom: max(0, geo.contentSize.height - geo.containerSize.height - geo.contentOffset.y)
            )
        } action: { _, edges in
            offset = edges.top
            remaining = edges.bottom
        }
        // Its content's height, up to the clamp. `.frame(maxHeight:)` alone let the scroll view
        // take the whole clamp (2026-12-04: a two-line command opened with ten lines of empty
        // space under it); a scroll view has no height of its own to fall back to.
        .modifier(ClampToContent(maxHeight: maxHeight))
        .mask(fades ? AnyView(fadeMask) : AnyView(Rectangle()))
    }

    private var fadeMask: some View {
        let size = ClaudeClamp.fadeSize
        return VStack(spacing: 0) {
            ClaudeClamp.ramp(reversed: false).frame(height: min(offset, size))
            Rectangle()
            ClaudeClamp.ramp(reversed: true).frame(height: min(remaining, size))
        }
    }
}

private struct ScrollEdges: Equatable {
    var top: CGFloat
    var bottom: CGFloat
}

enum ClaudeClamp {
    /// `max-h-[400px]`, the default clamp of tool output.
    static var output: CGFloat { 400.z }
    /// `max-h-[calc(var(--cds-leading-code)*10.5)]`, command and hook text.
    static var command: CGFloat { DT.L.cdsLeadingCode * 10.5 }
    /// `max-h-40`, tool call input.
    static var input: CGFloat { 160.z }
    /// `scroll-fade-size-3` = spacing * 3.
    static var fadeSize: CGFloat { 12.z }

    /// Eased fade, the 8 stops of `.scroll-fade-y` (alpha 0, .05, .15, .30, .50, .70, .85, 1).
    static func ramp(reversed: Bool) -> some View {
        let stops: [Gradient.Stop] = [
            .init(color: .black.opacity(0.00), location: 0.00),
            .init(color: .black.opacity(0.05), location: 0.15),
            .init(color: .black.opacity(0.15), location: 0.30),
            .init(color: .black.opacity(0.30), location: 0.45),
            .init(color: .black.opacity(0.50), location: 0.60),
            .init(color: .black.opacity(0.70), location: 0.75),
            .init(color: .black.opacity(0.85), location: 0.87),
            .init(color: .black.opacity(1.00), location: 1.00),
        ]
        return LinearGradient(
            gradient: Gradient(stops: stops),
            startPoint: reversed ? .bottom : .top,
            endPoint: reversed ? .top : .bottom
        )
    }
}

/// Sizes a scroll view to the ideal height of its content at the offered width, at most `maxHeight`.
private struct ClampToContent: ViewModifier {
    let maxHeight: CGFloat
    func body(content: Content) -> some View { ClampLayout(maxHeight: maxHeight) { content } }
}

private struct ClampLayout: Layout {
    let maxHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let v = subviews.first else { return .zero }
        let ideal = v.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? ideal.width, height: min(ideal.height, maxHeight))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
