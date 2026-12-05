import Combine
import SwiftUI
import Foundation

/// Live text of streaming blocks, kept outside `AppState.tabs`.
///
/// Why (2026-12-04, docs/perf/feed-engine-bakeoff.md): every token used to append to a block inside
/// the one published `tabs` array, so each token re-evaluated the whole window (sidebar, composer,
/// the feed and the rows of every message); sampling showed that as about 90% of the streaming
/// cost. Now a token that extends an existing block lands here, and only the feed observes this
/// store. The next event that is not a delta writes the text into the tab in one change.
@MainActor
final class StreamText: ObservableObject {
    static let shared = StreamText()

    /// Text that continues a tab's block whose own text is `base` UTF-8 bytes long. If the block
    /// changed underneath (cleared, replaced, reloaded), the length no longer matches and the
    /// extra is ignored, so stale text never attaches to another block.
    struct Extra { var base: Int; var text: String }

    @Published private(set) var revision = 0
    private var extras: [String: [Int: Extra]] = [:]  // tab id -> block index

    func append(tabId: String, block: Int, base: Int, _ text: String) {
        if var e = extras[tabId]?[block], e.base == base {
            e.text += text
            extras[tabId]?[block] = e
        } else {
            extras[tabId, default: [:]][block] = Extra(base: base, text: text)
        }
        revision &+= 1
    }

    /// The tab's blocks with the live text applied.
    func merged(tabId: String, _ blocks: [StreamingBlockSnapshot]) -> [StreamingBlockSnapshot] {
        guard let ex = extras[tabId], !ex.isEmpty else { return blocks }
        return blocks.map { b in
            guard let e = ex[b.blockIndex], e.base == b.text.utf8.count else { return b }
            var m = b
            m.text += e.text
            return m
        }
    }

    /// Notifies live feed subscribers (AppKitFeedEngine and LiveFeedRows) when a tab's transcript
    /// mutates in place inside `TranscriptBox` without touching `AppState.tabs`.
    func bumpTranscript() { revision &+= 1 }

    /// Hands all live text over (to be written into the tabs) and empties the store.
    func drain() -> [String: [Int: Extra]] {
        let e = extras
        extras = [:]
        return e
    }
}

/// The feed rows of a tab. `observe`: re-evaluate on every token (SwiftUI feed); the AppKit feed
/// reads the live rows itself, so SwiftUI stays out of streaming entirely.
struct FeedRowsHost<Content: View>: View {
    let tab: OpenTab
    let viewMode: TranscriptViewMode
    let observe: Bool
    let content: ([FeedRowItem]) -> Content

    init(tab: OpenTab, viewMode: TranscriptViewMode, observe: Bool, @ViewBuilder content: @escaping ([FeedRowItem]) -> Content) {
        self.tab = tab
        self.viewMode = viewMode
        self.observe = observe
        self.content = content
    }

    var body: some View {
        if observe {
            LiveFeedRows(tab: tab, viewMode: viewMode, content: content)
        } else {
            content(UnreadLine.shared.apply(FeedRowsCache.shared.rows(tabId: tab.id, messages: tab.messages,
                                              streaming: StreamText.shared.merged(tabId: tab.id, tab.streamingBlocks),
                                              viewMode: viewMode).rows, session: tab.sessionId ?? tab.id))
        }
    }
}

/// The feed rows of a tab with the live streaming text: the one view that observes StreamText,
/// so a token re-evaluates the feed and nothing around it.
struct LiveFeedRows<Content: View>: View {
    let tab: OpenTab
    let viewMode: TranscriptViewMode
    let content: ([FeedRowItem]) -> Content
    @ObservedObject private var live = StreamText.shared

    init(tab: OpenTab, viewMode: TranscriptViewMode, @ViewBuilder content: @escaping ([FeedRowItem]) -> Content) {
        self.tab = tab
        self.viewMode = viewMode
        self.content = content
    }

    var body: some View {
        let streaming = live.merged(tabId: tab.id, tab.streamingBlocks)
        // Cached: rebuilt only when the transcript changes; a growing last text block only
        // rebuilds that block's rows.
        let feed = FeedRowsCache.shared.rows(tabId: tab.id, messages: tab.messages, streaming: streaming, viewMode: viewMode)
        content(UnreadLine.shared.apply(feed.rows, session: tab.sessionId ?? tab.id))
    }
}
