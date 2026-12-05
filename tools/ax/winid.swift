import CoreGraphics
let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list {
  let owner = w[kCGWindowOwnerName as String] as? String ?? ""
  let layer = w[kCGWindowLayer as String] as? Int ?? 99
  let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
  if layer == 0 && (owner == "Claude Native" || owner == "Claude") {
    print(owner, w[kCGWindowNumber as String]!, b["X"]!, b["Y"]!, b["Width"]!, b["Height"]!, w[kCGWindowName as String] ?? "")
  }
}
