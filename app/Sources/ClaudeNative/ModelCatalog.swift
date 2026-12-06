import Foundation

// MARK: - Server model catalog, read from Claude.app's own on-disk cache
//
// Claude.app builds its model picker from the claude.ai catalog
// `/api/organizations/{org}/model_selector/{surface}` (bootstrap field `model_selector_config`):
// sections, badges ("CVP: Defense Access" in rows, "CVP" next to the model name), effort option
// labels, the fast mode toggle. None of that is in the CLI, and it differs per account.
//
// The clone must not call that endpoint (it needs the account session, which this app never
// touches). Claude.app however persists its React Query cache to IndexedDB
// (`https_claude.ai_0.indexeddb.blob`), and that cache holds the catalog. This file reads it:
// file = Blink wrapper `ff 11 02`, a Snappy raw stream, then a V8 structured-clone stream
// (version 0x10..0x15 behind Blink's own `ff 15 fe <trailer>` header). We decode that
// generically (no field is looked up by position) and read only the `model_selector_config`
// entry for the Claude Code desktop surface (`ccd`). Nothing else in the cache is kept, and no
// cookies, tokens or account settings are read.
//
// If the cache is missing or the format changes the loader returns nil and the picker falls back
// to the CLI `initialize.models` list (no badges), so the clone degrades instead of breaking.

struct CatalogBadge: Equatable, Sendable {
    let message: String
    let variant: String
}

struct CatalogEffort: Equatable, Sendable {
    let id: String
    let name: String
    let badge: CatalogBadge?
    let tooltip: String?
}

struct CatalogModel: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let section: String
    let quickSelect: Bool
    let badge: CatalogBadge?
    let selectorBadge: CatalogBadge?
    let fastModeName: String?
    let effortOptions: [CatalogEffort]
    let notice: String?
    let disabledReason: String?
    /// Context window in tokens, when the entry says (a `[1m]` id is the 1M-context variant).
    let contextWindow: Int?
}

struct ModelCatalog: Equatable, Sendable {
    let surface: String
    let models: [CatalogModel]
    /// Alias ("opus") to the model id it currently means on this surface.
    let aliasTargets: [String: String]
}

enum ModelCatalogLoader {
    static let surface = "ccd"

    static var blobRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/IndexedDB/https_claude.ai_0.indexeddb.blob")
    }

    /// Newest cache blob that holds the catalog, decoded. Runs file IO: call off the main thread.
    static func load() -> ModelCatalog? {
        guard let en = FileManager.default.enumerator(
            at: blobRoot, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return nil }
        var files: [(URL, Date)] = []
        for case let url as URL in en {
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let size = v.fileSize, size > 8_000, size < 12_000_000 else { continue }
            files.append((url, v.contentModificationDate ?? .distantPast))
        }
        for (url, _) in files.sorted(by: { $0.1 > $1.1 }) {
            guard let data = try? Data(contentsOf: url), data.count > 3,
                  data[0] == 0xff, data[2] == 0x02,
                  let raw = Snappy.decompress(Array(data), from: 3),
                  raw.range(of: Array("model_selector_config".utf8)) != nil,
                  var reader = V8Reader(raw), let tree = reader.readRoot() else { continue }
            if let cat = extract(tree) { return cat }
        }
        return nil
    }

    /// Finds `model_selector_config` anywhere in the tree (the query-key position can change).
    static func extract(_ root: Any) -> ModelCatalog? {
        guard let cfg = findKey("model_selector_config", in: root, depth: 0) else { return nil }
        let surfaces: [[String: Any]]
        if let d = cfg as? [String: Any] {
            surfaces = d.keys.sorted { (Int($0) ?? 0) < (Int($1) ?? 0) }.compactMap { d[$0] as? [String: Any] }
        } else if let a = cfg as? [Any] {
            surfaces = a.compactMap { $0 as? [String: Any] }
        } else { return nil }
        guard let s = surfaces.first(where: { ($0["id"] as? String) == surface }) else { return nil }
        let models = (s["models"] as? [Any] ?? []).compactMap { ($0 as? [String: Any]).flatMap(parseModel) }
        guard !models.isEmpty else { return nil }
        var alias: [String: String] = [:]
        if let t = s["provider_alias_targets"] as? [String: Any] {
            for (k, v) in t { if let d = (v as? [String: Any])?["default"] as? String { alias[k] = d } }
        }
        return ModelCatalog(surface: surface, models: models, aliasTargets: alias)
    }

    private static func findKey(_ key: String, in node: Any, depth: Int) -> Any? {
        if depth > 8 { return nil }
        if let d = node as? [String: Any] {
            if let v = d[key] { return v }
            for v in d.values { if let r = findKey(key, in: v, depth: depth + 1) { return r } }
        } else if let a = node as? [Any] {
            for v in a { if let r = findKey(key, in: v, depth: depth + 1) { return r } }
        }
        return nil
    }

    private static func badge(_ v: Any?) -> CatalogBadge? {
        guard let d = v as? [String: Any], let m = d["message"] as? String, !m.isEmpty else { return nil }
        return CatalogBadge(message: m, variant: d["variant"] as? String ?? "neutral")
    }

    private static func parseModel(_ d: [String: Any]) -> CatalogModel? {
        guard let id = d["id"] as? String, let name = d["name"] as? String else { return nil }
        var efforts: [CatalogEffort] = []
        if let th = d["thinking"] as? [String: Any], let opts = th["effort_options"] as? [Any] {
            for o in opts {
                guard let od = o as? [String: Any], let oid = od["id"] as? String else { continue }
                efforts.append(CatalogEffort(
                    id: oid, name: od["name"] as? String ?? oid, badge: badge(od["badge"]),
                    tooltip: (od["tooltip"] as? [String: Any])?["content"] as? String))
            }
        }
        let fast = (d["fast_mode"] as? [String: Any])?["name"] as? String
        return CatalogModel(
            id: id, name: name, section: d["section"] as? String ?? "main",
            quickSelect: d["quick_select"] as? Bool ?? false,
            badge: badge(d["badge"]), selectorBadge: badge(d["selector_badge"]),
            fastModeName: fast, effortOptions: efforts,
            notice: (d["notice"] as? [String: Any])?["text"] as? String,
            disabledReason: d["disabled_reason"] as? String,
            contextWindow: (d["context_window"] as? Int) ?? (d["context_window"] as? Double).map { Int($0) })
    }
}

// MARK: - Snappy (raw format, as written by Blink for IndexedDB values)

enum Snappy {
    static func decompress(_ b: [UInt8], from start: Int) -> [UInt8]? {
        var i = start
        func varint() -> Int? {
            var r = 0, s = 0
            while i < b.count {
                let c = Int(b[i]); i += 1
                r |= (c & 0x7f) << s; s += 7
                if c & 0x80 == 0 { return r }
                if s > 35 { return nil }
            }
            return nil
        }
        guard let total = varint(), total < 64_000_000 else { return nil }
        var out = [UInt8](); out.reserveCapacity(total)
        while i < b.count && out.count < total {
            let t = Int(b[i]); i += 1
            let kind = t & 3
            if kind == 0 {
                var len = t >> 2
                if len >= 60 {
                    let nb = len - 59
                    guard i + nb <= b.count else { return nil }
                    len = 0
                    for k in 0..<nb { len |= Int(b[i + k]) << (8 * k) }
                    i += nb
                }
                len += 1
                guard i + len <= b.count else { return nil }
                out.append(contentsOf: b[i..<(i + len)]); i += len
            } else {
                var len = 0, off = 0
                switch kind {
                case 1:
                    guard i < b.count else { return nil }
                    len = ((t >> 2) & 7) + 4; off = ((t >> 5) << 8) | Int(b[i]); i += 1
                case 2:
                    guard i + 2 <= b.count else { return nil }
                    len = (t >> 2) + 1; off = Int(b[i]) | Int(b[i + 1]) << 8; i += 2
                default:
                    guard i + 4 <= b.count else { return nil }
                    len = (t >> 2) + 1
                    off = Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
                    i += 4
                }
                guard off > 0, off <= out.count else { return nil }
                for _ in 0..<len { out.append(out[out.count - off]) }
            }
        }
        return out.count == total ? out : nil
    }
}

private extension Array where Element == UInt8 {
    func range(of needle: [UInt8]) -> Range<Int>? {
        guard !needle.isEmpty, count >= needle.count else { return nil }
        let first = needle[0]
        var i = 0
        let last = count - needle.count
        while i <= last {
            if self[i] == first {
                var j = 1
                while j < needle.count && self[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i..<(i + needle.count) }
            }
            i += 1
        }
        return nil
    }
}

// MARK: - V8 ValueDeserializer (the subset the query cache uses)

struct V8Reader {
    private let b: [UInt8]
    private var i = 0
    private var objs: [Any] = []

    init?(_ bytes: [UInt8]) {
        b = bytes
        // Blink header `ff <ver>` [`fe` + 12 byte trailer offset] then the V8 header `ff <ver>`.
        guard b.count > 4, b[0] == 0xff else { return nil }
        i = 1
        _ = try? varint()
        if i < b.count, b[i] == 0xfe { i += 13 }
        guard i < b.count, b[i] == 0xff else { return nil }
        i += 1
        _ = try? varint()
    }

    struct Fail: Error {}

    mutating func readRoot() -> Any? { try? read() }

    private mutating func varint() throws -> Int {
        var r = 0, s = 0
        while true {
            guard i < b.count else { throw Fail() }
            let c = Int(b[i]); i += 1
            r |= (c & 0x7f) << s; s += 7
            if c & 0x80 == 0 { return r }
            if s > 63 { throw Fail() }
        }
    }

    private mutating func skipPadding() { while i < b.count && b[i] == 0 { i += 1 } }

    private mutating func str(_ enc: String.Encoding) throws -> String {
        let n = try varint()
        guard n >= 0, i + n <= b.count else { throw Fail() }
        let s = String(bytes: b[i..<(i + n)], encoding: enc) ?? ""
        i += n
        return s
    }

    private mutating func read() throws -> Any {
        skipPadding()
        guard i < b.count else { throw Fail() }
        let t = b[i]; i += 1
        switch t {
        case 0x22: return try str(.isoLatin1)           // '"' one-byte string
        case 0x53: return try str(.utf8)                // 'S' utf8 string
        case 0x63: return try str(.utf16LittleEndian)   // 'c' two-byte string
        case 0x49:                                       // 'I' zigzag smi
            let v = try varint(); return (v >> 1) ^ -(v & 1)
        case 0x55: return try varint()                   // 'U'
        case 0x4e:                                       // 'N' double
            guard i + 8 <= b.count else { throw Fail() }
            var bits: UInt64 = 0
            for k in 0..<8 { bits |= UInt64(b[i + k]) << (8 * UInt64(k)) }
            i += 8
            return Double(bitPattern: bits)
        case 0x44:                                       // 'D' date
            guard i + 8 <= b.count else { throw Fail() }
            i += 8; objs.append(NSNull()); return NSNull()
        case 0x54: return true
        case 0x46: return false
        case 0x5f, 0x30, 0x2d: return NSNull()           // undefined, null, hole
        case 0x5e:                                       // '^' back reference
            let idx = try varint()
            guard idx < objs.count else { throw Fail() }
            return objs[idx]
        case 0x6f:                                       // 'o' object
            let slot = objs.count; objs.append(NSNull())
            var o: [String: Any] = [:]
            while true {
                skipPadding()
                guard i < b.count else { throw Fail() }
                if b[i] == 0x7b { i += 1; _ = try varint(); break }  // '{'
                let k = try read()
                let key = (k as? String) ?? String(describing: k)
                o[key] = try read()
            }
            objs[slot] = o
            return o
        case 0x41:                                       // 'A' dense array
            let n = try varint()
            let slot = objs.count; objs.append(NSNull())
            var a: [Any] = []
            for _ in 0..<n { a.append(try read()) }
            while true {
                skipPadding()
                guard i < b.count else { throw Fail() }
                if b[i] == 0x24 || b[i] == 0x40 { i += 1; _ = try varint(); _ = try varint(); break }
                _ = try read(); a.append(try read())
            }
            objs[slot] = a
            return a
        case 0x61:                                       // 'a' sparse array
            _ = try varint()
            let slot = objs.count; objs.append(NSNull())
            var o: [String: Any] = [:]
            while true {
                skipPadding()
                guard i < b.count else { throw Fail() }
                if b[i] == 0x40 || b[i] == 0x24 { i += 1; _ = try varint(); _ = try varint(); break }
                let k = try read()
                o[String(describing: k)] = try read()
            }
            objs[slot] = o
            return o
        default: throw Fail()
        }
    }
}
