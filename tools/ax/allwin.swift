import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
  let pid = w[kCGWindowOwnerPID as String] as? Int ?? 0
  if CommandLine.arguments.count > 1, String(pid) != CommandLine.arguments[1] { continue }
  let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
  print(w[kCGWindowOwnerName as String] ?? "?", pid, w[kCGWindowNumber as String]!, w[kCGWindowLayer as String]!, b["X"]!, b["Y"]!, b["Width"]!, b["Height"]!, w[kCGWindowIsOnscreen as String] ?? "-", w[kCGWindowName as String] ?? "")
}
