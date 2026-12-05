import ApplicationServices
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2, let pid = pid_t(CommandLine.arguments[1]) else {
    fputs("Usage: multi_size_stress <pid> [session title ...]\n", stderr)
    exit(1)
}

let app = AXUIElementCreateApplication(pid)

func getAttr(_ el: AXUIElement, _ a: String) -> AnyObject? {
    var v: AnyObject?
    return AXUIElementCopyAttributeValue(el, a as CFString, &v) == .success ? v : nil
}
func strAttr(_ el: AXUIElement, _ a: String) -> String { (getAttr(el, a) as? String) ?? "" }

func mainWin() -> AXUIElement? {
    for w in (getAttr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
        if let sv = getAttr(w, kAXSizeAttribute) {
            var sz = CGSize.zero
            AXValueGetValue(sv as! AXValue, .cgSize, &sz)
            if sz.width > 500 && sz.height > 400 { return w }
        }
    }
    return nil
}

func findBtn(_ needle: String) -> AXUIElement? {
    guard let w = mainWin() else { return nil }
    var hit: AXUIElement?
    func walk(_ el: AXUIElement, _ d: Int) {
        if hit != nil || d > 20 { return }
        if strAttr(el, kAXRoleAttribute) == kAXButtonRole {
            let s = strAttr(el, kAXHelpAttribute) + " " + strAttr(el, kAXDescriptionAttribute) + " " + strAttr(el, kAXTitleAttribute)
            if s.localizedCaseInsensitiveContains(needle) { hit = el; return }
        }
        for c in (getAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, d + 1) }
    }
    walk(w, 0)
    return hit
}

func press(_ needle: String) -> Bool {
    guard let b = findBtn(needle) else { return false }
    return AXUIElementPerformAction(b, kAXPressAction as CFString) == .success
}

func setSize(_ w: CGFloat, _ h: CGFloat) {
    guard let win = mainWin() else { return }
    var sz = CGSize(width: w, height: h)
    if let val = AXValueCreate(.cgSize, &sz) {
        AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, val)
    }
}

func getWID() -> Int {
    let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list {
        if (w[kCGWindowOwnerPID as String] as? Int) == Int(pid),
           (w[kCGWindowLayer as String] as? Int) == 0,
           let b = w[kCGWindowBounds as String] as? [String: Any],
           (b["Height"] as? Double ?? 0) > 400, (b["Width"] as? Double ?? 0) > 500 {
            return w[kCGWindowNumber as String] as? Int ?? 0
        }
    }
    return 0
}

func snap(_ path: String) {
    let wid = getWID()
    if wid > 0 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(wid)", path]
        try? p.run()
        p.waitUntilExit()
    }
}

func assertAlive(_ label: String) {
    if kill(pid, 0) != 0 {
        fputs("FAIL: ClaudeNative PID \(pid) CRASHED at: \(label)\n", stderr)
        exit(2)
    }
}

// 1. Open the sessions named after the pid (sidebar titles), one after another, so the window
// holds real transcripts while it is resized.
setSize(1420, 880)
usleep(300_000)
for title in CommandLine.arguments.dropFirst(2) {
    _ = press(title)
    usleep(900_000)
    assertAlive("open \(title)")
}

// 2. Multi-size stress test: 1420x880, 1280x800, 880x700
let sizes: [(CGFloat, CGFloat, String)] = [
    (1420, 880, "/tmp/cn_test_1420.png"),
    (1280, 800, "/tmp/cn_test_1280.png"),
    (880,  700, "/tmp/cn_test_880.png")
]

for (w, h, outPath) in sizes {
    print("Testing size \(Int(w))x\(Int(h))...")
    setSize(w, h)
    usleep(300_000)
    for step in 1...6 {
        _ = press("sidebar")
        usleep(140_000)
        assertAlive("\(Int(w))x\(Int(h)) sidebar #\(step)")
    }
    _ = press("Environment")
    usleep(300_000)
    assertAlive("\(Int(w))x\(Int(h)) env open")
    snap(outPath)
    _ = press("Environment")
    usleep(200_000)
    _ = press("side panel")
    usleep(300_000)
    assertAlive("\(Int(w))x\(Int(h)) drawer open")
    _ = press("side panel")
    usleep(200_000)
}

// Restore comfortable default size 1380x860 with sidebar open
setSize(1380, 860)
usleep(250_000)
_ = press("Show sidebar")
usleep(250_000)
assertAlive("final")
print("MULTI-SIZE STRESS TEST 100% PASSED ON PID \(pid)")
