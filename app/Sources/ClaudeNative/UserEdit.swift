import SwiftUI

/// "Edit" on a user message: an inline editor in the bubble, as in Claude.app (`kV`/`CV` in
/// ion/ce461fba7, hover action `kE`, strings 17f3mpw "Edit", 4DHkqcnzeZ "Saving sends this as your
/// latest message and restarts from here."). Saving is "rewind to this message, then send the
/// edit": `requestRewind(messageId:resend:)` in Rewind.swift runs the same flow as "Rewind to here"
/// (dialog only when the rewind would restore changed files, title "Rewind and send this edit?"),
/// and the edited words go out as the next message. Docs: docs/re/08-rewind-side-titles.md.
@MainActor
final class EditController: ObservableObject {
    static let shared = EditController()
    struct Editing: Equatable {
        let tabId: String
        let messageId: String
    }
    @Published var editing: Editing?
    @Published var saving = false

    func begin(tabId: String, messageId: String) {
        guard !saving else { return }
        editing = Editing(tabId: tabId, messageId: messageId)
    }

    func cancel() {
        guard !saving else { return }
        editing = nil
    }

    func finish() {
        editing = nil
        saving = false
    }
}

struct MessageEditorView: View {
    @Environment(AppState.self) var state
    @ObservedObject private var edit = EditController.shared
    let messageId: String
    let original: String

    @State private var text = ""
    @State private var seeded = false
    @FocusState private var focused: Bool

    private var unchanged: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines) == original.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !unchanged && !edit.saving
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10.z) {
            TextField("", text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.claude(.prose))
                .foregroundStyle(DT.C.cdsTextPrimary)
                .lineLimit(1...14)
                .focused($focused)
                .disabled(edit.saving)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) || press.modifiers.contains(.option) {
                        text += "\n"
                        return .handled
                    }
                    save()
                    return .handled
                }
                .onKeyPress(.escape, phases: .down) { _ in
                    edit.cancel()
                    return .handled
                }
            Text("Saving sends this as your latest message and restarts from here.")
                .font(.claude(.footnote))
                .foregroundStyle(DT.C.cdsTextSecondary)
            HStack(spacing: 8.z) {
                Spacer(minLength: 0)
                DialogButton(title: "Cancel", disabled: edit.saving) { edit.cancel() }
                DialogButton(title: edit.saving ? "Saving\u{2026}" : "Save", primary: true, disabled: !canSave) { save() }
            }
        }
        .padding(.horizontal, DT.L.cdsPadLg)
        .padding(.vertical, DT.L.cdsPadMd)
        .frame(minWidth: 360.z, maxWidth: 540.z)
        .background(DT.C.cdsFillField, in: RoundedRectangle(cornerRadius: 15.z, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15.z, style: .continuous).stroke(DT.C.cdsBorderStrong, lineWidth: 1))
        .onAppear {
            if !seeded { text = original; seeded = true }
            focused = true
        }
    }

    private func save() {
        guard canSave else { return }
        edit.saving = true
        state.requestRewind(messageId: messageId, resend: text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
