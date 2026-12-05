import SwiftUI

/// Clean geometric 10-ray Claude-style starburst glyph drawn in native CoreGraphics/SwiftUI vector.
struct ClaudeStarburst: View {
    var size: CGFloat = 20.z
    var color: Color = ClaudeTheme.accent
    var spinning: Bool = false

    @State private var angle: Double = 0

    var body: some View {
        Canvas { ctx, canvasSize in
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            let outerR = min(canvasSize.width, canvasSize.height) * 0.46
            let innerR = outerR * 0.19
            let rays = 10

            for i in 0..<rays {
                let theta = (Double(i) / Double(rays)) * Double.pi * 2.0
                let len = (i % 2 == 0) ? outerR : outerR * 0.84
                let p1 = CGPoint(
                    x: center.x + CGFloat(cos(theta)) * innerR,
                    y: center.y + CGFloat(sin(theta)) * innerR
                )
                let p2 = CGPoint(
                    x: center.x + CGFloat(cos(theta)) * len,
                    y: center.y + CGFloat(sin(theta)) * len
                )
                var path = Path()
                path.move(to: p1)
                path.addLine(to: p2)
                ctx.stroke(
                    path,
                    with: .color(color),
                    style: StrokeStyle(lineWidth: max(1.6, size * 0.115), lineCap: .round)
                )
            }
        }
        .frame(width: size, height: size)
        .rotationEffect(.degrees(spinning ? angle : 0))
        .onAppear {
            if spinning {
                withAnimation(.linear(duration: 3.6).repeatForever(autoreverses: false)) {
                    angle = 360
                }
            }
        }
        .onChange(of: spinning) { _, nowSpinning in
            if nowSpinning {
                angle = 0
                withAnimation(.linear(duration: 3.6).repeatForever(autoreverses: false)) {
                    angle = 360
                }
            } else {
                angle = 0
            }
        }
    }
}
