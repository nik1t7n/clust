// Hover a point inside a window of a given pid WITHOUT moving the user's real cursor,
// then capture that window. Usage: hover_probe <pid> <windowId> <x> <y> <out.png>
// x,y are window-local points. Events are posted to the pid only.
import AppKit
import CoreGraphics
let a = CommandLine.arguments
guard a.count >= 6, let pid = pid_t(a[1]), let wid = CGWindowID(a[2]), let x = Double(a[3]), let y = Double(a[4]) else {
  fputs("usage: hover_probe <pid> <windowId> <x> <y> <out.png>\n", stderr); exit(1) }
let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], wid) as? [[String: Any]] ?? []
guard let b = list.first?[kCGWindowBounds as String] as? [String: Any], let wx = b["X"] as? Double, let wy = b["Y"] as? Double else { fputs("no window\n", stderr); exit(1) }
let pt = CGPoint(x: wx + x, y: wy + y)
for dx in stride(from: -6.0, through: 0.0, by: 2.0) {
  if let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: pt.x + dx, y: pt.y), mouseButton: .left) { e.postToPid(pid) }
  usleep(30_000)
}
usleep(UInt32((Double(ProcessInfo.processInfo.environment["HOVER_WAIT_MS"] ?? "700") ?? 700) * 1000))
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture"); p.arguments = ["-x", "-o", "-l", String(wid), a[5]]
try? p.run(); p.waitUntilExit()
