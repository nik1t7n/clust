// imgdiff a.png b.png out-prefix [threshold-percent]: per-region difference of two window snapshots.
// Regions: 8 bands top to bottom x 3 columns. Score = share of pixels whose largest channel
// difference exceeds 24/255 (anti-aliasing noise stays below). Prints one line:
//   max=<pct> mean=<pct> worst=<band,col> regions=<pct,...>
// Over the threshold (default 0.5 %): writes <prefix>-side.png (A | B | diff) and <prefix>-diff.png.
import AppKit
import Foundation

func load(_ p: String) -> (UnsafeMutablePointer<UInt8>, Int, Int)? {
    guard let img = NSImage(contentsOfFile: p), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
    let w = cg.width, h = cg.height
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
    let ctx = CGContext(data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (buf, w, h)
}

func save(_ buf: UnsafeMutablePointer<UInt8>, _ w: Int, _ h: Int, _ p: String) {
    let ctx = CGContext(data: buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try? rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: p))
}

let args = CommandLine.arguments
guard args.count >= 4, let (A, w, h) = load(args[1]), let (B, w2, h2) = load(args[2]) else { print("err cannot load"); exit(2) }
guard w == w2, h == h2 else { print("err size \(w)x\(h) vs \(w2)x\(h2)"); exit(2) }
let threshold = args.count > 4 ? Double(args[4]) ?? 0.5 : 0.5
let bands = 8, cols = 3
var count = [Int](repeating: 0, count: bands * cols), total = [Int](repeating: 0, count: bands * cols)
let D = UnsafeMutablePointer<UInt8>.allocate(capacity: w * h * 4)
for y in 0..<h {
    let band = min(bands - 1, y * bands / h)
    for x in 0..<w {
        let i = (y * w + x) * 4
        var d = 0
        for c in 0..<3 { d = max(d, abs(Int(A[i + c]) - Int(B[i + c]))) }
        let r = band * cols + min(cols - 1, x * cols / w)
        total[r] += 1
        if d > 24 { count[r] += 1; D[i] = 255; D[i + 1] = 0; D[i + 2] = 0 }
        else { let g = UInt8(255 - min(60, d * 4)); D[i] = g; D[i + 1] = g; D[i + 2] = g }
        D[i + 3] = 255
    }
}
let pct = zip(count, total).map { $1 == 0 ? 0 : Double($0) * 100 / Double($1) }
let worst = pct.enumerated().max { $0.element < $1.element }!
let mean = Double(count.reduce(0, +)) * 100 / Double(w * h)
print(String(format: "max=%.2f mean=%.3f worst=%d,%d regions=%@", worst.element, mean, worst.offset / cols, worst.offset % cols,
             pct.map { String(format: "%.1f", $0) }.joined(separator: ",")))
if worst.element > threshold {
    save(D, w, h, args[3] + "-diff.png")
    let S = UnsafeMutablePointer<UInt8>.allocate(capacity: w * 3 * h * 4)
    for y in 0..<h {
        memcpy(S + y * w * 12, A + y * w * 4, w * 4)
        memcpy(S + y * w * 12 + w * 4, B + y * w * 4, w * 4)
        memcpy(S + y * w * 12 + w * 8, D + y * w * 4, w * 4)
    }
    save(S, w * 3, h, args[3] + "-side.png")
}
