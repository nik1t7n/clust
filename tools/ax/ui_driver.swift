import ApplicationServices
import CoreGraphics
import Foundation

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    fputs("Usage: ui_driver <move|click|rclick|key|type|scroll|wininfo|resize|setpos> ...\n", stderr)
    exit(1)
}

func postMouse(_ type: CGEventType, x: Double, y: Double, button: CGMouseButton = .left) {
    let pt = CGPoint(x: x, y: y)
    if let ev = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: button) {
        ev.post(tap: .cghidEventTap)
    }
}

func parseFlags(_ s: String) -> CGEventFlags {
    var f: CGEventFlags = []
    for part in s.lowercased().split(separator: ",") {
        switch part {
        case "cmd": f.insert(.maskCommand)
        case "shift": f.insert(.maskShift)
        case "opt", "alt": f.insert(.maskAlternate)
        case "ctrl": f.insert(.maskControl)
        default: break
        }
    }
    return f
}

func claudeWindowAX() -> (pid_t, AXUIElement)? {
    let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var bestPid: pid_t = 0
    for w in list {
        let owner = w[kCGWindowOwnerName as String] as? String ?? ""
        let layer = w[kCGWindowLayer as String] as? Int ?? 99
        let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = bounds["Width"] as? Double ?? 0
        if layer == 0 && (owner == (ProcessInfo.processInfo.environment["AX_OWNER"] ?? "Claude")) && width > 600 {
            bestPid = pid_t(w[kCGWindowOwnerPID as String] as? Int ?? 0)
            break
        }
    }
    guard bestPid > 0 else { return nil }
    let app = AXUIElementCreateApplication(bestPid)
    var val: AnyObject?
    AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &val)
    guard let wins = val as? [AXUIElement], !wins.isEmpty else { return nil }
    // Pick largest window
    var bestWin = wins[0]
    var bestArea: Double = -1
    for win in wins {
        var szVal: AnyObject?
        if AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &szVal) == .success,
           let axSz = szVal {
            var sz = CGSize.zero
            AXValueGetValue(axSz as! AXValue, .cgSize, &sz)
            let area = Double(sz.width * sz.height)
            if area > bestArea {
                bestArea = area
                bestWin = win
            }
        }
    }
    return (bestPid, bestWin)
}

switch cmd {
case "move":
    let x = Double(args[1])!, y = Double(args[2])!
    postMouse(.mouseMoved, x: x, y: y)

case "click":
    let x = Double(args[1])!, y = Double(args[2])!
    postMouse(.mouseMoved, x: x, y: y)
    usleep(40_000)
    postMouse(.leftMouseDown, x: x, y: y)
    usleep(35_000)
    postMouse(.leftMouseUp, x: x, y: y)

case "rclick":
    let x = Double(args[1])!, y = Double(args[2])!
    postMouse(.mouseMoved, x: x, y: y)
    usleep(40_000)
    postMouse(.rightMouseDown, x: x, y: y, button: .right)
    usleep(35_000)
    postMouse(.rightMouseUp, x: x, y: y, button: .right)

case "key":
    let code = CGKeyCode(Int(args[1])!)
    let flags = args.count > 2 ? parseFlags(args[2]) : []
    if let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
       let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(35_000)
        up.post(tap: .cghidEventTap)
    }

case "type":
    let text = args[1]
    for scalar in text.utf16 {
        var c = scalar
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
            down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
            up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &c)
            down.post(tap: .cghidEventTap)
            usleep(20_000)
            up.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }

case "scroll":
    let x = Double(args[1])!, y = Double(args[2])!, dy = Int32(args[3])!
    postMouse(.mouseMoved, x: x, y: y)
    usleep(30_000)
    if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) {
        ev.post(tap: .cghidEventTap)
    }

case "wininfo":
    if let (pid, win) = claudeWindowAX() {
        var posVal: AnyObject?; var szVal: AnyObject?; var fsVal: AnyObject?
        var pos = CGPoint.zero; var sz = CGSize.zero
        AXUIElementCopyAttributeValue(win, kAXPositionAttribute as CFString, &posVal)
        AXUIElementCopyAttributeValue(win, kAXSizeAttribute as CFString, &szVal)
        AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fsVal)
        if let p = posVal { AXValueGetValue(p as! AXValue, .cgPoint, &pos) }
        if let s = szVal { AXValueGetValue(s as! AXValue, .cgSize, &sz) }
        let fs = (fsVal as? Bool) ?? false
        print("pid=\(pid) x=\(Int(pos.x)) y=\(Int(pos.y)) w=\(Int(sz.width)) h=\(Int(sz.height)) fullscreen=\(fs)")
    } else {
        print("NO_WINDOW")
    }

case "fullscreen":
    let target = (args[1] == "1" || args[1] == "true")
    if let (_, win) = claudeWindowAX() {
        AXUIElementSetAttributeValue(win, "AXFullScreen" as CFString, target as CFBoolean)
    }

case "resize":
    let x = Double(args[1])!, y = Double(args[2])!, w = Double(args[3])!, h = Double(args[4])!
    if let (_, win) = claudeWindowAX() {
        var pt = CGPoint(x: x, y: y)
        var sz = CGSize(width: w, height: h)
        if let posVal = AXValueCreate(.cgPoint, &pt) {
            AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
        }
        if let szVal = AXValueCreate(.cgSize, &sz) {
            AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, szVal)
        }
    }

default:
    fputs("Unknown command: \(cmd)\n", stderr)
    exit(1)
}
