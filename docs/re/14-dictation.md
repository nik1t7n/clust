# Dictation and the selection pill (2026-12-03)

## What Claude.app does (18.21953.0)

- Dictation records in the renderer and streams audio over a WebSocket to Anthropic's
  `/api/ws/speech_to_text/voice_stream` (provider deepgram-nova3, endpointing 300 ms, utterance end
  1000 ms, interim results forwarded). Messages: KeepAlive every 4 s, CloseStream; server sends
  TranscriptInterim, TranscriptText, TranscriptEndpoint, TranscriptStreamEnd, errors. Auth is the
  account sign-in.
- UI: tap to start, tap again to finish. Labels "Dictate", "Starting dictation...", "Finish
  dictating" (MicrophoneFilled), "Finishing dictation...". The field shows "Listening..." while it
  listens. One owner at a time (`c6faa370e` dictation port). Level meter from mic RMS mapped
  -50..-20 dB to 0..1. Stops after one minute without words. Cmd+D. Escape cancels.
- Places: main composer (`c3cc77624`), selection reply card "Dictate a reply" (`c91441d19`),
  comment fields, artifact frames.
- Selection toolbar (`cc43287c9` `Zo`): "Ask in side chat" opens the side chat with the selection
  (up to 1500 chars) as context; "Quote" quotes it for a reply.
- The `claude` CLI 2.1.308 has the same client (`voice_stream`, linear16 16 kHz, native audio
  module, SoX fallback) behind its terminal voice mode: settings `voice.enabled`, `voice.mode`
  hold|tap, `voice.autoSubmit`; key binding `space: voice:pushToTalk`; interim text is written into
  the prompt line.

## What Clust does

- Recogniser: the official CLI's voice mode (owner's decision 2026-12-03: same service and
  quality as Claude, and Clust never reads the account token). `ClaudeVoice.swift` keeps one hidden
  `claude` in a pseudo-terminal in the session folder (`--settings` with voice hold mode and no
  auto-submit, so the owner's settings file is untouched; `--strict-mcp-config`,
  `--disable-slash-commands`), answers the terminal queries Ink waits for (DA1, XTVERSION, kitty
  keyboard), renders the screen with a small VT parser that tracks faint cells (the placeholder),
  holds Space by sending it every 35 ms while listening, and reads the prompt line as the live
  transcript. Nothing is submitted; the prompt is cleared after each dictation. The hidden CLI
  stops after 10 idle minutes, on quit, and an orphan from a crash is reaped on the next start.
- UI (`Dictation.swift`): Claude.app's states, labels, owner rule, level mapping, one-minute
  silence stop, Escape. Clust's own mic capture only drives the level meter.
- Places: main composer (button, Cmd+D, "Listening..." placeholder, meter left of the model
  picker), side chat composer, selection pill "Dictate a reply" (quotes the selection into the
  composer, then dictates there).
- Selection pill: moved into a child panel (`SelectionPillPanel`). Drawn by SwiftUI over the
  feed, it had no view of its own for hit testing: clicks went to the prose text view underneath
  (new empty selection, pill gone) or to the dismiss monitor, so its buttons never fired.

Rejected: calling `voice_stream` directly (needs the account token); Apple on-device speech
(SpeechAnalyzer / SFSpeechRecognizer: built first, removed, worse than Claude's recogniser).

## Verified

- Test copy: `select` + `pillclick` hooks: Quote put the selection into the composer, Ask in side
  chat opened the side chat with it.
- `voiceprobe` hook: hidden claude ready in 0.5-0.8 s cold, 0 s warm; typed text read back from
  the prompt line; prompt cleared; orphan reaped after a killed copy.
- Not verified by the agent: real speech (needs the microphone and its permission prompt).
