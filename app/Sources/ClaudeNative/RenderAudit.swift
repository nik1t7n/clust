import AppKit

/// Sharpness self-check: `CLAUDE_NATIVE_RENDER_AUDIT=/path/report.txt` makes the app walk its
/// own layer tree 4 s after launch and write every drawing layer whose bitmap is stretched,
/// i.e. whose accumulated transform scale is not 1 or whose contentsScale differs from the
/// window's backing scale. A stretched layer is exactly what made the UI look soapy under the
/// old window-wide scaleEffect (see Zoom.swift). Works when the window is on another Space,
/// where screenshots are impossible. Used by tools/ax/render_audit.sh.
@MainActor
enum RenderAudit {
    static func scheduleIfRequested() {
        guard let out = ProcessInfo.processInfo.environment["CLAUDE_NATIVE_RENDER_AUDIT"], !out.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            var lines: [String] = []
            var total = 0, stretched = 0
            for win in NSApp.windows {
                guard let root = win.contentView?.layer else { continue }
                let backing = win.backingScaleFactor
                func walk(_ l: CALayer, _ scale: CGFloat) {
                    let own = scale * hypot(l.transform.m11, l.transform.m12)
                    let kind = String(describing: type(of: l))
                    let draws = l.contents != nil || kind.contains("Drawing") || kind.contains("Shape")
                    if draws && l.bounds.width > 2 && l.bounds.height > 2 {
                        total += 1
                        let rotationOnly = abs(hypot(l.transform.m11, l.transform.m12) - 1) < 0.001
                        // CAShapeLayer paths are rendered as vectors at device resolution,
                        // so only bitmap-backed layers are checked for contentsScale.
                        let bitmap = !(l is CAShapeLayer)
                        if abs(own - 1) > 0.01 && !rotationOnly || bitmap && abs(l.contentsScale - backing) > 0.01 {
                            stretched += 1
                            if lines.count < 40 {
                                lines.append("  \(kind) scale=\(String(format: "%.3f", own)) contentsScale=\(l.contentsScale) bounds=\(Int(l.bounds.width))x\(Int(l.bounds.height))")
                            }
                        }
                    }
                    let sub = hypot(l.sublayerTransform.m11, l.sublayerTransform.m12)
                    for c in l.sublayers ?? [] { walk(c, own * sub) }
                }
                walk(root, 1)
            }
            let header = "zoom=\(UIZoom.factor) drawingLayers=\(total) stretched=\(stretched)"
            try? ([header] + lines).joined(separator: "\n").appending("\n").write(toFile: out, atomically: true, encoding: .utf8)
        }
    }
}
