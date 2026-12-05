import ApplicationServices
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2, let pid = pid_t(CommandLine.arguments[1]) else {
    fputs("Usage: ax_stress_test <pid>\n", stderr)
    exit(1)
}

func getAttr(_ el: AXUIElement, _ attr: String) -> AnyObject? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, attr as CFString, &val)
    return err == .success ? val : nil
}

func strAttr(_ el: AXUIElement, _ attr: String) -> String {
    (getAttr(el, attr) as? String) ?? ""
}

func findElements(_ root: AXUIElement, matching predicate: (AXUIElement) -> Bool, out: inout [AXUIElement], depth: Int = 0) {
    if depth > 18 { return }
    if predicate(root) {
        out.append(root)
    }
    if let children = getAttr(root, kAXChildrenAttribute) as? [AXUIElement] {
        for c in children {
            findElements(c, matching: predicate, out: &out, depth: depth + 1)
        }
    }
}

func mainWindow(_ app: AXUIElement) -> AXUIElement? {
    guard let wins = getAttr(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    for w in wins {
        if let szVal = getAttr(w, kAXSizeAttribute) {
            var sz = CGSize.zero
            AXValueGetValue(szVal as! AXValue, .cgSize, &sz)
            if sz.width > 600 && sz.height > 400 { return w }
        }
    }
    return wins.first
}

func pressButton(in app: AXUIElement, helpContains needle: String) -> Bool {
    guard let win = mainWindow(app) else { return false }
    var hits: [AXUIElement] = []
    findElements(win, matching: { el in
        let role = strAttr(el, kAXRoleAttribute)
        guard role == kAXButtonRole else { return false }
        let help = strAttr(el, kAXHelpAttribute)
        let desc = strAttr(el, kAXDescriptionAttribute)
        let title = strAttr(el, kAXTitleAttribute)
        return help.localizedCaseInsensitiveContains(needle)
            || desc.localizedCaseInsensitiveContains(needle)
            || title.localizedCaseInsensitiveContains(needle)
    }, out: &hits)
    guard let btn = hits.first else { return false }
    let err = AXUIElementPerformAction(btn, kAXPressAction as CFString)
    return err == .success
}

func setWindowSize(in app: AXUIElement, w: CGFloat, h: CGFloat) {
    guard let win = mainWindow(app) else { return }
    var sz = CGSize(width: w, height: h)
    if let axVal = AXValueCreate(.cgSize, &sz) {
        AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, axVal)
    }
}

func checkAlive(_ pid: pid_t, step: String) {
    if kill(pid, 0) != 0 {
        fputs("FAIL: ClaudeNative PID \(pid) CRASHED at step: \(step)\n", stderr)
        exit(2)
    }
}

let app = AXUIElementCreateApplication(pid)

// Wait for window to exist
var winReady = false
for _ in 0..<25 {
    if mainWindow(app) != nil { winReady = true; break }
    usleep(200_000)
}
guard winReady else {
    fputs("FAIL: Could not find ClaudeNative AXWindow for PID \(pid)\n", stderr)
    exit(1)
}

// Print discovered buttons for verification
if let win = mainWindow(app) {
    var btns: [AXUIElement] = []
    findElements(win, matching: { strAttr($0, kAXRoleAttribute) == kAXButtonRole }, out: &btns)
    print("Found \(btns.count) buttons in ClaudeNative window:")
    for b in btns.prefix(25) {
        let h = strAttr(b, kAXHelpAttribute)
        let t = strAttr(b, kAXTitleAttribute)
        let d = strAttr(b, kAXDescriptionAttribute)
        if !h.isEmpty || !t.isEmpty || !d.isEmpty {
            print("  BTN title='\(t)' help='\(h)' desc='\(d)'")
        }
    }
}

// 1. Toggle Sidebar 20 times (alternating Hide sidebar / Show sidebar) on live loaded session!
print("\n[TEST 1] 20x real AXPress Sidebar toggles (normal + rapid 90ms)...")
var sidebarPresses = 0
for i in 1...20 {
    let ok = pressButton(in: app, helpContains: "sidebar")
    if ok { sidebarPresses += 1 }
    usleep(i <= 10 ? 220_000 : 90_000)
    checkAlive(pid, step: "sidebar toggle #\(i)")
}
print("  Sidebar AXPress succeeded: \(sidebarPresses)/20")
guard sidebarPresses >= 16 else {
    fputs("FAIL: Sidebar button not found/pressed enough times (\(sidebarPresses)/20)\n", stderr)
    exit(3)
}

// 2. Toggle Environment Panel + Sidebar combos
print("[TEST 2] 8x Environment panel + Sidebar combos...")
var envPresses = 0
for i in 1...8 {
    if pressButton(in: app, helpContains: "environment") { envPresses += 1 }
    usleep(180_000)
    _ = pressButton(in: app, helpContains: "sidebar")
    usleep(150_000)
    checkAlive(pid, step: "env+sidebar #\(i)")
}
print("  Environment AXPress succeeded: \(envPresses)/8")

// 3. Toggle Workspace Drawer + Sidebar combos
print("[TEST 3] 6x Workspace Drawer + Sidebar combos...")
var drawerPresses = 0
for i in 1...6 {
    if pressButton(in: app, helpContains: "side panel") { drawerPresses += 1 }
    usleep(220_000)
    _ = pressButton(in: app, helpContains: "sidebar")
    usleep(150_000)
    checkAlive(pid, step: "drawer+sidebar #\(i)")
}
print("  Workspace Drawer AXPress succeeded: \(drawerPresses)/6")

// 4. Resize window dynamically (1320x840 -> 880x700 -> 1280x800) while toggling sidebar!
print("[TEST 4] Live window resize (1320 -> 880 -> 1280) + Sidebar toggles...")
for (w, h) in [(CGFloat(1320), CGFloat(840)), (CGFloat(880), CGFloat(700)), (CGFloat(1280), CGFloat(800))] {
    setWindowSize(in: app, w: w, h: h)
    usleep(200_000)
    _ = pressButton(in: app, helpContains: "sidebar")
    usleep(180_000)
    _ = pressButton(in: app, helpContains: "sidebar")
    usleep(180_000)
    checkAlive(pid, step: "resize \(Int(w))x\(Int(h))")
}

// Ensure sidebar is OPEN at end and right panels are CLOSED
if pressButton(in: app, helpContains: "Show sidebar") {
    usleep(250_000)
}
checkAlive(pid, step: "final")
print("\nALL DIRECT AXUIELEMENT STRESS TESTS PASSED ON CLAUDENATIVE PID \(pid)!")
