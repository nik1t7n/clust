// External AX query for a background test copy:
//   axq <pid> find <text>     elements whose role, label, title, help or value contains the text
//   axq <pid> press <text>    press the element named exactly <text>, else the first button containing it
//   axq <pid> dump            every element as a JSON line: role, name, help, value, id, frame (window points)
//   axq <pid> hit <x> <y>     the element a click at that window point lands on
// It is what any accessibility client sees (SwiftUI builds its element tree only for one), so the
// behaviour contract (contract.py) reads the window through it, whatever engine draws the window.
// Uses the app's main window (AXWindows is empty for a window on another Space or offscreen,
// but AXMainWindow still answers).
import ApplicationServices
import Foundation
let args = CommandLine.arguments
guard args.count >= 3, let pid = pid_t(args[1]) else { print("usage: axq <pid> find|press|dump|hit ..."); exit(2) }
let op = args[2], needle = args.count > 3 ? args[3...].joined(separator: " ") : ""
let app = AXUIElementCreateApplication(pid)
func a(_ e: AXUIElement, _ k: String) -> AnyObject? { var v: AnyObject?; AXUIElementCopyAttributeValue(e, k as CFString, &v); return v }
guard let mwObj = a(app, kAXMainWindowAttribute) ?? a(app, kAXFocusedWindowAttribute) else { print("err no window"); exit(1) }
let mw = mwObj as! AXUIElement
func frame(_ e: AXUIElement) -> CGRect {
  var pos = CGPoint.zero, size = CGSize.zero
  if let p = a(e, kAXPositionAttribute) { AXValueGetValue(p as! AXValue, .cgPoint, &pos) }
  if let s = a(e, kAXSizeAttribute) { AXValueGetValue(s as! AXValue, .cgSize, &size) }
  return CGRect(origin: pos, size: size)
}
let origin = frame(mw).origin
func texts(_ e: AXUIElement) -> [String] {
  [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute, kAXValueAttribute].compactMap { a(e, $0) as? String }.filter { !$0.isEmpty }
}
func describe(_ e: AXUIElement) -> String { ([a(e, kAXRoleAttribute) as? String ?? ""] + texts(e)).joined(separator: "|") }

var all: [AXUIElement] = []
var parent: [Int] = []
func walk(_ e: AXUIElement, _ d: Int, _ p: Int = -1) {
  if d > 80 { return }
  let me = all.count
  all.append(e)
  parent.append(p)
  for c in (a(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, d + 1, me) }
}

switch op {
case "dump":
  walk(mw, 0)
  print("ok \(all.count)")
  for (i, e) in all.enumerated() {
    let f = frame(e)
    let o: [String: Any] = [
      "role": a(e, kAXRoleAttribute) as? String ?? "",
      "subrole": a(e, kAXSubroleAttribute) as? String ?? "",
      "name": (a(e, kAXDescriptionAttribute) as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (a(e, kAXTitleAttribute) as? String) ?? "",
      "help": a(e, kAXHelpAttribute) as? String ?? "",
      "value": a(e, kAXValueAttribute) as? String ?? "",
      "id": a(e, "AXIdentifier") as? String ?? "",
      "i": i, "parent": parent[i],
      "x": f.minX - origin.x, "y": f.minY - origin.y, "w": f.width, "h": f.height,
    ]
    if let d = try? JSONSerialization.data(withJSONObject: o), let s = String(data: d, encoding: .utf8) { print(s) }
  }
case "hit":
  let n = needle.split(separator: " ").compactMap { Float($0) }
  guard n.count >= 2 else { print("err need x y"); exit(1) }
  var hit: AXUIElement?
  let r = AXUIElementCopyElementAtPosition(app, Float(origin.x) + n[0], Float(origin.y) + n[1], &hit)
  guard r == .success, let hit else { print("ok none \(r.rawValue)"); exit(0) }
  let f = frame(hit)
  print("ok \(describe(hit)) @ \(Int(f.minX - origin.x)),\(Int(f.minY - origin.y)) \(Int(f.width))x\(Int(f.height))")
default:
  walk(mw, 0)
  let hits = all.map { ($0, describe($0)) }.filter { needle.isEmpty || $0.1.localizedCaseInsensitiveContains(needle) }
  func line(_ h: (AXUIElement, String)) -> String { let f = frame(h.0); return "\(h.1) @ \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height))" }
  if op == "press" {
    // An element named exactly the text wins ("Edit" is not the code line "edited: datetime").
    let exact = hits.first { h in texts(h.0).contains { $0.caseInsensitiveCompare(needle) == .orderedSame } }
    let button = hits.first { $0.1.hasPrefix("AXButton") || $0.1.hasPrefix("AXMenuButton") || $0.1.hasPrefix("AXPopUpButton") }
    guard let h = exact ?? button ?? hits.first else { print("err not found"); exit(1) }
    let r = AXUIElementPerformAction(h.0, kAXPressAction as CFString)
    print(r == .success ? "ok pressed \(line(h))" : "err press \(r.rawValue) \(line(h))"); exit(r == .success ? 0 : 1)
  }
  print("ok \(hits.count)"); for h in hits.prefix(60) { print(line(h)) }
}
