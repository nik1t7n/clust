#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DIST="$ROOT/dist"
# The app is called Clust (Claude x Rust). The Swift product and the bundle id keep their old
# internal names, so settings, saved state and ~/.claude-native stay where they are.
APP_BUNDLE="$DIST/Clust.app"

"$ROOT/tools/re/ensure-generated.sh"

echo "==> Building clauded (Rust release)"
(cd "$ROOT/daemon" && cargo build --release)

echo "==> Checking view lengths follow the UI zoom (tools/re/zoomlint.py)"
python3 "$ROOT/tools/re/zoomlint.py"
python3 "$ROOT/tools/re/prefslint.py"

echo "==> Checking views use Claude.app colour tokens (tools/re/colorlint.py)"
python3 "$ROOT/tools/re/colorlint.py"
python3 "$ROOT/tools/re/uilint.py"

echo "==> Building ClaudeNative (Swift, optimized per file, incremental: app/swift-build.sh)"
# The installed app is the same incremental -O build tests use (5-10 s after an edit instead of
# 47-75 s for the whole-module build). Measured again 2026-12-04 after the feed, header and shell
# moved to AppKit: on the heavy bench the two builds are now within run-to-run noise (grow, panel,
# flick, stream, width; docs/perf/updater.md), the old 2x gap came from SwiftUI in the hot paths.
SWIFT_BIN="$("$ROOT/app/swift-build.sh")"

echo "==> Generating native AppIcon.icns"
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
swift - "$ICONSET" << 'SWIFT'
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments[1]
let sizes = [16, 32, 64, 128, 256, 512, 1024]

func drawIcon(px: Int) -> Data? {
    let s = CGFloat(px)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Star crab (owner's pick, 2026-12-03): Claude's ten-ray star as the body, two pincers
    // on raised arms - Claude x Rust's Ferris. Drawn on a 180-unit tile (the mockup grid,
    // y down) and mapped onto the body rect, so every size is the same vector shape.
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let colors = [
        CGColor(srgbRed: 0.882, green: 0.494, blue: 0.376, alpha: 1.0),
        CGColor(srgbRed: 0.827, green: 0.439, blue: 0.314, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
    }
    ctx.restoreGState()

    let u = rect.width / 180
    let toCanvas = CGAffineTransform(translationX: rect.minX, y: rect.maxY).scaledBy(x: u, y: -u)
    // Each part is filled on its own: overlapping stroke outlines in one path can wind in
    // opposite directions and cancel, which leaves a hairline seam where arm meets ray.
    ctx.setFillColor(CGColor(srgbRed: 0.984, green: 0.953, blue: 0.925, alpha: 1.0))
    func fill(_ p: CGPath) { ctx.addPath(p.copy(using: [toCanvas]) ?? p); ctx.fillPath() }
    func stroked(_ p: CGPath, _ w: CGFloat) {
        fill(p.copy(strokingWithWidth: w, lineCap: .round, lineJoin: .round, miterLimit: 4))
    }
    // Arms from the star's side rays up to the pincers.
    let arms = CGMutablePath()
    arms.move(to: CGPoint(x: 60, y: 108)); arms.addQuadCurve(to: CGPoint(x: 36, y: 80), control: CGPoint(x: 36, y: 108))
    arms.move(to: CGPoint(x: 120, y: 108)); arms.addQuadCurve(to: CGPoint(x: 144, y: 80), control: CGPoint(x: 144, y: 108))
    stroked(arms, 9)
    // Pincer: a disc of r 17 with a notch opening up, tilted outward.
    for (cx, tilt) in [(36.0, -18.0), (144.0, 18.0)] {
        let claw = CGMutablePath()
        claw.move(to: CGPoint(x: 0, y: 2))
        claw.addLine(to: CGPoint(x: -7.5, y: -15.3))
        claw.addArc(center: .zero, radius: 17, startAngle: -116 * .pi / 180, endAngle: -64 * .pi / 180, clockwise: true)
        claw.closeSubpath()
        let t = CGAffineTransform(translationX: cx, y: 64).rotated(by: tilt * .pi / 180)
        fill(claw.copy(using: [t]) ?? claw)
    }
    // Ten-ray star: five lines through the centre.
    let star = CGMutablePath()
    for i in 0..<5 {
        let a = Double(i) * .pi / 5
        let dx = CGFloat(cos(a)) * 30, dy = CGFloat(sin(a)) * 30
        star.move(to: CGPoint(x: 90 - dx, y: 108 - dy)); star.addLine(to: CGPoint(x: 90 + dx, y: 108 + dy))
    }
    stroked(star, 9)

    guard let img = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: img)
    return rep.representation(using: .png, properties: [:])
}

let mapping: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]
for (name, px) in mapping {
    if let data = drawIcon(px: px) {
        try? data.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
    }
}
SWIFT

echo "==> Packaging $APP_BUNDLE"
rm -rf "$APP_BUNDLE" "$DIST/ClaudeNative.app"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$SWIFT_BIN" "$APP_BUNDLE/Contents/MacOS/Clust"
cp "$ROOT/daemon/target/release/clauded" "$APP_BUNDLE/Contents/MacOS/clauded"
# The daemon's own hash before signing: app/update-app.sh restarts clauded only when it changed.
shasum -a 256 "$ROOT/daemon/target/release/clauded" | cut -d' ' -f1 > "$APP_BUNDLE/Contents/Resources/clauded.sha256"
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Clust</string>
  <key>CFBundleDisplayName</key>
  <string>Clust</string>
  <key>CFBundleIdentifier</key>
  <string>dev.nik1t7n.claudenative</string>
  <key>CFBundleVersion</key>
  <string>0.2.0</string>
  <key>CFBundleShortVersionString</key>
  <string>0.2.0</string>
  <key>CFBundleExecutable</key>
  <string>Clust</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Clust uses the microphone for dictation, through Claude Code's voice mode.</string>
</dict>
</plist>
EOF

echo "==> Signing with the local certificate (app/signing.sh: permissions survive rebuilds)"
"$ROOT/app/signing.sh" "$APP_BUNDLE"

echo "==> Built: $APP_BUNDLE"
ls -lh "$APP_BUNDLE/Contents/MacOS/" "$APP_BUNDLE/Contents/Resources/"
