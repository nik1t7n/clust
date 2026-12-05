@preconcurrency import AVFoundation
import SwiftUI

/// Dictation: the mic button and Cmd+D in every composer, "Dictate a reply" on a selection.
///
/// What Claude.app does (ion `c6faa370e` dictation port, `c3cc77624` composer, `c91441d19` reply
/// card, `shared-34` gate; extracted 18.21953.0, docs/re/14-dictation.md): tap to start, tap again
/// to finish ("Finish dictating"), states Starting / Listening / Finishing, the field shows
/// "Listening..." while empty, one owner at a time, a level meter from the mic RMS mapped from
/// -50..-20 dB to 0..1, interim text replaces the live tail and final text is appended, it stops
/// after one minute without words. Speech goes over a WebSocket to Anthropic's voice_stream
/// service, authorised with the account's sign-in.
///
/// What Clust does: the same states, strings, owner rule, level mapping and text merging, and
/// the same recogniser: the official `claude` CLI's voice mode (ClaudeVoice.swift says how and
/// why), so quality, speed and language handling are Claude's own. Clust's own microphone capture
/// only feeds the level meter.
@MainActor
final class Dictation: ObservableObject {
    static let shared = Dictation()

    enum Phase: Equatable { case idle, starting, listening, finishing }

    /// Where heard text goes: read the field once at start, then write base + heard text.
    struct Target {
        let id: String
        /// The session folder: the hidden `claude` runs there (a folder Claude Code already trusts).
        let cwd: String
        let get: () -> String
        let set: (String) -> Void
    }

    @Published private(set) var phase: Phase = .idle
    /// Recent mic levels, 0...1, newest last (the meter's bars).
    @Published private(set) var levels: [CGFloat] = Array(repeating: 0, count: Dictation.bars)
    @Published private(set) var owner: String?

    static let bars = 16

    private var target: Target?
    private var base = ""
    private var settled = ""
    private var interim = ""
    private var engine: SpeechEngine?
    private var audio: AudioSource?
    private var lastWords = Date()
    private var silenceTimer: Timer?
    private var levelTick = Date.distantPast

    func isActive(_ id: String) -> Bool { phase != .idle && owner == id }

    /// The mic button and Cmd+D: start, or finish when this target is the one listening.
    func toggle(_ t: Target) {
        if phase == .idle { start(t, source: MicSource()); return }
        if owner == t.id, phase == .listening || phase == .starting { finish() }
    }

    /// Escape while listening: stop recording now and keep everything the field shows. The words
    /// still being recognised are shown as interim text, and with Claude's voice mode most of an
    /// utterance stays interim until it ends, so dropping the interim tail (as before 2026-12-04)
    /// emptied the field ("на Escape убирает все").
    func cancel() {
        guard phase != .idle else { return }
        settled = Self.join(settled, interim)
        interim = ""
        write()
        teardown()
    }

    private func start(_ t: Target, source: AudioSource) {
        target = t
        owner = t.id
        let existing = t.get()
        base = existing.isEmpty || existing.hasSuffix(" ") || existing.hasSuffix("\n") ? existing : existing + " "
        settled = ""
        interim = ""
        phase = .starting
        levels = Array(repeating: 0, count: Self.bars)
        let engine: SpeechEngine = ClaudeVoiceEngine(cwd: t.cwd)
        self.engine = engine
        self.audio = source
        Task {
            do {
                try await engine.start { [weak self] text, final in
                    Task { @MainActor in self?.heard(text, final: final) }
                }
                // Clust's own capture drives only the level meter; claude records for the words.
                try source.start { [weak self] _, level in
                    Task { @MainActor in self?.level(level) }
                } onEnd: { [weak self] in
                    Task { @MainActor in self?.finish() }
                }
                guard self.owner == t.id else { return }
                phase = .listening
                lastWords = Date()
                silenceTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.checkSilence() }
                }
            } catch {
                fail(error)
            }
        }
    }

    /// Stop capturing, let the recogniser settle the last words, then go idle.
    func finish() {
        guard phase == .listening || phase == .starting else { return }
        phase = .finishing
        audio?.stop()
        let engine = self.engine
        Task {
            await engine?.finish()
            interim = ""
            write()
            teardown()
        }
    }

    private func heard(_ text: String, final: Bool) {
        guard phase != .idle else { return }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lastWords = Date() }
        if final {
            settled = Self.join(settled, text)
            interim = ""
        } else {
            interim = text
        }
        write()
    }

    private func write() {
        target?.set(base + Self.join(settled, interim))
    }

    private static func join(_ a: String, _ b: String) -> String {
        let b = b.trimmingCharacters(in: .whitespaces)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    private func level(_ v: Float) {
        // About 20 updates a second, so the meter moves without redrawing on every audio buffer.
        let now = Date()
        guard now.timeIntervalSince(levelTick) > 0.05, phase == .listening || phase == .starting else { return }
        levelTick = now
        levels.removeFirst()
        levels.append(CGFloat(v))
    }

    private func checkSilence() {
        guard phase == .listening, Date().timeIntervalSince(lastWords) > 60 else { return }
        finish()
        ToastCenter.shared.show("Dictation stopped because it heard no words for 1 minute.")
    }

    private func fail(_ error: Error) {
        let text = (error as? DictationError)?.message ?? "Couldn\u{2019}t start dictation. You can try again."
        ToastCenter.shared.show(text, error: true)
        teardown()
    }

    private func teardown() {
        audio?.stop()
        engine?.cancel()
        audio = nil
        engine = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        target = nil
        owner = nil
        phase = .idle
        levels = Array(repeating: 0, count: Self.bars)
    }

}

struct DictationError: Error { let message: String }

// MARK: - Recognisers

protocol SpeechEngine: AnyObject, Sendable {
    func start(onText: @escaping @Sendable (String, Bool) -> Void) async throws
    /// No more audio: wait for the last results.
    func finish() async
    func cancel()
}

// MARK: - Audio sources

protocol AudioSource: AnyObject {
    /// Delivers captured buffers with their level 0...1.
    func start(onBuffer: @escaping (AVAudioPCMBuffer, Float) -> Void, onEnd: @escaping () -> Void) throws
    func stop()
}

/// Level as Claude.app computes it: RMS in dB mapped from -50...-20 to 0...1.
func dictationLevel(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
    var sum: Float = 0
    for i in 0..<Int(buffer.frameLength) { sum += ch[i] * ch[i] }
    let rms = sqrt(sum / Float(buffer.frameLength))
    let db = 20 * log10(max(rms, 1e-7))
    return min(1, max(0, (db + 50) / 30))
}

/// The microphone, through AVAudioEngine's input node.
final class MicSource: AudioSource {
    private let engine = AVAudioEngine()

    func start(onBuffer: @escaping (AVAudioPCMBuffer, Float) -> Void, onEnd: @escaping () -> Void) throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            throw DictationError(message: "Clust isn\u{2019}t allowed to use the microphone. Allow it in System Settings \u{203A} Privacy & Security \u{203A} Microphone, then try again.")
        default: break
        }
        let input = engine.inputNode
        let hw = input.outputFormat(forBus: 0)
        guard hw.channelCount > 0, hw.sampleRate > 0 else {
            throw DictationError(message: "No microphone was found.")
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: hw) { buf, _ in
            onBuffer(buf, dictationLevel(buf))
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0)
            throw DictationError(message: "Microphone is in use by another application")
        }
    }

    func stop() {
        guard engine.isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

// MARK: - Views

/// The mic button of a composer: Dictate, Starting, Finish dictating (filled, accent), Finishing.
struct DictationButton: View {
    let target: () -> Dictation.Target
    let id: String
    @ObservedObject private var dict = Dictation.shared

    var body: some View {
        let mine = dict.owner == id
        let phase = mine ? dict.phase : .idle
        Button(action: { dict.toggle(target()) }) {
            ZStack {
                if phase == .starting || phase == .finishing {
                    ProgressView().controlSize(.small).scaleEffect(0.7)
                } else {
                    ClaudeIcon(glyph: phase == .listening ? .microphoneFilled : .microphone, px: 16, fallback: phase == .listening ? "mic.fill" : "mic")
                        .foregroundStyle(phase == .listening ? DT.C.cdsTextAccent : ClaudeTheme.textSecondary.opacity(0.85))
                }
            }
            .frame(width: 28.z, height: 28.z)
            .background(
                RoundedRectangle(cornerRadius: 7.z, style: .continuous)
                    .fill(phase == .listening ? DT.C.cdsTextAccent.opacity(0.14) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.claudeGhost)
        .disabled(dict.phase != .idle && !mine)
        .claudeTooltip(label(phase), shortcut: "\u{2318}D")
        .accessibilityLabel(label(phase))
    }

    private func label(_ p: Dictation.Phase) -> String {
        switch p {
        case .idle: return "Dictate"
        case .starting: return "Starting dictation\u{2026}"
        case .listening: return "Finish dictating"
        case .finishing: return "Finishing dictation\u{2026}"
        }
    }
}

/// The level meter shown while listening: the last levels as thin rounded bars.
struct DictationMeter: View {
    let id: String
    @ObservedObject private var dict = Dictation.shared

    var body: some View {
        if dict.owner == id, dict.phase == .listening {
            HStack(alignment: .center, spacing: 3.z) {
                ForEach(Array(dict.levels.enumerated()), id: \.offset) { _, v in
                    Capsule()
                        .fill(ClaudeTheme.textSecondary)
                        .frame(width: 2.z, height: 3.z + 13.z * v)
                }
            }
            .frame(height: 16.z)
            .animation(.linear(duration: 0.05), value: dict.levels)
            .accessibilityLabel("Listening")
        }
    }
}
