# quill

A minimal, fully local macOS meeting recorder + transcriber. One menu-bar
click records your mic and all system audio as two separate tracks; when you
stop, quill transcribes both on-device and writes a speaker-tagged transcript.
Nothing ever leaves the machine.

Named for the feather. Sibling of [parrot](https://github.com/digimata/parrot), same skeleton: single
Swift binary, menu-bar tray, no app bundle.

## Install

```sh
cd quill
swift build -c release
sudo cp .build/release/quill /usr/local/bin/quill
quill install --launch-at-login   # optional — runs in the background on login
```

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed.

## How to use

1. **Run it** (`quill` in a terminal, or the LaunchAgent).
2. **Click the feather in the menu bar → Start recording.** First use prompts
   for microphone and System Audio Recording permissions. While recording, the
   icon turns red with a running elapsed counter, and macOS shows the purple
   recording indicator.
3. **Click → Stop recording** when the meeting ends. Transcription starts
   automatically (the menu shows progress); a notification fires when the
   transcript is ready.

Each session lands in `~/Recordings/<yyyy.MM.dd-HHmm>/`:

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device, AAC) |
| `system.caf` | everything the Mac played — the other side of the call (AAC) |
| `meta.json` | start/end timestamps, duration, per-track start offsets |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `transcribe.log` | transcription progress/errors for this session |

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system is free two-party diarization — `me` vs `them` with no
speaker-identification model. CAF on purpose: unlike m4a, it needs no
finalization pass — if the process dies mid-meeting, everything already
written is still readable.

## Notifications

quill tells you, through macOS notifications:

- **Recording:** started (with the call name under `auto_record`), saved
  with its length, and a reminder every 2 hours of a recording still running.
- **Problems while recording:** the mic or system audio lost for more than
  10 seconds (and back), the mic recording only digital silence, less than
  2 GB of free disk at start.
- **Problems found at stop:** a track that holds much less audio than the
  session lasted ("Your mic recorded 0:07 of 1:06:37").
- **Problems found later:** a session interrupted by a crash or shutdown
  (saved and queued for transcription at the next launch), quill unable to
  read a browser's tabs to detect Google Meet, whisper unavailable so
  parakeet transcribes instead, and transcript ready or failed.

## Transcription

Built in, on-device, automatic. Two engines ship, selected by
`transcription.engine`:

**`parakeet`** (default) — Parakeet TDT 0.6B v3 via
[FluidAudio](https://github.com/FluidInference/FluidAudio)'s Core ML port,
roughly 20 seconds per hour of audio on Apple Silicon. Models (~600 MB)
download once on first transcription; `quill doctor` tells you whether they're
already cached so you're never downloading after an important meeting. Fast,
zero setup, and the right pick for English.

**`whisper`** — Whisper large-v3 via
[whisper.cpp](https://github.com/ggerganov/whisper.cpp). Use this for anything
that isn't English. Parakeet cannot be told what language it's hearing: the
`language:` hint FluidAudio exposes filters candidate tokens by Unicode
*script*, and Spanish and English are both Latin, so on Spanish speech parakeet
drifts into confident English nonsense with no knob to stop it. Whisper
conditions its decoder on a real language token and detects that language
itself, so alternating languages need no config change between meetings. The
cost is speed: ~7 minutes per hour-long track instead of ~11 seconds.

Whisper needs two things `quill doctor` will check for you:

```sh
brew install whisper-cpp
# into ~/.local/share/whisper-models/ :
#   ggml-large-v3.bin        huggingface.co/ggerganov/whisper.cpp
#   ggml-silero-v5.1.2.bin   huggingface.co/ggml-org/whisper-vad
```

The VAD model isn't optional in practice. Echo cancellation leaves the mic
track near-silent while the other person talks, and Whisper hallucinates
confident text into silence; VAD drops those stretches before decoding, and
feeds language detection real speech instead of a silent opening.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. Unfinished jobs resume
on next launch (the filesystem is the queue: a session with `meta.json` but no
`transcript.json` is pending). Failures append to the session's
`transcribe.log` and never block later jobs.

If whisper is configured but its binary or model is missing, quill warns on
stderr and falls back to parakeet rather than dropping the transcript.

## Config

Optional, at `~/.config/quill/config.json`:

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": {
    "enabled": true,
    "engine": "whisper",
    "language": "auto"
  },
  "auto_record": true,
  "on_stop": "my-hook"
}
```

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `transcription.engine` — `parakeet` (default) or `whisper`.
- `transcription.language` — whisper only. `auto` (default) detects per track;
  set `es` / `en` / … to force one. Forcing helps when a session opens with
  small talk in another language.
- `transcription.whisper_binary`, `transcription.whisper_model` — explicit
  paths, if yours live outside the locations above.
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default. **Warning:** on the built-in
  MacBook mic, quill's voice unit can leave the call app with a much quieter
  mic — the other side hears you very low. Keep it off if that happens;
  Bluetooth headsets such as AirPods are not affected.
- `auto_record` — start recording when a call starts and stop it 10 seconds
  after the call ends (default off). quill watches which processes read the
  mic: WhatsApp counts at once; a browser (Chrome, Brave, Edge, Safari) counts
  only when one of its tabs shows `meet.google.com`. quill reads the tab URLs
  through AppleScript, so the first Meet call prompts for the Automation
  permission per browser — if it was denied, enable quill in System Settings →
  Privacy & Security → Automation. Meet opens the mic on its pre-join screen,
  so the recording starts there; WhatsApp opens it while an outgoing call
  rings. A recording you start by hand is never stopped automatically, and a
  recording you stop by hand mid-call does not restart until the next call.
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript is written** (or right after recording if
  transcription is disabled). Wire it to whatever comes next: summarization,
  filing, indexing.

## CLI

```sh
quill                        # run the menu-bar daemon (^C to quit)
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill doctor                 # check permissions, recordings folder, models
quill install --launch-at-login
quill install --uninstall
```

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **AVAudioEngine** — mic capture
- **AVAudioFile** — streaming AAC encode into CAF
- **FluidAudio / Parakeet** — on-device Core ML transcription
- **whisper.cpp / Whisper large-v3** — optional multilingual transcription
- **NSStatusItem** — the whole UI

## Gotchas

- With `auto_record`, any site that uses the mic while a Meet tab is open in
  the same browser also starts a recording.
- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- When the mic route changes mid-recording (a call app opens its voice unit,
  a headset connects), macOS stops quill's mic capture. quill restarts it —
  and the system tap too, if its buffers stop — fills the gap with silence so
  both tracks stay aligned, and notifies you if a track stays gone for more
  than 10 seconds.
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- Parakeet v2 is English-only. Other languages will come with the Whisper
  engine.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when running as a LaunchAgent.
