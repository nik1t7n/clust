import AppKit
import SwiftUI

/// Toasts, the dialog shell and the one overlay host for lane A features (rewind dialog, side chat).
/// Claude.app: toast = bottom-centre card on the popover surface; dialog = `rounded-dialog` (16) on
/// surface-3 with `bg-backdrop` behind it (docs/re/01 section 6, docs/re/08).

@MainActor
final class ToastCenter: ObservableObject {
    static let shared = ToastCenter()
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
    }
    @Published private(set) var toasts: [Toast] = []

    func show(_ text: String, error: Bool = false, seconds: Double = 5) {
        let t = Toast(text: text, isError: error)
        toasts.append(t)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.toasts.removeAll { $0.id == t.id }
        }
    }
}

struct ToastStack: View {
    @ObservedObject var center = ToastCenter.shared

    var body: some View {
        VStack(spacing: 8.z) {
            ForEach(center.toasts) { t in
                Text(t.text)
                    .font(.claude(.body))
                    .foregroundStyle(t.isError ? DT.C.cdsTextDanger : DT.C.cdsTextPrimary)
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 14.z)
                    .padding(.vertical, 10.z)
                    .frame(maxWidth: 480.z, alignment: .leading)
                    .background(ClaudeTheme.bgSurface, in: RoundedRectangle(cornerRadius: DT.L.radiusLg, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: DT.L.radiusLg, style: .continuous).stroke(DT.C.cdsBorderLine, lineWidth: 1))
                    .shadow(color: .black.opacity(0.18), radius: 12.z, y: 4.z)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 96.z)
        .animation(.easeOut(duration: 0.2), value: center.toasts)
        .allowsHitTesting(false)
    }
}

/// Dialog shell: backdrop, centred card, header title, body, footer buttons aligned to the end.
struct ClaudeDialog<Content: View, Footer: View>: View {
    let title: String
    var width: CGFloat = 448.z
    let onBackdrop: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    var body: some View {
        ZStack {
            DT.C.cdsBackdrop
                .contentShape(Rectangle())
                .onTapGesture(perform: onBackdrop)
            VStack(alignment: .leading, spacing: 16.z) {
                Text(title)
                    .font(.claude(.heading, weight: .medium))
                    .foregroundStyle(DT.C.cdsTextPrimary)
                content
                HStack(spacing: 8.z) {
                    Spacer(minLength: 0)
                    footer
                }
            }
            .padding(20.z)
            .frame(width: width)
            .background(DT.C.cdsSurface3, in: RoundedRectangle(cornerRadius: 16.z, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16.z, style: .continuous).stroke(DT.C.cdsBorderLine, lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 30.z, y: 10.z)
        }
        .transition(.opacity)
    }
}

/// Dialog button: `primary` = filled, otherwise secondary (cds Button, see `ClaudeButtonStyle`).
struct DialogButton: View {
    let title: String
    var primary = false
    var disabled = false
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6.z) {
                if busy { ProgressView().controlSize(.small) }
                Text(title)
            }
        }
        .buttonStyle(ClaudeButtonStyle(primary ? .primary : .secondary, horizontalPadding: 14.z))
        .disabled(disabled || busy)
    }
}

/// Mounted once at the window root.
struct FeatureOverlays: View {
    @ObservedObject private var rewind = RewindController.shared
    @ObservedObject private var side = SideChatController.shared
    @ObservedObject private var picker = RewindPickerController.shared

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear.allowsHitTesting(false)
            if side.isOpen {
                SideChatPopover()
                    .padding(16.z)
                    .transition(.scale(scale: 0.95, anchor: .bottomTrailing).combined(with: .opacity))
            }
            if picker.turns != nil {
                RewindPickerDialog()
            }
            if rewind.request != nil {
                RewindDialog()
            }
            ToastStack().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .animation(.easeOut(duration: 0.2), value: side.isOpen)
        .animation(.easeOut(duration: 0.2), value: rewind.request?.id)
    }
}
