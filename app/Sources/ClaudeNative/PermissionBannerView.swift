import SwiftUI

struct PermissionBannerView: View {
    let permission: PendingPermission
    let onAllow: () -> Void
    let onAlwaysAllow: () -> Void
    let onDeny: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10.z) {
            HStack(spacing: 8.z) {
                ClaudeSymbol("shield.lefthalf.filled", px: 16)
                    .font(.claude(.heading, weight: .semibold))
                    .foregroundStyle(ClaudeTheme.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(permission.title ?? permission.displayName ?? permission.toolName)
                        .font(.claude(.body, weight: .semibold))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    if let reason = permission.decisionReason ?? permission.description {
                        Text(reason)
                            .font(.claude(.caption))
                            .foregroundStyle(ClaudeTheme.textSecondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Text(permission.toolName)
                    .font(.claude(.caption, mono: true))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .padding(.horizontal, 6.z)
                    .padding(.vertical, 2.z)
                    .background(ClaudeTheme.bgCode)
                    .clipShape(RoundedRectangle(cornerRadius: 4.z))
            }

            // Tool input preview
            let preview = formatToolInput(permission.input)
            if !preview.isEmpty {
                ScrollView {
                    Text(preview)
                        .font(.claude(.caption, mono: true))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8.z)
                }
                .frame(maxHeight: 120.z)
                .background(ClaudeTheme.bgCode)
                .clipShape(RoundedRectangle(cornerRadius: 6.z))
            }

            HStack(spacing: 8.z) {
                Button(action: onAllow) {
                    Text("Allow")
                        .font(.claude(.footnote, weight: .semibold))
                        .foregroundStyle(Color(nsColor: DT.C.cdsOnBrandNS))
                        .padding(.horizontal, 14.z)
                        .padding(.vertical, 6.z)
                        .background(ClaudeTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 6.z))
                }
                .buttonStyle(.claudeGhost)

                if permission.permissionSuggestions != nil {
                    Button(action: onAlwaysAllow) {
                        Text("Always allow")
                            .font(.claude(.footnote, weight: .medium))
                            .foregroundStyle(ClaudeTheme.textPrimary)
                            .padding(.horizontal, 12.z)
                            .padding(.vertical, 6.z)
                            .background(ClaudeTheme.bgSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 6.z))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6.z)
                                    .stroke(ClaudeTheme.borderSubtle, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.claudeGhost)
                }

                Spacer()

                Button(action: onDeny) {
                    Text("Deny")
                        .font(.claude(.footnote, weight: .medium))
                        .foregroundStyle(ClaudeTheme.danger)
                        .padding(.horizontal, 12.z)
                        .padding(.vertical, 6.z)
                        .background(Color(nsColor: DT.C.cdsBgDangerNS))
                        .clipShape(RoundedRectangle(cornerRadius: 6.z))
                }
                .buttonStyle(.claudeGhost)
            }
        }
        .padding(12.z)
        .background(ClaudeTheme.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10.z))
        .overlay(
            RoundedRectangle(cornerRadius: 10.z)
                .stroke(ClaudeTheme.accent.opacity(0.45), lineWidth: 1.2)
        )
        .shadow(color: .black.opacity(0.08), radius: 8.z, y: 2.z)
    }

    private func formatToolInput(_ val: JSONValue) -> String {
        if let cmd = val["command"]?.stringValue {
            return "$ \(cmd)"
        }
        if let fp = val["file_path"]?.stringValue {
            return fp
        }
        return val.prettyPrinted()
    }
}
