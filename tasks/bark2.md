# Bark2: PRD

Bark2 is Bark rebuilt from zero on macOS: push-to-talk dictation plus meeting
notes, both transcribed on the Mac, with the best Swedish accuracy available.
Meetings land in hq, where an agent turns them into notes and tasks. Goal: a
dictation app as good as Wispr Flow and a notetaker that replaces Granola for
a Swedish team.

Decisions locked with Erik (2026-10-12):
- Mac only, native Swift 6. Windows is rebuilt separately later (likely Rust).
  The two share no code; the contract is the hq API plus shared test fixtures.
- Meeting capture is IN (we are building the Granola replacement, no Granola test).
- Rebuild, not patch. Today's code is a reference for hard-won lessons, never
  a source to port.

## Problems to solve

Every problem today's Bark solves must be solved at least as well.

| # | Problem | Who | Today |
|---|---------|-----|-------|
| D1 | Hold a key anywhere, speak, text lands at the cursor | everyone | yes |
| D2 | Swedish and English accuracy, no compromise (the hard constraint) | Erik, team | yes, dual model |
| D3 | Little wait between speaking and seeing text | everyone | weak (one-shot decode at release, experimental chunker loses context) |
| D4 | Never invent text ("Thank you." on silence) | everyone | yes, energy gate |
| D5 | Works with any mic: multichannel interfaces, Bluetooth, hot-swaps, dead or quiet input explained | everyone | yes |
| D6 | Dictated text never touches disk; clipboard left as it was | everyone | yes, clipboard dance |
| D7 | Domain words right (Leadfabriken, CPL, client names) | Erik | weak (post-hoc replacements) |
| D8 | Install, permissions, updates without fuss; survives ANE hangs on some chips | everyone | yes |
| D9 | Feedback that reads at a glance: pill or notch, sounds | everyone | yes |
| M1 | Record a meeting with no bot, Me and Them never mixed | Erik, team | no |
| M2 | Who said what, with names | Erik, team | no |
| M3 | Swedish meeting accuracy (names, terms) | Erik, team | no |
| M4 | The routine: notes happen without remembering to take them | Erik | no (his stated gap 2026-10-10) |
| M5 | Your own notes kept apart from what the agent adds | Erik | no |
| M6 | Meetings become hq records tied to a client; action items become draft tasks | Erik | no |
| M7 | Ask across meetings ("what did we agree with Tegen") | Erik, Claude | no |

## Architecture

### Shape
- One Swift package, `BarkKit`, holding all logic, testable with `swift test`
  and no app host. A thin app target holds AppKit/SwiftUI only.
- Modules inside BarkKit: `Core` (pure rules: language routing decision, text
  clean-up, stream agreement, settings model), `Engine` (ASR, VAD, diarization
  wrappers), `Capture` (mic, process tap), `Store` (meetings on disk), `HQ`
  (API client).
- macOS 26 floor (Erik 2026-07-20: back-compat not a concern; this Mac is 27.0.1).
- Same identity as Bark: bundle ID `se.lab37.bark.mac`, same Sparkle feed and
  Developer ID, so existing users update into Bark2. Ships as Bark 1.0.
- Every dependency pinned to an exact version.

### Dictation
Re-decided on measurement 2026-10-12 (S1, S1d, S1e, S8); the spike sections
below hold the numbers.
- Engine: our own Whisper on Apple's mlx-swift (S8), not WhisperKit/CoreML.
  Same weights decode 3x faster (15 ms vs 45 ms per token) at equal or better
  WER, and owning the decode loop puts every past landmine (no-speech token,
  first-token threshold, timestamps) in our code. No WhisperKit, no CoreML,
  no ANE in the app; the ANE-wedge self-heal and the 239 s first compile go
  away with them.
- Models: kb-whisper-large for Swedish, whisper-large-v3 for everything
  else, MLX safetensors, 8-bit (group 64) by default: P1a's pipeline gate
  gave the same WER as fp16 on every set at half the memory.
- Tokenizer: our own, read from tokenizer.json (vocab id lookups and the
  GPT-2 byte decode S8 already uses). The vendored swift-transformers
  tokenizer mis-encodes KB (S8 landmine) and is the only reason the engine
  needs WhisperKit.
- Decode policy (S1b, S1e): forced language, no timestamps, no conditioning
  on earlier text, mlx_whisper's fallback ladder and thresholds; the
  no-speech token is allowed on audio of 1 s or more and a decode that opens
  with it is empty; under 1 s it is suppressed.
- Routing rule carried over as a pure, tested function: KB only on an explicit
  user language or a fresh detection on THIS audio of at least 1 s and 0.85
  confidence. Detection runs on the general model (first decoder step over
  the language tokens). A remembered language may prefill the general model,
  never route.
- Streaming (S1): Silero v6 (FluidAudio, threshold 0.5, 0.5 s pause) closes
  segments while the key is held; each closed segment is decoded at once,
  unprompted; release decodes only the open tail. Segments start 0.3 s before
  the chunk that crossed the threshold, and a segment under 1 s joins its
  neighbour instead of being decoded alone (P1a). Prompting and the confirm
  loop were rejected (slower, no accuracy gain); a short length cap was
  rejected (doubles Swedish WER, S1d). Segments stay under 30 s: an open
  segment that reaches 28 s is cut at the longest pause in its last 3 s.
- Language per dictation: decided on the first 1 s or more of speech and
  pinned for that dictation; shorter earlier segments wait for it. If the key
  is released first, it is decided on all the audio.
- D3 target (revised, S1e): release-to-paste p50 under 1.0 s and p95 under
  1.5 s for a 10 s dictation on the M5 Pro. One-shot MLX alone measures
  0.63 / 0.80 s on fleurs-sv.
- Speech gate: Silero (S3). No speech segment means nothing is pasted.
- Live preview: dropped. S2 is not needed; D3 is met without it.
- Vocabulary (hypothesis): prompt the model with names and terms pulled from
  hq. Spike S6; risk is the model inserting prompt words that were not said.
- Insertion: ⌘V with clipboard restore stays primary (ConcealedType marker,
  150 ms restore, never restore if changeCount moved), the V key resolved from
  the current keyboard layout. AX insert becomes primary per app only after a
  matrix passes (Slack, Chrome, Notion, Terminal, Teams, Mail, Xcode).
- Models live in `~/Library/Application Support/Bark/Models`, downloaded with
  checksums from a manifest. Never `~/Documents`.
- Swedish model on by default only when the user's languages include Swedish.
- Dev builds use bundle ID `se.lab37.bark.mac.dev` so they run beside the
  shipping Bark; release builds keep `se.lab37.bark.mac`.

### Meetings
- Three modes (proposed, Erik to confirm in-person scope):
  - call: Core Audio process tap on the call app (system audio = Them) plus
    the mic (= Me), two streams, never mixed;
  - in person: mic only, diarization on the mic stream, no Me/Them;
  - hybrid (room plus remote): both streams diarized, Me = dominant mic
    speaker, confirmed by the user.
- Echo cancellation on the mic for laptop speakers (spike S4).
- Transcription: final-quality decode of VAD-closed segments DURING the
  meeting (the S1 mechanism), so stop is near-instant and there is no second
  pass. No volatile live pass for meetings.
- Language is explicit when the meeting is armed (default: last meeting, later
  the client's language from hq); Auto is a choice, not the default. This uses
  the routing rule's explicit-language branch, so short segments of a Swedish
  meeting still go to KB.
- Speakers: diarization after the meeting is done (S5: pyannote community-1
  through FluidAudio's offline pipeline, models bundled); a call's mic is Me,
  never diarized. The user names a speaker with one click; when the meeting
  has a calendar event, its invitees are the one-click choices.
- Calendar (Erik 2026-10-18: yes, Google only, never Apple Calendar): Bark
  talks to the Google Calendar API itself, read-only, one sign-in and nothing
  to fill in. At meeting start (and 2 and 6 min in, for a meeting started
  early) it fetches the events 3 h back to 1 h ahead on the calendars the user
  shows in Google Calendar and keeps the one the meeting is in (CalendarMatch:
  timed, not declined, free time only with other people, from 10 min before
  start to the end; a conference link that fits the recorded app wins, then
  events with other people, then the closest start). The event names an
  untitled meeting, its invitees show on the meeting line and go to hq as
  `calendar_event`. The call offer shows the event's title when the calendar
  answers within 3 s. Nothing else is read or kept. The app ships only a
  public client id (iOS-type client: PKCE, no secret); the refresh token
  lives in the Keychain.
- Detect and offer: on the audio signal alone. A known call app or a browser
  holding the mic is offered at once; any other app holding the mic and
  playing audio on two polls 5 s apart is offered too (Bark, macOS services,
  dictation apps and audio tools never). Tapping a browser captures every
  tab, and the UI says so. Never auto-records.
- Durability (losing a client meeting is the worst failure):
  - audio appended to disk per stream as captured, never held in RAM;
  - segments committed to SQLite as they are decoded;
  - an unfinished meeting found on relaunch is offered to finish;
  - a power assertion is held while recording; on wake, capture is rebuilt
    and a gap marker written;
  - the push to hq is a durable queue; the local record stays until hq
    acknowledges; deleting a meeting in hq deletes it on the Mac.
  Each of these is a test.
- Budget (spike S7): a 90-minute two-stream meeting on the M5 Pro and on the
  slowest team Mac, on battery. Targets: final transcript within 2 minutes of
  stop, app responsive throughout; ANE/CPU load, thermal state, battery drain
  and peak memory recorded.
- Notebook (Erik 2026-10-16: flawless, Granola level or better): one window,
  recent meetings in a sidebar grouped like Apple Notes, each meeting a page
  with an editable title, the date and invitees, the user's notes (plain
  Markdown stored as typed, styled live: headings, bullets, checkboxes) and the
  transcript folded under them; narrow, it sits beside a call. The notes are
  the user's own, kept apart from anything hq's agent writes. Rule agreed:
  Bark owns the notes until hq has meeting pages; then hq is their home and
  Bark shows them read-only with an Open in hq button.
- Store: SQLite on the Mac (meetings, segments, speakers, notes). Audio kept
  locally for a retention period Erik picks, so a better model can re-run it.
- Dictation's "never on disk" invariant stays scoped to dictation.

### hq
- Bark to hq: authenticated HTTPS API, per-device token in the Keychain.
  Push: finished meeting (transcript segments, speakers, user notes, the
  matched calendar event with its invitees). Pull: vocabulary (S6 says not
  yet: prompting costs WER on read speech; revisit with Erik's own clips).
- hq to agents: hq serves MCP tools over meetings (search, get, action items)
  for Claude and teammates.
- On arrival, hq's agent writes the summary, links the client and proposes
  draft tasks. Bark ships no LLM, so the on-device claim stays true.
- The hq endpoint setting is EMPTY by default; the public app never phones home.
- Which hq receives meetings is open (current hq or the LAB hq rebuild).
  Blocks phase P3 only.

## Lessons that become tests

Each one bit Bark once. Each gets a test or an eval case.
- Clips under 1 s must decode (WhisperKit needed `windowClipTime = 0`;
  the MLX engine pads like mlx_whisper): short08 sets in the gate.
- A name as the first word must not end the decode empty (WhisperKit's
  `firstTokenLogProbThreshold`; the MLX engine has no such cut-off): an eval
  case with names first.
- Language detection is its own decoder step on the general model, never a
  decode option.
- Whisper says "Thank you." on silence at noSpeechProb 0.00, and KB says
  "Tack!" or "Musik" when its no-speech token is suppressed (S1e): the
  no-speech policy plus the Silero gate; noise sets must stay at 0 words.
- The tokenizer must not come from `encode()` for KB (prefix-space bug, S8),
  and a language code that is not in the vocab must fail loudly.
- Warmup must decode real silence and bypass the speech gate.
- KB-Whisper translates English into Swedish; routing needs fresh evidence.
- AVAudioConverter downmixes multichannel interfaces to digital zero.
- Loopback channels on an interface must not win channel selection.
- Event taps get disabled by the system and must be re-enabled.
- (WhisperKit era) The ANE decoder wedged on M1 and M2 Max and the first KB
  load was a ~239 s compile. Both go away with MLX; what remains: the first
  decode after install compiles Metal shaders (~4 s, S8), so warm up at launch.
- Capitalisation must not fire after abbreviations (bl.a., t.ex., e.g.); this
  is a live bug in today's app.
- A key release can be swallowed (screen lock, secure input, a disabled tap):
  hard stop at the max duration, re-check key state when the tap re-enables.
- Holds under 200 ms are accidental taps.
- A revoked mic grant feeds digital silence (dead input, explain it); a
  Bluetooth device with zero callbacks is transient (retry), not dead.
- Right Option is isolated from left by the device-specific flag mask.
- Clipboard: wait 150 ms before restoring (Electron), never restore if the
  changeCount moved, mark dictation with org.nspasteboard.ConcealedType or
  clipboard managers archive it to disk.
- The mic grant is requested on the first press, and a still-held press starts
  once granted.
- A sample-rate change mid-capture restarts capture instead of pitch-shifting.
- Every decode runs under a timeout; a hung task is orphaned, the app recovers.
- Package.resolved is committed so transitive dependencies cannot float.
- A single segment longer than 30 s must not reach the engine (one window):
  the segmenter's 28 s cut, and a test.

## Evaluation harness (built first, gates everything)

- `bark-eval` CLI on the real shipping engine (CoreML, not whisper.cpp),
  run on the M5 Pro. Two modes: engine-only, and whole pipeline through
  BarkKit exactly as the app calls it (speech gate, trim, routing,
  post-processing).
- Baseline first: today's July numbers came from whisper.cpp; the CoreML
  engine's FLEURS WER has never been measured. S0 starts on 60 clips per
  language; the gate uses the full FLEURS test split for both languages.
- Sets, each with its own metric:
  - FLEURS sv and en: WER, Whisper normalisation;
  - silence and noise: hallucinated words must be 0;
  - sub-1 s and 1 to 3 s clips: empty-result rate;
  - mixed sv/en: KB-on-English routes must be 0, language-ID accuracy;
  - Erik's term list (from his clips): term recall;
  - dictation timing: release-to-paste p50/p95.
- A committed baseline JSON per model and set. Scoring exits non-zero on WER
  up 0.3 absolute, or any hallucination or routing regression. Results are
  recorded in the commit body and on the hq task.
- Erik's own clips and consented meetings stay local, never committed.
- Engine tests run when models are on disk and are skipped otherwise; they do
  not pretend to run in CI.

## Phases

- P0 Spikes, each a measured answer written into this file. Order:
  - S0 baseline WER + latency on WhisperKit CoreML, plus Parakeet v3 (via
    FluidAudio) on the same clips and normaliser, so the model choice rests
    on one measurement.
  - S3 Silero VAD vs energy gate: hallucinations on silence/noise, quiet
    speech kept. Before S1, because S1's segment boundaries depend on it.
  - S1 and S4 in parallel:
    - S1 streaming with confirmed-text conditioning (argmax 1.1.0 has
      promptTokens, prefixTokens and AudioStreamTranscriber confirmed
      segments): WER vs one-shot must not rise; release-to-paste vs D3.
    - S4 process tap, pass criteria named up front: per-process vs global tap
      with Bark excluded; permission UX and how a denial is told apart from
      the known all-zero-buffer bug on macOS 26/27; AEC on vs off as Me-stream
      WER and bleed rate (share of Them words in the Me transcript) on laptop
      speakers; AirPods (HFP) vs wired Me-stream WER.
  - S5 diarization: measured on English AMI meetings (S5 result); the
    Swedish check (in-person crosstalk, room acoustics, a call) waits for
    Erik's recordings.
  - S6 vocabulary prompting on KB: gain on terms vs inserted false words.
  - S7 long-meeting budget (see Meetings).
  - S2 SpeechAnalyzer Swedish preview: only if S1 misses D3.
- P1 Dictation core: BarkKit + app shell, parity with every D-problem, eval
  gate. Release gate: our MLX KB-Whisper conversion is published (otherwise
  Swedish users get the general model); building does not wait for it.
  - P1a, BarkKit library (no UI): targets `BarkCore` (pure rules),
    `BarkEngine` (MLX Whisper, own tokenizer, language detection, Silero
    segmenter, dictation session), model store; `bark-eval --pipeline`
    runs clips through the session exactly as the app will.
  - P1b, the app on P1a: capture, hotkey, paste, notch/pill, settings,
    onboarding, Sparkle, model download.
- P2 Meetings: capture, transcription, speakers, durable store, notepad,
  detect-and-offer on audio.
- P3 hq: API, MCP tools, agent pass, calendar enrichment (after the hq target
  is chosen; verify hq can read each teammate's calendar, not only Erik's).
- P4 Release as Bark 1.0 over 0.2.3 (Erik's go). Checklist:
  - [x] appcast item carries sparkle:minimumSystemVersion 26.0, so 0.2.3 installs
    on macOS 14/15 are not offered a build that will not launch;
  - CURRENT_PROJECT_VERSION above 5;
  - settings in the shared UserDefaults domain: hotkey, device UID and
    language migrate, everything else resets (stated in release notes);
  - old 0.2.x CoreML models in ~/Documents/huggingface (about 6 GB) are offered
    for removal with one tap; never deleted silently;
  - [x] release only from main with a tag (release.sh gets a branch guard).

## What needs Erik

- About 30 minutes of his own Swedish/English dictation clips for the eval set.
- Two or three meetings recorded with consent, for diarization and real-world WER.
- Go to publish the two default models (KB-Whisper: Apache 2.0 with NOTICE
  crediting KBLab; large-v3: MIT). Staged under `~/Library/Application
  Support/Bark/publish/` with checksums verified against ModelStore.swift;
  publishing is `BARK_PUBLISH_GO=1 BarkKit/scripts/publish-models.sh --upload`.
  Gates P1. (2026-12-04: published as GitHub releases `model-<id>` of the Bark
  repo, not on Hugging Face: no extra account, same host as the app download.)
- Which hq receives meetings (the lab-hq rebuild is the likely home; its
  `/api/bark` endpoints are not built yet, `tasks/bark-hq-api.md` is the
  contract).
- Mockup approvals: notch preview, notepad, meeting view.
- Audio retention period for meetings. Proposed default so the build does not
  wait: audio 30 days, transcripts kept.
- Notice practice when recording clients (a line in the invite, or said at
  the start). A decision, not a feature.
- Whether in-person and hybrid meetings are in scope (proposed: yes).
- The team's Macs (chip, macOS version) for the S7 budget run.

## S0 result (2026-10-12)

Harness: `BarkKit/eval/run.sh` (prep, release build of `bark-eval`, matrix,
score). Engine config identical to shipping `Transcriber` (argmax-oss-swift
1.1.0, encoder cpuAndGPU, decoder cpuAndNeuralEngine, prefill on, language
pinned, windowClipTime 0, no detectLanguage, firstTokenLogProbThreshold nil
as in shipping fix 74446f7), no silence trimming. FLEURS test,
first 60 sentence ids per language after sorting by id (one recording per id,
first in file order). Both languages use ids 1660-1719; the list is in
`~/Library/Application Support/Bark/eval/sets/fleurs-{sv,en}/ids.txt`. WER is
corpus-level jiwer on `raw_transcription`, normalised with whisper-normalizer
(English normaliser for en, Basic for sv). M5 Pro, nothing else on the GPU/ANE.
Decode time is per clip, after load and a 3 s warmup, and includes WhisperKit's
own temperature-fallback retries.

| clips | model | WER | decode median | decode p90 | RTF |
|-------|-------|-----|---------------|------------|-----|
| sv | kb-whisper-large | **5.97%** | 2.00 s | 2.62 s | 0.173 |
| sv | whisper-large-v3 | 9.07% | 1.86 s | 2.47 s | 0.162 |
| en | whisper-large-v3 | **4.71%** | 1.34 s | 1.72 s | 0.119 |
| en | kb-whisper-large | 56.25% | 1.68 s | 2.48 s | 0.160 |

No empty outputs. Before the fix (WhisperKit default threshold -1.5) the same
run gave KB sv 5.97%, large-v3 sv 12.02%, large-v3 en 4.71%, KB en 56.32%.

July (whisper.cpp, different 60-clip selection): KB sv 4.56%, large-v3 sv
8.43%, large-v3 en 4.08%, KB en 40.85%.

**Does the CoreML engine match whisper.cpp? Not with WhisperKit's defaults;
yes for large-v3 once the threshold is off.** The models were fine; one
WhisperKit default was not:

- `DecodingOptions.firstTokenLogProbThreshold` defaults to -1.5 (WhisperKit
  only; whisper.cpp and openai-whisper have no such rule). When the first word
  is uncertain, typically a proper noun ("Huhne", "Cochamó"), the segment is
  aborted with zero tokens, every temperature fallback retries, and the clip
  can come back EMPTY. Two of 60 sv clips on large-v3 returned "" (44 of its
  155 errors) at 3.5-6.6 s decode; KB returned one empty clip on a rerun.
  Because fallback sampling is random, which clips go empty varies run to run.
  Shipping Bark has the same default, so a dictation that starts with a name
  can silently paste nothing. `suppressBlank` does not help; disabling prefill
  does, but only because it changes the prompt path.
- With `firstTokenLogProbThreshold = nil` (the table above) large-v3 sv drops
  from 12.02% to 9.07% and nothing rises.
- whisper.cpp (`whisper-cli` defaults, beam 5, `ggml-large-v3`, language
  pinned) on these exact 60 clips: large-v3 sv **8.91%**, en **4.63%**. So
  with the threshold off, CoreML large-v3 is within 0.2 points of whisper.cpp.
  The gap to July's 8.43% / 4.08% is the clip selection, not the engine.
- KB sv 5.97% vs July's 4.56% is not settled: the KB GGML used in July is no
  longer on disk, so whisper.cpp KB could not be rerun on these clips. The
  large-v3 clip-set shift (+0.5 sv) explains only part of it. See S0c.

Other observations:
- KB on English: 30 of 60 clips came back as Swedish text, 2 empty. The
  translation failure reproduces on CoreML and is worse than July (56% vs 41%).
- Two FLEURS sv references (1672, 1682) are shorter than what is spoken; every
  engine pays about 20 errors on them. Constant across runs, so harmless for
  the gate.
- KB loaded in 13.8 s here, not the 239 s first compile: the CoreML compile
  cache on this Mac was already warm. KB warmup (3 s of silence) took
  5.5-11.6 s against 0.5 s for large-v3; the app only warms the general model.

## S0c result (2026-10-12): is our KB conversion worse than the reference?

No. KBLab's own GGML (`ggml-model.bin` from the KBLab/kb-whisper-large repo,
fp16, kept in `~/Library/Application Support/Bark/eval/models/`) on whisper.cpp
1.9.1 (`BarkKit/eval/whispercpp.sh`, removed 2026-12-04, language pinned) against the same 60 sv
clips and the same normaliser:

| engine | model | decoding | sv WER |
|--------|-------|----------|--------|
| whisper.cpp | KBLab GGML | beam 5 (whisper-cli default, as July) | 5.97% |
| whisper.cpp | KBLab GGML | greedy (`-bs 1`) | 6.12% |
| CoreML (bark-eval) | our conversion | greedy, shipping config | **5.97%** |
| whisper.cpp | ggml-large-v3 | beam 5 | 8.91% |
| whisper.cpp | ggml-large-v3 | greedy | 9.38% |
| CoreML (bark-eval) | large-v3 | greedy, shipping config | **9.07%** |

- Greedy against greedy, 56 of 60 KB transcripts are identical to whisper.cpp
  after normalisation; the other 4 differ by a word (a numeral spelled out, a
  dropped "det", "nothen"/"nothern"). The conversion is faithful.
- Beam search is worth about 0.15 to 0.5 points on these clips. WhisperKit has
  no beam search, and greedy CoreML already equals beam-5 whisper.cpp on KB.
- July's 4.56% came from a different selection of clips, not a better engine.
  Every number from here on is on the fixed id list, so July's figures are no
  longer the reference.
- Nothing was reconverted.

## S0b result (2026-10-12): Parakeet TDT 0.6B v3

FluidAudio 0.17.7 (Apache 2.0, pinned exact), `AsrModels` v3 with its default
int8 encoder, `AsrManager` default config, no language hint (v3 has no
language pinning; its hint only filters scripts). Run by the eval-only
`fluid-eval parakeet` executable; no app-facing target links FluidAudio. Same
60-clip sets and normaliser as S0, decode time per clip after load and a 3 s
warmup.

| clips | model | WER | decode median | decode p90 | RTF |
|-------|-------|-----|---------------|------------|-----|
| sv | parakeet-tdt-0.6b-v3 | 16.74% | 0.05 s | 0.07 s | 0.005 |
| sv | kb-whisper-large (S0) | **5.97%** | 2.00 s | 2.62 s | 0.173 |
| en | parakeet-tdt-0.6b-v3 | 5.97% | 0.05 s | 0.09 s | 0.005 |
| en | whisper-large-v3 (S0) | **4.71%** | 1.34 s | 1.72 s | 0.119 |

- Parakeet is about 35 times faster and makes 2.8 times the Swedish errors
  of KB. The Swedish number matches the ~16.8% the PRD already cited.
- On English it trails large-v3 by 1.3 points.
- The model choice stands: KB for Swedish, large-v3 for everything else. If
  Parakeet earns a place, it is as the fast live preview (S2's slot), not the
  final text.
- Not measured: the int8-v2 encoder and FluidAudio's newer "Parakeet Ultra"
  model, which its README calls more accurate than v3.

## Harness v2 (2026-10-12), engine-only

`BarkKit/eval/run.sh` builds every set (`prep.py`), runs the shipping engine on
each route and gates with `score.py` against the committed
`BarkKit/eval/baseline.json` (one entry per set and model; metrics only, no
transcripts). `run.sh --write-baseline` rewrites it. Exit 1 on: a missing or
resized run, WER up 0.3 points absolute, more empty results than the baseline,
or any hallucinated word on a set whose baseline has none. Two back-to-back
runs gave identical numbers and exit 0; blanking three hypotheses exits 1.

Sets (data outside git under `~/Library/Application Support/Bark/eval/sets`):
- `fleurs-sv`, `fleurs-en`: the S0 clips, WER.
- `short08-*`, `short25-*`: the same clips cut to 0.8 s and 2.5 s, metric
  empty-result rate. Cut from speech onset (first 10 ms frame above 10% of the
  clip's loudest, minus 100 ms), not from the start of the file: FLEURS opens
  with a median 0.4 s of silence, so a plain first 0.8 s would often hold no
  speech and an empty result would be correct.
- `noise`: 28 generated clips, 1/3/6/10 s each of digital silence, pink room
  tone at -60 and -50 dBFS RMS, fan (hum plus rumble) at -45 and -35 dBFS RMS,
  and keyboard-like click bursts peaking at -30 and -15 dBFS. Seeded, so it
  regenerates identically. Metric: hallucinated words after normalisation.

Engine-only baseline:

| set | model | n | WER | empty | hallucinated words |
|-----|-------|---|-----|-------|--------------------|
| fleurs-sv | kb-whisper-large | 60 | 5.97% | 0 | - |
| fleurs-sv | whisper-large-v3 | 60 | 9.07% | 0 | - |
| fleurs-en | whisper-large-v3 | 60 | 4.71% | 0 | - |
| fleurs-en | kb-whisper-large (canary) | 60 | 56.25% | 0 | - |
| short08-sv | kb-whisper-large | 60 | - | **16** | - |
| short25-sv | kb-whisper-large | 60 | - | 0 | - |
| short08-en | whisper-large-v3 | 60 | - | 2 | - |
| short25-en | whisper-large-v3 | 60 | - | 0 | - |
| noise | kb-whisper-large | 28 | - | 28 | 0 |
| noise | whisper-large-v3 | 28 | - | 13 | **15** |

- **KB drops 27% of sub-1 s Swedish clips.** It emits its `<|nospeech|>`
  token as the first token at near-certainty (log prob about -1e-4), so the
  text comes back empty. large-v3 on the same 0.8 s Swedish clips returns
  text for all 60. At 2.5 s KB is fine. Today's app sends short clips to KB
  only on an explicit Swedish setting (auto routing needs at least 1 s), but
  that is exactly the "ja", "okej" case. Candidate fixes for P1: suppress the
  no-speech token on KB, or send sub-1 s audio to large-v3. Each needs its
  own measurement.
- Without a gate, large-v3 says "you" on digital silence and on keyboard
  clicks at every length, "Amen." on 1 s of fan, and "so" once. KB says nothing
  on any noise clip.
- Engine-only noise counts are recorded but cannot gate: with no speech gate
  in front of the decoder they are expected, and fallback sampling makes them
  random. The pipeline-mode noise baseline will be 0, which turns on the
  "any hallucination fails" rule.
- Full FLEURS test split (the PRD's gate size) and the pipeline mode are not
  built yet; the pipeline mode needs BarkKit's pipeline.

## S3 result (2026-10-12): Silero VAD vs the energy gate

`BarkKit/eval/s3.sh` puts a gate in front of the shipping decoder on each
route (sv clips to KB, en clips to large-v3), then `s3_score.py`. Gates:
- `energy`: today's `trimSilence`, ported verbatim (10 ms frames, RMS above
  0.01, 100 ms margin);
- `silero85` and `silero50`: FluidAudio 0.17.7 Silero v6 (`VadManager`,
  default segmentation, 0.1 s padding) at FluidAudio's default threshold 0.85
  and Silero's own default 0.5. Audio is trimmed from the first speech segment
  to the last;
- `none`: no gate.

Speech sets are the 60 FLEURS clips per language, each peak-normalised to
-6 dBFS (a well-gained mic) and then attenuated by 20 and 30 dB for soft
voices. A rejected clip is one the gate never hands to the decoder; WER is
over the clips that pass.

| speech | gate | sv rejected | sv WER | en rejected | en WER |
|--------|------|-------------|--------|-------------|--------|
| -6 dBFS peak | none | 0 | 6.05% | 0 | 4.42% |
| | energy | 0 | 5.89% | 0 | 4.85% |
| | silero 0.85 | 0 | 5.89% | 0 | 4.49% |
| | silero 0.5 | 0 | **5.74%** | 0 | 4.49% |
| -26 dBFS peak | none | 0 | 6.67% | 0 | 4.63% |
| | energy | 0 | 22.25% | 1 | 17.20% |
| | silero 0.85 | 0 | 6.28% | 0 | 5.55% |
| | silero 0.5 | 0 | **6.28%** | 0 | **4.92%** |
| -36 dBFS peak | none | 0 | 6.51% | 0 | 4.99% |
| | energy | **57 of 60** | 100% on the 3 | **60 of 60** | - |
| | silero 0.85 | 0 | 6.28% | 0 | 4.99% |
| | silero 0.5 | 0 | 6.43% | 0 | 4.85% |

| noise set (28 clips) | clips passed | hallucinated words, large-v3 | KB |
|----------------------|--------------|------------------------------|----|
| none | 28 | 15 | 0 |
| energy | 8 | 9 ("Thank you." twice on fan, "you" on clicks) | 0 |
| silero 0.85 | 0 | 0 | 0 |
| silero 0.5 | 0 | 0 | 0 |

- The energy gate fails both ways. A soft voice 20 dB down keeps its words
  but loses onsets and tails (kept audio falls from ~655 s to ~480 s), so WER
  triples to quadruples. At 30 dB down it rejects nearly everything. The gate
  lets fan at -35 dBFS and loud key clicks through, and large-v3 answers with
  "Thank you." and "you".
- Silero rejects every noise clip at both thresholds and no speech clip at any
  level. Its WER stays within 0.5 points of no gate at every level (-6 dBFS:
  5.74% sv, 4.49% en).
- At -6 dBFS the energy gate trims 5 to 6% of the audio, Silero 0.5 about
  11%, and neither costs words. FLEURS en as recorded peaks around -34 dBFS,
  and at that level today's energy gate rejects 30 of the 60 clips before any
  attenuation.
- Cost: Silero gated all 60 clips (706 s of audio) in 0.59 s wall time,
  including its model load. The energy gate took 0.08 s.

**Recommendation: replace the energy gate with Silero v6 at threshold 0.5.**
It matches or beats 0.85 everywhere, keeps more audio, and is the measurably
better one at -26 dBFS en (4.92% vs 5.55%).

Not covered: real-mic noise floors under quiet speech (these clips are
attenuated clean recordings), music, TV or other voices (any VAD passes
those), breath and mouth noise. Eval data stays outside git; Silero adds a
FluidAudio dependency to the app, which today is eval-only, so the switch is
P1 work behind the gate.

## S1b result (2026-10-12): KB drops sub-1 s Swedish

`BarkKit/eval/s1b.sh`. Fix (1): suppress KB's `<|nospeech|>` token with a
`SuppressTokensFilter` on `textDecoder.logitsFilters`
(`bark-eval --suppress-nospeech 1`). `DecodingOptions.suppressTokens` cannot
do it: 1.1.0 drops special tokens from that list. Fix (2): send sub-1 s audio
to large-v3 with language sv.

| set | KB today | (1) KB, no-speech suppressed | (2) large-v3 sv |
|-----|----------|------------------------------|-----------------|
| short08-sv empty | 16 of 60 | **4** | 1 |
| short25-sv empty | 0 | 0 | 0 |
| fleurs-sv WER | 5.97% | 6.12% | 5.97% (unchanged: no clip is under 1 s) |
| noise, no gate: hallucinated words | 0 | 7 ("Tack." on digital silence, "Musik" on loud clicks) | 15 (S0, en route) |
| noise behind Silero 0.5 (S3) | 0 | 0 | 0 |

What the 16 formerly empty clips now say (reference start, then (1), then (2)):
- "Det kan också vara": "Det kan" / "Det är ju".
- "På vissa rutter har": "På vissa rutter" / "På vis och rött."
- "Rör ihop de två": "" / "Tack till elever och personal vid Värmlands
  universitet."
- "Segregation och rekombination": "" / "Tack!"
- "Kongressen anslog medel": "<|" / "-".

**Recommendation: (1), applied only to audio under 1 s, behind the Silero
gate.**
- Option (1) recovers 12 of the 16 clips with words that are actually in the
  audio. Where it is unsure, it returns nothing.
- Option (2) empties fewer clips but invents whole sentences on two of them
  ("Tack till elever och personal vid Värmlands universitet."). That is the
  D4 failure we exist to prevent.
- Scoping (1) to sub-1 s audio keeps full-length Swedish at 5.97%. Without
  that scope it costs 0.15 points and gives up KB's clean record on noise.
- The behind-the-gate scope means the "Tack." risk only reaches the decoder
  when Silero passes a non-speech blip shorter than 1 s.
- (1) once leaked a literal "<|" as text. P1's text clean-up must strip it.
- Not measured as a separate run: the sub-1 s-only scope. Full-length
  behaviour is unchanged by construction, because the filter is set per call.

## S1 result (2026-10-12): streaming under a real-time feed

`BarkKit/Sources/stream-eval`, `BarkKit/eval/s1.sh`, `s1_score.py`. Each clip
fed in 100 ms blocks at wall-clock pace; release = last block in. dict = one
FLEURS clip released 0.3 s after its last word (60 per language); long = 4
consecutive clips joined (30 to 60 s, 15 per language). sv runs KB, en runs
large-v3; Bark's S1b short-clip fix on.

| set | mechanism | WER | release-to-final p50 / p95 | decoder busy per audio s |
|-----|-----------|-----|----------------------------|--------------------------|
| dict-en | one-shot (today) | 4.71% | 1.33 / 1.80 s | 0.12 |
| dict-en | confirm loop | 5.27% | 1.79 / 3.25 s | 0.86 |
| dict-en | Silero 0.5 s pause, no prompt | 4.71% | 1.13 / 1.91 s | 0.13 |
| dict-sv | one-shot (today) | 5.97% | 2.03 / 2.71 s | 0.18 |
| dict-sv | confirm loop | 6.20% | 2.71 / 4.64 s | 1.06 |
| dict-sv | Silero 0.5 s pause, no prompt | 5.89% | 1.73 / 2.75 s | 0.18 |
| long-en | one-shot (today) | **29.42%** | 3.77 / 4.87 s | 0.09 |
| long-en | Silero 0.5 s pause, no prompt | 22.19% | 1.58 / 2.95 s | 0.11 |
| long-sv | one-shot (today) | **17.05%** | 5.86 / 9.08 s | 0.15 |
| long-sv | Silero 0.5 s pause, no prompt | 9.15% | 2.74 / 4.77 s | 0.17 |

Full table (Silero 0.25 s, prompted variants): run `s1_score.py`.

- Prompting each segment with earlier text did not improve accuracy and
  made long dictations 2 to 2.5x slower at release (prompt tokens cost a
  decoder pass each). Dropped.
- The confirm loop (AudioStreamTranscriber style) keeps the decoder busy
  nonstop and is the slowest at release. Rejected.
- Silero segmentation without prompts is the winner, but only ~15% faster at
  release on normal dictations: read speech rarely pauses 0.5 s, so most of
  the utterance is still open at release.
- **D3 (p50 < 0.5 s) is not reachable with KB-large on this engine.** One
  decode of 1 s of audio costs ~0.5 s (July spike), so that is the floor.
  New D3 proposal: p50 < 1.0 s, p95 < 1.5 s for a 10 s dictation. Getting
  there needs a short open tail at release: force-close segments at a
  shorter pause or a length cap, measured next.
- The long-set deletions in every mechanism came from one bug, below.

## S1c result (2026-10-12): long dictations drop speech (shipping bug)

One-shot on 30 to 60 s dictations deleted 355 words (en) and 155 (sv): with
`withoutTimestamps = true`, WhisperKit can end a 30 s window early and seek
to the next window, skipping the speech in between (a 34 s clip returned 26
of 80 words). `bark-eval --timestamps 1 | --chunking vad`:

| set | today | timestamps | VAD chunking | both |
|-----|-------|-----------|--------------|------|
| long-en | 29.42% | **7.72%** | 12.29% | 11.52% |
| long-sv | 17.05% | 7.21% | 8.14% | **6.59%** |
| dict-en | 4.71% | 5.97% | | 5.97% |
| dict-sv | 5.97% | 6.67% | | 6.59% |

Timestamps fix long audio but cost ~1 point within one window. Rule: timestamps
on only when the audio exceeds 30 s. Shipped to today's Bark as d652c62
(p0-argmax-oss, built, not installed). Bark2: segments are VAD-closed and
capped under 30 s, so every decode stays inside one window; the rule stays
as a guard and as an eval case.

## S1d result (2026-10-12): a length cap buys latency with accuracy

`stream-eval --cap <s>`: Silero 0.5 s pause, no prompt, plus a forced cut once
the open segment reaches the cap, placed mid-way through the longest pause of
60 ms or more in its last 1.5 s (forced at 2x the cap if none). First 20 clips
of dict-sv:

| mechanism | WER | release-to-final p50 / p95 |
|-----------|-----|----------------------------|
| Silero, no cap (S1 winner) | 7.38% | 1.74 / 2.51 s |
| cap 5 s | 11.45% | 0.96 / 1.60 s |
| cap 3 s | 14.25% | 0.78 / 1.53 s |

Rejected: the cap meets the proposed D3 but doubles Swedish WER. Three causes,
all visible in the parts: short segments come back empty ("räkenskapsåret
2005", "säger Glen Cushing" lost), cuts still land inside words ("framträda"
became "framtid | Trädande") and KB loses context ("läckan" became
"läkaren"). Cutting a running utterance is off the table; the remaining lever
is the cost of the release decode itself. The first cut variant (quietest
20 ms frame) was worse on the same seams in a 5-clip smoke run.

## S1e result (2026-10-12): the release wait is the engine, and MLX cuts it 3x

`bark-eval` now logs WhisperKit's own timing split and takes `--encoder` /
`--decoder gpu|ane|all`. One-shot decode of a ~10 s dictation, medians:

| route | total | encoder | decoder loop | tokens | per token |
|-------|-------|---------|--------------|--------|-----------|
| sv, KB-large | 2.13 s | 0.31 s | 2.12 s | 47 | 45 ms |
| en, large-v3 | 1.39 s | 0.11 s | 1.39 s | 32 | 44 ms |

- The wait is the token-by-token decoder, not the encoder. Compute placement
  barely moves it: KB decoder on GPU p50 1.93 s (p95 worse, 3.36 s), on
  `.all` 1.89 s, encoder on the ANE 2.02 s; text identical in every case.
- argmax's `openai_whisper-large-v3_turbo` is NOT OpenAI's 4-layer turbo: it
  ships the same 1.7 GB 32-layer decoder (plus a prefill model) and produced
  identical transcripts. No smaller-decoder test was run.
- 45 ms per token for a 1.7 GB decoder is far below what this Mac's memory
  bandwidth allows, so the overhead is the CoreML path. Same weights on MLX
  (`mlx-whisper`, fp16; KB converted locally with Apple's mlx-examples
  `convert.py`, not uploaded):

| set | engine | WER | release decode p50 / p95 | per token |
|-----|--------|-----|--------------------------|-----------|
| dict-sv | WhisperKit CoreML (today) | 5.97% | 2.02 / 2.75 s | 45 ms |
| dict-sv | MLX fp16 | **5.89%** | **0.66 / 0.89 s** | 15 ms |
| dict-en | WhisperKit CoreML (today) | 4.71% | 1.38 / 1.84 s | 44 ms |
| dict-en | MLX fp16 | **4.35%** | **0.51 / 0.64 s** | 18 ms |

(greedy, no fallback, M5 Pro.) One-shot MLX meets the proposed D3 with no
streaming at all, and Silero segmentation shortens it further.

Full harness on MLX (`score.py` gate against the CoreML baseline, fallback
ladder on, same thresholds as WhisperKit):

| set/model | CoreML WER | MLX WER | MLX median decode |
|-----------|-----------|---------|-------------------|
| fleurs-sv/swedish | 5.97% | 5.81% (5.66% with the no-speech policy) | 0.67 s (CoreML 2.01 s) |
| fleurs-en/general | 4.71% | 4.56% | 0.52 s |
| fleurs-sv/general | 9.07% | 9.38% (gate +0.31, slack 0.30) | 0.67 s |

Gate failures and what they are:
- **noise/swedish, 28 hallucinated words** ("Tack!", "Musik" on every noise
  clip; CoreML 0). mlx-whisper always suppresses the no-speech token, and KB
  never raises `no_speech_prob` at the start position (0.00 on noise and
  speech alike), so the standard skip rule cannot fire. KB says "silence" by
  generating the no-speech token, which WhisperKit turns into empty text.
  Policy for Bark2's decoder: let the token through on audio of 1 s or more,
  a decode that opens with it is empty; under 1 s keep it suppressed (S1b).
  Measured: noise 28/28 empty, short25-sv 0 empty, fleurs-sv 0 empty and WER
  5.66%.
- short08-en/general, 5 empty vs 2: MLX returns empty where CoreML returned
  junk ("*Gunshot*", "you") on 0.8 s clips. Accepted: empty is the better
  failure for dictation. Rebaseline.
- fleurs-en/swedish 63.8% vs 56.3%: KB on English is the translation canary,
  not a route. fleurs-sv/general +0.31: v3 is only the low-confidence fallback
  for Swedish; watch it in the Swift port.

Verdict: switch the Bark2 engine from WhisperKit/CoreML to MLX. 3x faster at
release on both routes with WER equal or better. Next: spike S8, a Swift MLX
Whisper decoder (mlx-swift; mlx-audio-swift as reference, not a dependency)
that owns the decode policy above and must reproduce these numbers. Costs to
measure there: GPU instead of ANE (power, and S7's 90-minute budget), model
memory (fp16 KB 3.1 GB; try 8-bit), load and first-decode time.

## S8 result (2026-10-12): Swift MLX engine

`BarkKit/Sources/mlx-eval` is a small Swift port of mlx_whisper 0.4.3 on
mlx-swift 0.32.3: log-mel, encoder, decoder with KV cache, greedy decode with
the fallback ladder, and the S1e no-speech policy. It does no language
detection. `BarkKit/eval/mlx.sh` runs run.sh's matrix into
`eval/mlx/results` and scores it. Python is the S1e proof: the `nsa` policy
runs where they exist (noise/KB, short25-sv/KB, fleurs-sv/KB), otherwise the
no-policy runs. Medians are on this M5 Pro.

| set/model | Swift WER | Python WER | same transcript | median Swift / Python |
|-----------|-----------|------------|-----------------|-----------------------|
| fleurs-sv/swedish | 5.80% | 5.80% (5.66% incl. 1716) | 59/59 | 0.63 / 0.66 s |
| fleurs-sv/general | 9.35% | 9.35% (9.38%) | 59/59 | 0.62 / 0.66 s |
| fleurs-en/general | 4.56% | 4.56% | 59/60 | 0.48 / 0.52 s |
| fleurs-en/swedish (canary) | 63.97% | 63.83% | 57/60 | 0.54 / 0.58 s |
| noise/swedish | 28/28 empty | 28/28 empty | 28/28 | 0.19 / 0.21 s |
| noise/general | 0 empty, 40 words | 0 empty, 40 words | 28/28 | 0.19 / 0.22 s |
| short08-sv/swedish | 0 empty | 0 empty | 58/60 | 0.22 / 0.25 s |
| short08-en/general | 5 empty | 5 empty | 58/60 | 0.21 / 0.24 s |
| short25-sv/swedish | 0 empty | 0 empty | 59/60 | 0.30 / 0.33 s |
| short25-en/general | 0 empty | 0 empty | 59/60 | 0.27 / 0.30 s |

- Overall, 524 of 534 transcripts are byte-identical. 4 of the 10 that differ
  are short08 clips decoded at a fallback temperature, which is random
  sampling and so differs on every run (in the first run, short08-sv 1664 came
  back empty). The other 6 are greedy fp16 drift: Python ran MLX core 0.31.1
  and mlx-swift 0.32.3 bundles core 0.32.2. Example: fleurs-en 1712, "Bengal
  tigers" vs "Bengal Tigers". fleurs-sv has no differing clips.
- Python timing includes ffmpeg loading the file. Swift times from samples in
  memory to text. Swift is 4 to 8% faster on the median.
- Load, after the weights are in the page cache: 0.4 to 0.8 s. The first load
  of the session took 2.0 s. First decode (a FLEURS clip, right after load):
  0.5 to 0.7 s, so warm-up costs nothing beyond one decode. The very first run
  after the build took 3.8 s (Metal shader cache). Memory (MLX
  `Memory.peakMemory`): fp16 KB or large-v3 is 3.09 GB active after load and
  4.03 GB peak while decoding.
- Bonus, 8-bit KB (MLX affine quantize, group 64, Linear and Embedding layers,
  conv stays fp16; quantized once in Python, loaded through config.json
  `quantization`): fleurs-sv WER 5.80% with 59/59 transcripts identical to
  fp16, median 0.52 s (-18%), 1.66 GB after load, 2.52 GB peak. The fp16 build
  has no accuracy advantage over it on this set.

Policy behaviour: noise/KB is 28/28 empty, as in Python. noise/general
hallucinates 40 words with the policy on: none of the 28 decodes opens with
the no-speech token, and the no_speech_prob skip never fires (an outcome; the
probability itself was not logged). So the large-v3 route depends on the
Silero gate in front of it (CoreML: 13 empty, 15 words).
short08-en/general's 5 empties are the S1e "rebaseline" case.

Landmines:
- **The vendored tokenizer's `encode` is wrong for KB.** argmax-oss-swift
  vendors swift-transformers inside ArgmaxCore, exposed through `WhisperKit`
  as `AutoTokenizerWrapper`. There is no separate swift-transformers package
  in the graph. Its ByteLevel pre-tokenizer prefixes a space to *every* regex
  piece when `add_prefix_space` is set, and KB's tokenizer.json sets it
  (openai's does not), so `encode("(")` returns `" ("`. The engine therefore
  never calls `encode`: suppress sets come from direct vocab lookups and match
  mlx_whisper's 82 non-speech tokens exactly on both tokenizers. Anything that
  encodes text for KB in Swift (prompts, prefixes) inherits this bug.
- **`tokenizer.decode` differs from tiktoken for large-v3.** openai's
  tokenizer_config sets `clean_up_tokenization_spaces` (" ." becomes ".",
  " 's" becomes "'s"); KB's does not. The engine decodes byte-level BPE
  itself.
- **`convertTokenToId` returns the unk id (`<|endoftext|>`) for unknown
  strings**, so a bad language code silently becomes EOT. The engine checks
  the round trip.
- Input parity: ffmpeg rounds float to s16 half-up (`floor(x*32768 + 0.5)`),
  not to nearest even. mlx-eval quantizes the same way so per-clip diffs
  measure the engine (eval only; the app feeds floats). With that, the Swift
  mel segment and mel filters (Slaney, computed, not loaded) are bit-identical
  to Python's.
- fleurs-sv clip 1716 is 31.4 s. mlx-eval decodes one 30 s window and stops
  with an error on anything longer, so mlx.sh scores fleurs-sv on a filtered
  copy of 59 clips. That is why score.py reports "59 clips, baseline 60" in
  its REGRESSION lines. A seek loop is needed before long dictations bypass
  the Silero cap.
- mlx-swift's README says SwiftPM cannot build the Metal shaders. With Xcode
  26's SwiftPM it does (`mlx-swift_Cmlx.bundle/default.metallib`), with
  identical output, so mlx.sh uses `swift build` like run.sh. The xcodebuild
  fallback command is in the script.
- The weights carry `alignment_heads` (word timestamps). The loader drops it
  and otherwise verifies `noUnusedKeys`.

Verdict: the Swift engine reproduces the Python MLX numbers (WER equal on
every route, fleurs-sv transcript-identical, 3x faster than CoreML holds). Run
KB at 8-bit: same transcripts, 18% faster, half the memory. Not measured yet:
power on the GPU versus the ANE (S7), and a cold load straight from disk.

## P1a result (2026-10-13): BarkKit dictation library

`BarkCore` (routing, text clean-up, segment cut), `BarkEngine` (the S8 engine
as a library, own `Vocabulary`, language detection, `ModelStore`,
`Transcriber`, `DictationSession`) and `mlx-eval --pipeline`. 36 Swift tests
(`swift test`); the ones that need models or clips skip without them.
`BarkKit/eval/p1a.sh` runs every set through `DictationSession` for fp16 and
8-bit and gates against `BarkKit/eval/baseline-mlx.json` (written from the
8-bit run). Engine-only `mlx-eval` still reproduces S8: fleurs-sv/KB 59 of 59
transcripts identical. M5 Pro on a 100 W charger. Fast feed (whole clip,
then release) unless marked real time.

| set/route | S8 engine-only | pipeline fp16 | pipeline 8-bit |
|-----------|----------------|---------------|----------------|
| fleurs-sv/KB | 5.80% (59 clips) | 5.81% (5.88% on the 59) | 5.81% (5.88%) |
| fleurs-sv/large-v3 | 9.35% (59) | 8.99% (9.19%) | 8.99% (9.19%) |
| fleurs-en/large-v3 | 4.56% | 4.71% | 4.71% |
| fleurs-en/KB (canary) | 63.97% | 52.60% | 52.53% |
| dict-sv/KB | - | 5.89% | 5.89% |
| dict-en/large-v3 | - | 4.71% | 4.71% |
| long-sv/KB (CoreML today 17.05%) | - | 6.12% | 6.20% |
| long-en/large-v3 (CoreML today 29.42%) | - | 15.17% (before P1a.1) | **9.90%** (P1a.1; 15.17% before) |
| noise/KB | 28 empty, 0 words | 28 empty, 0 words | 28 empty, 0 words |
| noise/large-v3 | 0 empty, 40 words | 28 empty, **0 words** | 28 empty, 0 words |
| short08-sv/KB, empty | 0 | 4 | 4 |
| short08-en/large-v3, empty | 5 | 9 | 9 |
| short25-sv, short25-en, empty | 0, 0 | 0, 0 | 0, 0 |
| median release-to-final, fleurs-sv/KB, en/v3 | 0.63, 0.48 s (decode) | 0.59, 0.46 s | 0.51, 0.39 s |

Real time (`--realtime 1`, 100 ms blocks at wall-clock pace), release to
final text against the revised D3 (p50 < 1.0 s, p95 < 1.5 s):

| set | fp16 p50 / p95 | 8-bit p50 / p95 |
|-----|----------------|-----------------|
| dict-sv/KB | 0.60 / 0.84 s | 0.54 / 0.96 s |
| dict-en/large-v3 | 0.46 / 0.60 s | 0.42 / 0.53 s |

`--language auto` (large-v3 detects on the first 1 s of speech, routing
rule, model pinned for the dictation): fleurs-sv 60 of 60 clips routed to KB,
WER 5.81%; fleurs-en 0 of 60 routed to KB, WER 4.71%; same on both variants.
Detection probability on that 1 s: sv min 0.91 (median 0.996), en min 0.89
(median 0.99). Memory (MLX peak): one model 3.09 GB after load and 4.02 GB
peak at fp16, 1.66 / 2.52 GB at 8-bit; both models 6.35 / 7.11 GB at fp16,
3.47 / 4.19 GB at 8-bit.

**Decision: 8-bit is the default.** Same WER as fp16 on every set (long-sv
+0.08), 13 to 15% faster, half the memory.

Gate:
- fleurs WER: no regression over 0.3 against S8 (largest +0.15, fleurs-en).
- noise: 0 hallucinated words on both models with Silero in front.
- empties: short08 is above engine-only (sv 4 vs 0, en 9 vs 5), accepted as
  S1e did. Every extra empty was a hallucination in engine-only, not lost
  words: "Thank you." x3, "you", "Hello.", "Tack!", "Ja." for "Huhne har",
  "Patrik Sisselsten" for "Flottornas jobb". On the sv clips Silero finds no
  speech in an 0.8 s cut that starts mid-word; on en the decode returns
  nothing.
- long-sv 6.1 to 6.2% (CoreML 17.05%). long-en 15.17% (CoreML 29.42%), 9.90%
  after P1a.1 below.

Two changes to the spec, both forced by the first gate run:
- **Sub-1 s segments join a neighbour.** The first run gave fleurs-en 4.99%
  (+0.43, fail). Silero passed a 0.6 s click before 1700 and a 0.5 s breath
  after 1666; decoded alone, large-v3 said "Thank you." and "you". Silero's
  peak probability does not separate them (0.54 and 0.91). A segment under
  1 s now joins the next one, or the previous one, which is held until 1 s of
  speech follows it, so a real "ja" on its own still decodes. A short final
  segment can make the release decode a little longer; D3 holds.
- **0.3 s speech padding, not 0.1.** FluidAudio starts a segment at the
  256 ms chunk that crossed the threshold minus the padding, so 0.1 s cut word
  onsets. 0.3 s: fleurs-en 4.85% to 4.71%, short08-en empties 11 to 9,
  fleurs-sv unchanged.

long-en dropped whole sentences (15.17%). Shorter caps did not fix it (15 s:
11.9% en, 6.7% sv; 10 s: 12.7%, 7.9%), so the 28 s cut stands; P1a.1 below.

### P1a.1 (2026-10-13): re-decode cut-short segments with timestamps

Every long-en loss sits at a splice where a FLEURS en recording 30 to 45 dB
quieter (peak -42 to -54 dBFS, RMS -60 to -70 dB) follows a loud one. Two
different failures:
- **The decoder stops** (1668, 1672, 1708): the segment holds the quiet
  recording and large-v3 without timestamps ends after the loud sentence.
- **Silero never passes the quiet recording** (1712: "While Goma is
  reasonably safe..." in no segment; 1716: "Due to the underwater
  topology..."). Each alone gives Silero 8.7 s of speech; after a loud
  recording its state does not pick them up. No decoder change can recover
  audio it never gets, so 1712 and 1716 stay at 26% and 22%.

Fix for the first: the plain decode stays the first pass. `Truncation`
(BarkCore) flags a segment with at least 5 s of Silero speech (its 256 ms
chunks at or over 0.5) and fewer decoded tokens per speech second than a
per-language floor; that segment is re-decoded by `transcribeTimestamped`,
mlx_whisper's transcribe with timestamps (seek loop from the last timestamp,
same fallback ladder and no-speech policy, no conditioning on earlier text),
and that result is used. OpenAI's ApplyTimestampRules, not mlx_whisper
0.4.3's: its "timestamps never decrease" rule collects positions instead of
token values and so never masks anything.

Floors, from every 8-bit P1a set (segments with >= 5 s of speech; the KB on
English canary checked separately):

| | complete decodes: slowest / median | cut-short decodes | floor |
|---|---|---|---|
| en, tokens per speech second | 1.95 / 3.12 (canary slowest 1.95) | 0.85, 1.12, 1.64 | 1.8 |
| sv | 2.72 / 4.66 | none seen | 2.3 (half the median) |

Gate (p1a.sh, 8-bit):

| set | WER | re-decoded segments | text vs P1a 8-bit |
|-----|-----|---------------------|-------------------|
| long-en/large-v3 | **9.90%** (15.17%; S1c timestamps 7.72%) | 3 (1668, 1672, 1708) | 1672, 1708 changed |
| long-sv/KB | 6.20% (6.20%) | 0 | 1680 differs (*) |
| fleurs-sv/KB, /large-v3, /auto | 5.81%, 8.99%, 5.81% | 0 | identical |
| fleurs-en/large-v3, /KB canary, /auto | 4.71%, 52.53%, 4.71% | 0 | identical |
| dict-sv, dict-en (fast and real time) | 5.89%, 4.71% | 0 | identical |
| short08-sv, short25-sv, short25-en | 4, 0, 0 empty | 0 | identical |
| short08-en | 9 empty | 0 | 1675 differs (*) |
| noise, both models | 0 hallucinated words | 0 | identical |

(*) Not the re-decode, which never fired there: both clips also differ
between two runs made before this change. They are decoded at a fallback
temperature, which samples.

- 1708 went from 45% to 3.7% (all four sentences back). 1672 (58% before)
  gets the dropped sentences back except the first words of one ("During the
  Revolutionary War, the 13 states"); the rest of its 17% is the normaliser
  stripping a parenthesised "(which can cause shrinkage...)" from the
  reference that the speaker does say. 1668 still misses 7 words.
- The re-decode decodes one token per step (the timestamp rules need the
  token just sampled), so it costs more than the plain decode it follows.
  Real time dict release-to-final: 0.41 / 0.52 s en, 0.51 / 0.66 s sv. The
  fast-feed medians in this run are about 2x the earlier 8-bit run while
  another build ran on the Mac; the real-time ones did not move.
- What is left on long-en is Silero after a 40 dB level drop between two
  recordings, which one speaker on one mic should not produce. Worth a check
  on Erik's real long dictations before any VAD work.

Landmines:
- `swift test` runs inside an .xctest bundle where MLX does not find SwiftPM's
  metallib bundle; the engine tests set `GPU.metallib` (Fixtures.swift).
- FluidAudio asserts `speechPadding <= minSpeechDuration` in debug builds;
  the session sets minSpeechDuration 0.3, which the streaming path ignores.
- `VadManager()` downloads the Silero model from Hugging Face on first use
  when it is missing; P1b should ship or store it like the Whisper models.
- The first decode in a fresh binary compiles the Metal shaders: 1.3 to
  16 s measured today (16 s on a 30 W charger at 8% battery, which also made
  every decode about 5x slower). Warm-up has its own 120 s timeout so a cold
  first launch cannot fail; dictation decodes keep 20 s.
- MLXArray is not thread safe: all model work, loads included, runs on one
  serial queue. A background KB load therefore delays a dictation decode that
  arrives during it (0.5 to 1.3 s with warm page cache).
- The decode timeout counts uptime, so system sleep does not trip it, but
  wall-clock timings span sleep: a run during a lid-closed sleep showed
  "decodes" of 67 to 335 s (rerun clean).
- WhisperKit's WAV loader drops the last sample of some clips (float
  rounding of the end time); mlx-eval now reads the whole file.

## P2a result (2026-10-13): meeting store and meeting session

Library only, no UI and no capture. `BarkStore` (system SQLite3 and
AVFoundation, no new dependency) and `MeetingSession` in BarkEngine; 80
Swift tests (12 new: 8 store, 4 meeting), the meeting ones skip without
models and clips.

- Store: `~/Library/Application Support/Bark/Meetings/bark.sqlite` (WAL,
  synchronous FULL, schema by `user_version`; a store from a newer Bark is
  refused) plus a folder per meeting. Tables meetings, segments (stream,
  seconds from start, text, model id, language, redecoded, speaker),
  speakers, notes (the user's own, one per meeting), gaps, outbox (queue
  operations only; P3 sends).
- Audio: each stream appended as 16 kHz 16-bit PCM as it is fed, write(2)
  per chunk (a crash of Bark loses nothing) and fsync every 2 s of audio. At
  finish it is compressed to ALAC in `<stream>.caf`, the frame count checked,
  then the PCM deleted; the test decodes it back sample for sample.
  `archiveLeftovers()` redoes an archive a quit cut short.
  `deleteExpiredAudio` (default 30 days) deletes audio of finished meetings
  and sets `audio_deleted_at`; transcripts stay, unfinished meetings are
  never expired.
- `Segmenter`, extracted from DictationSession (not copied): the same Silero
  settings, 28 s cut and sub-1 s join, with absolute indices and audio
  dropped once no segment needs it. Dictation output is unchanged (long-en,
  long-sv, dict-sv, fleurs-en through the 8-bit pipeline: same segmentation
  on every clip, same text except long-sv 1680, which samples at a fallback
  temperature as noted in P1a.1). `Transcriber.decodeSegment` is the shared
  decode policy, P1a.1 re-decode included.
- `MeetingSession`: explicit language through the routing rule (sv = KB; a
  meeting waits for KB to load instead of decoding on large-v3), one
  Segmenter per stream, decodes oldest first across streams, commits each
  segment as it is decoded. A decode that fails is a gap row ("decode
  failed"), its audio kept. `finish()` decodes the tails, marks done and
  queues the outbox in one transaction, then archives. `markGap(reason:)`
  records the current position.
- Recovery: `MeetingStore.unfinished()` lists meetings left recording or
  transcribing; `MeetingSession.recover(id)` replays each stream's PCM from
  its last committed segment end in 30 s blocks and finishes. The kill test
  drops a session without finish() at 70% of a two-stream meeting (4
  segments committed, the open and held ones not), reopens the store, and
  recovers: every clip fed has a transcript in its stream, no recovered
  segment starts before the stream's last committed end, the CAF holds every
  sample fed.

### Mini S7 budget (M5 Pro, 8-bit, on a charger)

`mlx-eval --meeting`: a Swedish two-stream call, them = long-sv clips back to
back with 1 s pauses (near-continuous speech), me = dict-sv clips with 2.3x
their length of silence after each (30% talk), both through one
MeetingSession in sv, 100 ms blocks at `--speed` x real time. Results in
`eval/meeting/*.jsonl`.

| run | 90 min at 10x | 15 min at 1x (real time) | 30 min at 30x (headroom) |
|-----|---------------|---------------------------|--------------------------|
| backlog (ready segments, s of audio) | max 1 segment, 26.1 s; flat over the run | max 0, 0.7 s | grows: 68 segments, 985 s at stop |
| finish() to done | 1.44 s | 1.21 s | 47.8 s |
| archive (ALAC, both streams) | 2.22 s | 0.36 s | 0.76 s |
| segments / failed decodes / re-decoded | 461 / 0 / 0 | 78 / 0 / 0 | 156 / 0 / 0 |
| CPU time per audio minute | 2.4 s | 2.9 s | 3.2 s |
| peak memory: footprint / MLX | 6.84 / 4.20 GB | 6.20 / 4.20 GB | 6.72 / 4.20 GB |
| thermal state | nominal throughout | nominal | nominal |

- Decoding keeps up with a 90-minute meeting at 10x real time; the 30x run
  falls behind and drains 30 audio minutes in 108 s, so the decoder runs
  about 16x faster than this meeting arrives. Target "final transcript
  within 2 minutes of stop": 1.2 to 1.4 s.
- CPU 2.9 s per audio minute in real time is about 5% of one core; the GPU
  does the decoding and is not in that number.
- ALAC sizes, 15-minute run: them 15.4 MB (raw 28.8), me 4.9 MB (raw 28.8,
  mostly digital silence). A real room will compress less.
- Not measured here: power and drain on battery, and the slowest team Mac
  (the team's Macs are still unknown), real call audio (process tap, AEC,
  overlapping speech), and transcript WER on a real meeting. FLEURS-based
  read speech with digital silence is a load test, not an accuracy test.

Landmines:
- Footprint grows from 4.9 to about 6.5 GB over the first half hour and
  levels off while MLX active memory stays at 3.3 to 4.2 GB: it is MLX's
  buffer cache (2.2 GB by 30 minutes at 30x). Worth a `Memory.cacheLimit`
  before meetings ship, measured against dictation latency.
- The short-segment rule holds a stream's last segment for a short one to
  join it. In a meeting a stream can stay silent for minutes, so the hold
  now ends once no join is possible (28 s past the held segment's start).
  The last thing a person said therefore reaches the store up to about 28 s
  later, unless they speak again sooner; a live transcript view has to
  expect that. A crash in that window is covered by recovery.
- Streams are aligned by sample count. `markGap` only records a marker: it
  does not close open segments or pad a stream, so capture (P2b) has to feed
  silence for a device that drops out while the other stream runs, or that
  stream's times drift.
- Recovery restarts Silero at the resume point, so its segment boundaries
  can differ from what the live session would have produced; no audio is
  skipped or repeated.
- A meeting in sv waits for the background KB load before its first decode
  (seconds at launch); audio queues in memory meanwhile.
- fsync, not F_FULLFSYNC, for the PCM (SQLite's default on macOS too): a
  power cut can still lose what the drive cache holds.
- Archiving runs on the session after done: 2.2 s for a 90-minute meeting.

## P2c result (2026-10-15): meetings in the app

App code on the P2a/P2b/BarkHQ libraries, no library change. Pure rules in
BarkCore `MeetingRules` (meeting language default, capture plan, call offers,
audio retention, transcript text), 17 tests; 135 Swift tests pass. Built and
unit-tested only: nothing here has run with real audio.

Built:
- Menu: Start Meeting with no dialog. Language = last meeting's (first time the
  dictation language, Auto = sv with the Swedish model on, else en). Mode =
  the detected call app's processes, a browser tapped whole (the subtitle says
  so), otherwise mic only. Next Meeting submenu: language, and Automatic / Call
  (all system audio when no call app is detected) / In Person for the next
  meeting only. A ring icon while a meeting records; dictation shows over it.
- Detect and offer: AudioApps every 5 s while idle; "Record this call?" in a
  non-activating panel under the status item; offered once per set of input
  pids, withdrawn when the call ends; a call recorded from the menu is not
  offered afterwards.
- Recording: call = me + them, in person = room. Gap, tapSilent (one notice
  with System Settings) and a dead mic (one notice) handled; idle sleep held
  off; sleep stops capture and marks a gap, wake rebuilds capture into the same
  meeting (mic only with a silent them stream if the call app is gone); quit
  finishes the meeting, capped at 15 s, recovery covers the rest.
- Notes panel (floating, autosaved 1 s after typing), Meetings window (list,
  live transcript with Me/Them and timestamps, notes apart, copy, rename,
  delete, rejected hq upload with its message and Try Again).
- Launch: unfinished meetings recovered in the background with a provisional
  (quiet) notification, leftover audio archived, retention applied at launch
  and daily, hq drained and deletions synced. A rename of a finished meeting
  re-queues it for hq.
- Settings: Meetings tab (keep audio 7/30/90 days or forever, echo
  cancellation, hq status, Connect to hq / Disconnect, another hq address
  under Advanced) and, on the Model tab, removal of Bark 0.2's two CoreML folders
  with their size and a confirm.

Needs Erik's desk test:
- A real Zoom/Teams/Meet call: offer appears, Record works from the panel
  without focusing Bark, both streams transcribe, browser subtitle reads right.
- First call: the system audio prompt, and the "No call audio" notice opening
  the right pane (Privacy_ScreenCapture is used; unverified it lands on the
  system-audio list).
- Dictation during a meeting (two mic engines, one with voice processing).
- Lid close and wake mid-meeting: gap row, recording continues.
- Quit mid-meeting, relaunch: the meeting finishes, the quiet notification.
- hq pairing end to end once hq serves `/bark/connect`. Connect to hq uses
  https://hq.lab37.io (`HQLink.defaultBase`) unless another address is typed
  under Advanced; the base URL is stored only on that tap, so nothing is
  contacted before it.
- The Model tab reads ~/Documents only when opened; a Debug build may get the
  Files and Folders prompt there.
- Copy for approval: every new user-visible string is in the P2c report.

## S5 result (2026-10-15): diarization

Question: which of FluidAudio 0.17.7's diarizers (already a pinned
dependency) gives "who said what" for a finished meeting.

Data: six AMI test meetings (EN2002a, EN2002c, ES2004a, ES2004c, IS1009b,
TS3003c; 3.6 h, 3 to 4 speakers each) in two forms: Mix-Headset (close-talk
mix, the analogue of a call's them stream) and Array1-01 (one far-field mic,
the analogue of an in-person room mic). Reference: BUT's AMI-diarization-setup
`only_words` RTTMs. Scored with pyannote.metrics 4.1: DER with a 0.25 s collar,
overlapped speech scored (so a system that gives one speaker at a time pays
for overlap as miss). M5 Pro on a charger, other builds running beside it, so
timings are indicative. Every candidate through one harness (process
diarization only, Core ML models already compiled); data, hypotheses and
`runs.jsonl` in `~/Library/Application Support/Bark/eval/ami`.

Mix-Headset (call):

| candidate | DER % | miss | FA | confusion | per meeting | speakers right | s per audio hour | peak MB | model | speaker cap | licence |
|---|---|---|---|---|---|---|---|---|---|---|---|
| **offline (pyannote community-1)** | **19.8** | 16.4 | 1.3 | 2.0 | 12.1 to 29.9 | **6/6** | 17.8 | 990 | **22 MB** | none | CC-BY-4.0 |
| Sortformer streaming v2.1 | 25.3 | 24.2 | 0.4 | 0.7 | 13.0 to 30.3 | 5/6 | 5.7 | 1042 | 252 MB | 4 | CC-BY-4.0 |
| LS-EEND, AMI-trained | 17.2 | 9.7 | 2.0 | 5.4 | 6.3 to 25.5 | 5/6 | 14.7 | 643 | 43 MB | 4 | MIT |
| LS-EEND, DIHARD3 | 39.4 | 26.3 | 2.0 | 11.1 | 21.4 to 55.5 | 5/6 | 17.7 | 644 | 43 MB | 4 | MIT |
| Nemotron 3, offline | 24.3 | 23.6 | 0.4 | 0.3 | 12.7 to 29.0 | 5/6 | 3.0 | 692 | 193 MB | 8 | OpenMDW 1.1 |
| Nemotron 3, fast128 | 24.3 | 23.6 | 0.4 | 0.3 | 12.8 to 29.2 | 6/6 | 4.0 | 669 | 202 MB | 8 | OpenMDW 1.1 |

Array1-01 (room):

| candidate | DER % | miss | FA | confusion | per meeting | speakers right | s per audio hour | peak MB |
|---|---|---|---|---|---|---|---|---|
| **offline (pyannote community-1)** | **21.5** | 17.5 | 1.5 | 2.5 | 12.6 to 31.3 | **6/6** | 17.8 | 1023 |
| Sortformer streaming v2.1 | 27.4 | 24.5 | 0.7 | 2.3 | 13.6 to 38.1 | 5/6 | 4.7 | 1048 |
| LS-EEND, AMI-trained | 80.4 | 54.3 | 0.5 | 25.5 | 61.9 to 94.1 | 1/6 | 14.3 | 643 |
| LS-EEND, DIHARD3 | 53.0 | 30.2 | 1.9 | 21.0 | 41.7 to 70.1 | 3/6 | 16.9 | 644 |
| Nemotron 3, offline | 25.9 | 24.5 | 0.8 | 0.6 | 13.0 to 31.9 | 5/6 | 2.5 | 688 |
| Nemotron 3, fast128 | 25.7 | 24.3 | 0.8 | 0.6 | 13.2 to 30.8 | 5/6 | 3.8 | 670 |

"Speakers right": meetings where the speaker count matched (a miss was always
one too many). Peak MB is the process's lifetime peak footprint. Loading the
compiled models takes about 0.1 s once Core ML has compiled them on this Mac;
that first compile was not measured apart from the download.

What Bark actually needs is not DER but the right speaker per transcript
segment. Simulated with Bark's own rule (speech merged across pauses under
0.5 s, at most 28 s, each segment given the speaker with the largest overlap,
labels mapped one to one): an oracle diarizer gets 73.8% of the speech right,
offline 72.2 / 72.0%, Nemotron 3 73.2 / 72.8%, Sortformer 72.9 / 71.4% (call /
room). The ceiling is the segments, not the diarizer: AMI is fast back and
forth, and one pause-closed segment often holds two people. Splitting a
segment where the speaker changes (Whisper word times or the turns themselves)
is the next gain, not a better diarizer.

Pick: the offline pipeline (pyannote community-1 segmentation, WeSpeaker
ResNet34 embeddings, PLDA plus VBx clustering). Lowest DER of the general
models on both mics and the right speaker count in all 12 runs, no speaker
cap, 22 MB so it ships inside the app like Silero (no download, no Hugging
Face at runtime), CC-BY-4.0. A 90-minute meeting takes about 20 to 30 s.
Runner-up: Nemotron 3 (lowest confusion, 6x faster, 1 point closer to the
ceiling) but 193 MB, 8 speakers at most and over-counts more often; worth
re-measuring on Swedish recordings. Sortformer and LS-EEND stop at 4 speakers;
LS-EEND's AMI model is trained on AMI (its 17.2 is in-domain) and falls apart
on the far mic. VoxConverse was not run.

Not measured: Swedish. There is no Swedish multi-speaker recording yet; Erik's
recordings (an in-person meeting and a call) decide whether the pick holds,
and `mlx-eval --diarize` runs them as the app does.

### Built on the pick

- `MeetingDiarizer` (BarkEngine): a pass after the meeting is done, never
  blocking the transcript. Each stream that can hold several people (them; a
  room or in-person mic; both streams of a hybrid) is diarized from its
  archived CAF, or its PCM when archiving failed; a call's me stream is the
  user and gets `Me` without diarizing. Each segment with words gets the
  speaker with the largest overlap (BarkCore `SpeakerAttribution`), speakers
  are labelled Speaker 1...n in order of first appearance, names nil. Models
  load per meeting from the folder it is given, built directly from the
  compiled models (FluidAudio's own loader downloads what is missing).
- Models: `App/Resources/speaker-diarization` (Segmentation, FBank, Embedding,
  PldaRho, plda-parameters.json; 21 MB; every file matches the sha256 in Fluid
  Inference's provenance.json) plus its NOTICE.md and CC-BY-4.0 LICENSE.
  Bundled rather than a ModelStore manifest entry: the smaller change (a
  folder reference, as Silero), works offline, and ModelStore's URLs are still
  placeholders.
- Store v3: `meetings.diarization` pending | running | done | failed. `finish`
  sets pending in its transaction; `saveSpeakers` replaces the speakers, points
  the segments at them, marks done and queues the meeting for hq again, in one
  transaction. The migration marks finished meetings with audio pending, so
  older meetings get speakers too. A pass found running at launch was cut
  short by a crash and is marked failed, never retried (a meeting that crashes
  the diarizer cannot crash every launch); a quit puts it back to pending.
- App: `MeetingLibrary.diarize()` runs pending meetings one at a time at
  utility priority after a meeting finishes, after recovery and at launch.
  The Meetings window shows the speaker on Them and room lines ("Finding who
  said what…" until then); one click on it opens a name field, Return saves,
  an empty name restores the label, and a finished meeting goes to hq again.
  Copy Transcript uses the names.
- Shipped path on the same AMI set (`mlx-eval --diarize`, bundled models):
  DER 19.8 / 21.5%, identical to the spike, 12.5 s per audio hour.

Tests: SpeakerAttribution (overlap, ties, no overlap, numbering), store v2 to
v3 upgrade, speaker save and the cut-short rule, an hq re-push carrying the
speakers and then the name, the role and labelling rules, and an end-to-end
pass on 90 s of AMI TS3003c as a call's them stream (two people, from PCM and
from CAF: 99.5% of the speech attributed to the right person; skips without
the eval data).

Open:
- Swedish accuracy on real recordings (above).
- CC-BY-4.0 asks for attribution: the NOTICE ships in the app bundle; an
  in-app credits line (About or Settings) is Erik's call.
- The diarizer runs beside a meeting that has just started (ANE and CPU at
  utility priority); not measured against live decoding.
- Speaker turns inside one segment (see the ceiling above).

### Splitting segments at speaker changes (2026-10-16)

The ceiling above is real: a pause-closed segment often holds two people and
can only carry one speaker. Now, after diarizing, a segment whose turns show a
second speaker is cut and re-decoded (`SegmentSplit` in BarkCore,
`MeetingDiarizer` given the Transcriber):

- Cut where two speakers' stretches of at least 1 s (`minTurn`) inside the
  segment meet; a shorter interjection never cuts. The cut goes at the
  quietest 10 ms point (RMS over 50 ms) within 0.25 s of the change, or in
  the pause between the turns.
- Pieces under 1 s join a neighbour (the segmenter's short-segment rule);
  each piece is re-decoded with the segment's own model and language through
  the same decode policy, and attributed on its own.
- Never lose text: the segment stays whole when its model is not loaded, a
  piece fails or comes back empty, or the pieces hold under 90% of its words
  (`minWordShare`). The swap is one transaction with the speakers.

Measured on the same 6 AMI meetings x 2 mics, run end to end as Bark does:
each recording transcribed as a meeting (large-v3 8-bit, English, them stream
for the headset mix as a call, room stream for the far mic in person), then
the speaker pass on a copy of that store without and with splitting
(`mlx-eval --split-eval`). Speaker accuracy = share of reference speech in
segments whose label maps to the right person (labels mapped one to one).
WER against AMI's manual word annotations (whole meeting in time order,
lower case, punctuation and fillers uh/um/hmm/mm/ah/oh dropped on both
sides); cpWER = WER per speaker under the best speaker mapping, so it counts
both words and attribution. AMI is disfluent crosstalk and the normaliser is
simple, so compare before and after, not the absolute WER.

| | call (headset mix) | room (far mic) |
|---|---|---|
| speaker right, before | 68.9% | 69.0% |
| ceiling without splitting (perfect labels on Bark's segments) | 70.2% | 70.6% |
| **speaker right, after** | **78.7%** | **77.1%** |
| perfect cuts at the reference changes, our diarizer | 79.8% | 79.1% |
| perfect cuts, perfect labels | 84.1% | 84.0% |
| WER before / after | 26.7 / **26.2** | 31.4 / **31.4** |
| cpWER before / after | 52.2 / **36.7** | 54.2 / **42.4** |
| words before / after | 29,688 / 29,972 | 28,699 / 28,980 |
| segments split / pieces / kept whole | 254 / 720 / 33 of 981 | 218 / 612 / 53 of 1,026 |
| speaker pass, s per audio hour, before / after | 11 / 93 | 12 / 92 |

(The 73.8% ceiling above was a simulation on reference-built segments; on
Bark's own Whisper segments it is 70.2 / 70.6%.) Attribution rose in all 12
runs (EN2002a 54 to 65%, TS3003c 86 to 92%) and per-meeting WER moved by -1.1
to +0.2 points. The split gets within 1 to 2 points of what perfect cut
points would give with this diarizer; the rest is the diarizer itself.

Thresholds from the sweep (without the word guard): `minTurn` 0.5 and 1.0 gave
the same accuracy (79.7 / 78.7%), 1.5 and 2.0 slightly less, so 1.0. Without
the guard the room mic's WER got worse (31.4 to 32.3): splits that lost words
were the ones that hurt. Reverting a split whose pieces hold under 80 / 90 /
100% of the words gave room WER 31.9 / 31.4 / 30.9 at 77.7 / 76.6 / 72.0%
speaker accuracy; 90% is the share that keeps WER from getting worse on
either mic at the smallest cost in accuracy (the table is the implemented
guard, re-run).

Eyeballed 20 random splits on the call mix: the cuts land between sentences
and the pieces read naturally, for example ES2004a "...another fantastic
PowerPoint presentation." / "Just a quick thing about what you were saying..."
and IS1009b "Could you go back to that slide...?" / "It's actually there now.
There on the screen." / "This one? Yeah, okay, thank you." Re-decoding a short
piece sometimes changes a word ("the GUI" became "the Giri", "meeting" became
"music") or drops punctuation, and sometimes recovers words the long decode
cut off ("...look carefully into the design though."). Two neighbouring pieces
can end up with the same speaker when the diarizer disagrees with itself.

Cost: about 80 s of extra post-pass per audio hour, almost all re-decoding
(a 90-minute meeting gets its speakers about 2 minutes later). The re-decodes
share the MLX queue with dictation, one piece (at most 28 s of audio) at a
time, so a dictation released during the pass can wait up to one piece's
decode; not measured. When no voice model is loaded the pass runs without
splitting. Swedish is unmeasured, as for S5.

Dictation goes first (2026-10-16): the re-decodes, live meeting decoding and
recovery all run on the MLX queue dictation uses, so they now yield to it.
The queue has two priorities: a dictation's decodes run before any queued
background decode, and a decode already running finishes (MLX cannot be
interrupted). Background decodes also wait at a gate while any
DictationSession is open (created at press, closed on finish, cancel or
release of the session), so they never start a new piece mid-dictation. Live
meeting decoding pauses during a dictation too; its backlog drains at about
16x real time afterwards (P2a). The Swedish model's background load runs at
background priority.

Measured with `mlx-eval --pipeline --realtime 1 --language sv --gap 2` on
dict-sv (60 clips, KB 8-bit, 2 s between dictations as a person would), idle
and with `--background-split` running the splitting speaker pass on the
transcribed AMI ES2004a store in a loop (6 passes, 282 pieces re-decoded
during the run):

| release to final | idle | speaker pass running |
|---|---|---|
| p50 | 0.54 s | 0.55 s |
| p95 | 0.91 s | 1.01 s |
| max | 1.11 s | 1.54 s |

Both stay inside the D3 target (p50 under 1.0 s, p95 under 1.5 s). What is
left is a piece already decoding when a dictation is released, and the
diarizer's own Core ML work, which is not on the MLX queue.

## Memory cap (2026-10-16)

P2a's landmine 1: MLX's buffer cache grows a meeting process to ~6.8 GB peak while
MLX active memory stays ~4.2 GB. mlx-swift's `Memory.cacheLimit` (bytes; the MLX
default is the memory limit, effectively unlimited; 0 disables the cache, not the
same) caps it. `mlx-eval --cache-limit-mb <n>` sets it at process start. Measured
on the M5 Pro on its 140 W charger, nothing else on the GPU, one run per limit,
unlimited first and last so drift shows. Meeting: `--meeting --speed 10 --minutes
30` (both 8-bit models). Dictation: `--pipeline --realtime 1 --model swedish8
--language sv` on dict-sv, release-to-final p50/p95 as score.py computes them.
Data: `~/Library/Application Support/Bark/eval/memcap/`.

Meeting, 30 audio minutes at 10x:

| cache limit | peak footprint | MLX peak active | max cache seen | CPU s / audio min | finish to done | max backlog |
|-------------|----------------|-----------------|----------------|-------------------|----------------|-------------|
| unlimited (first) | 6.49 GB | 4.20 GB | 2.69 GB | 3.1 | 1.27 s | 23.4 s |
| 2048 MB | 6.05 GB | 4.20 GB | 2.15 GB | 2.8 | 1.26 s | 18.0 s |
| 1024 MB | 5.05 GB | 4.19 GB | 1.08 GB | 2.4 | 1.20 s | 33.5 s |
| 512 MB | 4.91 GB | 4.18 GB | 0.54 GB | 3.1 | 1.60 s | 18.0 s |
| 256 MB | 4.87 GB | 4.18 GB | 0.27 GB | 2.5 | 1.39 s | 19.0 s |
| unlimited (last) | 6.50 GB | 4.20 GB | 2.70 GB | 2.2 | 1.19 s | 18.0 s |

Dictation, dict-sv release to final:

| cache limit | p50 | p95 |
|-------------|-----|-----|
| unlimited (first) | 0.53 s | 0.86 s |
| 2048 MB | 0.57 s | 1.20 s |
| 1024 MB | 0.53 s | 0.85 s |
| 512 MB | 0.62 s | 0.81 s |
| 256 MB | 0.49 s | 0.63 s |
| unlimited (last) | 0.50 s | 0.63 s |

- The cache tracks each cap exactly (2048 MiB reads as 2.15 GB) and the backlog
  drains to 1.2 s of audio at stop in every run; thermal nominal throughout.
- Baseline drift: p50 0.53 to 0.50 s, p95 0.86 to 0.63 s (later runs faster). The
  2048 MB p95 (1.20 s) and 512 MB p50 (0.62 s) sit inside that noise and are not
  monotonic in the cap; 256 MB matches the last baseline exactly (0.63 s p95).
- An identical matrix run earlier that evening while another MLX eval shared the
  GPU showed +56%/+61% baseline drift, thermal critical and dictation outliers to
  9.8 s, and was discarded; the first/last baseline pair is what caught it.

**Choice: 256 MB.** Dictation p50/p95 stay at or under both unlimited baselines,
the meeting backlog stays bounded (max 19.0 s of audio, finish to done 1.39 s),
and peak footprint drops from ~6.5 to ~4.9 GB. Set as `Transcriber.mlxCacheLimit`
(256 * 1024 * 1024), applied once in `Transcriber.start()`. Note for mlx-eval:
pipeline and --meeting runs re-pin this value in start(), so --cache-limit-mb now
governs engine-only runs only.

## S6 result (2026-10-16): vocabulary prompting

Question: does an initial prompt of names and terms raise how often spoken terms
come out right, and how often does the model write prompt words that were never
said? Engine-only on KB-Whisper 8-bit (Swedish) and large-v3 8-bit (English),
M5 Pro on AC, nothing else on the GPU.

Method. `Vocabulary.encode` is our own byte-level BPE from tokenizer.json
(Whisper's split regex, merge ranks, no added prefix space, never a special
token). Landmine found building it: **KB's tokenizer.json carries BPE
`dropout: 0.2`**, which HF tokenizers samples at encode time, so it hands out
random token ids; null it before any parity work. The two tokenizers' vocabs
and merges are byte-identical, so both encode the same. `Engine.transcribe` and
`transcribeTimestamped` take an optional `prompt`, laid out exactly as
mlx_whisper: `[sotPrev] + encode(" " + prompt.trimmed).suffix(n_text_ctx/2 - 1)
+ [sot, language, transcribe, (noTimestamps)]`; the no-speech probability is
read at sot's position in that sequence (index 0 only coincides without a
prompt). Empty prompt is byte-identical to before (fleurs-sv 59/59, fleurs-en
60/60 on the 8-bit models). Parity: a 27-string fixture against HF tokenizers
matches exactly on both tokenizers; against mlx_whisper 0.4.3
(`initial_prompt`, temperature 0) 10 of 10 clips match exactly per language.

Prompts per clip (`eval/s6_prompts.py`, seeded): a clip's terms are capitalised
mid-sentence words plus hyphenated or digit-bearing tokens, deduplicated per
set (pools: fleurs-sv 92, fleurs-en 137). Conditions: `none`; `own+40` (own
terms plus 40 others, "A, B, C"); `own+40-glossary` (same draw prefixed
"Glossary: "); `own+150` (size test; the fleurs-sv pool only holds 92, so it
ran at 92); `40` (others only, none in this clip's reference). Sets: fleurs-sv
and dict-sv on swedish8, fleurs-en and dict-en on general8, plus noise and
short08 under `40`. `eval/s6.sh` into `eval/s6`, scored by `eval/s6_score.py`
(score.py's normaliser). A first matrix was discarded for GPU contention (a
test run shared the machine); all tables below are one clean rerun, and every
speech-set transcript is identical to the discarded run's, so WER and recall
are solid. `none` ran first and last on fleurs-sv: WER 5.80% both times, p50
0.47 vs 0.52 s.

| fleurs-sv (59) | WER | delta | term recall | decode p50 |
|---|---|---|---|---|
| none | 5.80% | - | 70/91 (77%) | 0.47 s |
| own+40 | 6.53% | +0.73 | 71/91 (78%) | 0.52 s |
| own+40-glossary | 6.61% | +0.81 | 71/91 (78%) | 0.61 s |
| own+150 (92 terms) | 7.01% | +1.21 | 72/91 (79%) | 0.58 s |
| 40 | 6.45% | +0.64 | 71/91 (78%) | 0.60 s |
| none-last | 5.80% | +0.00 | 70/91 (77%) | 0.52 s |

| dict-sv (59) | WER | delta | term recall |
|---|---|---|---|
| none | 5.96% | - | 69/91 (76%) |
| own+40 | 6.61% | +0.64 | 71/91 (78%) |
| 40 | 6.53% | +0.56 | 71/91 (78%) |

| fleurs-en (60) | WER | delta | term recall | decode p50 |
|---|---|---|---|---|
| none | 4.56% | - | 139/151 (92%) | 0.41 s |
| own+40 | 4.63% | +0.07 | 141/151 (93%) | 0.41 s |
| own+40-glossary | 4.78% | +0.21 | 141/151 (93%) | 0.44 s |
| 40 | 4.78% | +0.21 | 137/151 (91%) | 0.43 s |

| dict-en (60) | WER | delta | term recall |
|---|---|---|---|
| none | 4.35% | - | 139/151 (92%) |
| own+40 | 4.49% | +0.14 | 142/151 (94%) |
| 40 | 5.06% | +0.70 | 137/151 (91%) |

Term recall counts a clip's own terms in the hypothesis (normalised,
case-insensitive). The recall gains are single clips: "10 agenter" for "tio"
(1671 sv), "Shekhar" for "Shekar" (1669 en), "SANParks" for "sand parks" (1707
en, in the prompt). The WER cost is spread over ordinary words: prompted runs
split compounds ("centralregering" became "central och regering", 1673), drop
small words ("ett", 1660) and take glossary casing onto common nouns
("läckan" became "Lekan", 1665).

Insertions (prompt terms in the hypothesis but never said):

| where | count | per 100 prompt terms |
|---|---|---|
| all speech sets, all conditions | 3 | 0.01 |
| of which short08-en/40 | 3 | 0.12 |
| short08-sv/40, noise, dict, fleurs | 0 | 0.00 |

Every prompt-caused insertion: short08-en 1664 (a clip that decodes EMPTY
unprompted) answered its 40-term prompt with "...why you would degrade
Americans makes you all the", inserting "Americans" and "All"; short08-en
1666's clean unprompted decode gained "Vigil" mid-sentence. Two more flagged
terms are parenthesised acronyms in the written reference that the prompt
brought out: "SANParks" (1707, a recall win: unprompted wrote "sand parks")
and "CEP" (1703 sv, own+150 only; unprompted drops it, so plausibly spoken
unclearly, not said, or said as letters). Insertions the unprompted run also
writes are not the prompt's doing and are excluded above: "USGS" and "I"
(FLEURS refs are abridged) and "75,6"/"62,2" (spoken, missing from ref 1682).

Noise and short clips under `40`: KB stays at 0 words on all 28 noise clips
even with 40 Swedish terms in the prompt. large-v3 produces text on 27 of 28
noise clips (94 words of its usual "Thank you for watching!" class, 0 prompt
terms inserted; unprompted it produced 40 words), and the Silero gate rejects
all of these in the pipeline. short08-en with a prompt turns 5 unprompted
empties into 0 empty, partly by writing prompt words (the insertions above);
short08-sv has 1 empty (0 unprompted), 0 insertions.

Decode cost: paired per clip against `none`, p50 +0.03 s (en) and +0.04 s (sv)
at ~40 terms, +0.11 s at 92 terms; the prompt is prefill only, generation is
unchanged. p95 could not be measured cleanly tonight: isolated system stalls
hit individual clips in both matrices (the none/none-last pair shows it), so
the p95 columns in `eval/s6/report.txt` are noisy; p50 and the paired deltas
agree across runs.

**Recommendation: do not ship prompting for dictation as measured.** On read
speech it buys 1 to 2 term-recall points (on names the model mostly already
knows) for 0.6 to 1.2 WER points on Swedish and 0.1 to 0.7 on English, and the
cost grows with prompt size. The insertion risk is real but small and
concentrated in short, uncertain audio. If Erik's real clips (the D7 list:
Leadfabriken, Tegen, client names) show the upside this set cannot measure,
the format to use is: a bare "A, B, C" term list (the "Glossary: " framing
scored slightly worse on both languages), at most about 40 terms (WER cost
roughly doubles from 40 to 92), terms only, never sentences, and no prompt on
audio under about 2 s (all genuine insertions happened on 0.8 s clips). The
prompt adds under 0.05 s of prefill at that size, inside D3's budget, and it
does not change the noise story: KB silent, large-v3 gated by Silero.

Honest limits: FLEURS names are mostly famous ones the model already knows,
so the gain on rare in-house names is underestimated; the insertion risk is
what this set measures well. Sets are read speech, not dictation; the term
extractor also picks up junk terms ("I", bare numbers), which is realistic for
an hq-fed list. `own+150` ran at 92 terms because the fleurs-sv pool holds
only 92.

## Dependency pass (2026-11-08)

Branch `deps`. Mac Studio M5 Max, eval data rebuilt, so every number here is
before/after on this machine and does not compare to the M5 Pro tables above.
`p1a.sh q8` before and after each step; timings ran on AC with no other
worktree building (the baseline run overlapped sibling builds for a minute).

- **Sparkle 2.10.1**, **WhisperKit spike tools deleted** (bark-eval,
  stream-eval, argmax-oss-swift). `mlx-eval` now loads Silero from
  `App/Resources/silero-vad`; nothing fills FluidAudio's cache any more.
- **FluidAudio 0.18.2**, `Diarizer` trait only (no Nemo/TTS code linked).
  0.18 flipped `exclusiveSegments` to false; `MeetingDiarizer` pins it true.
  AMI (6 meetings, collar 0.25, overlap scored): RTTMs identical to 0.17.7,
  DER 19.8% mix-headset / 21.5% array1, right speaker 69.9 / 69.6 (oracle
  71.3), speaker count 6/6. Non-exclusive: DER 15.5 / 17.9 but right speaker
  70.0 / 69.7; the DER gain is overlap credit SpeakerAttribution cannot use,
  so it stays off. p1a WER unchanged.
- **mlx-swift 0.33.0** (core 0.32.4): no source change; weight format
  unchanged, so `quantize.py` stays on mlx 0.32.3. Transcripts identical
  except one deterministic change on a 0.8 s clip (short08-sv 1691) and the
  known run-to-run flips (long-sv 1680, short08-en 1675, dict-sv 1660).

| q8 | base | FluidAudio 0.18.2 | mlx-swift 0.33.0 |
|----|------|-------------------|------------------|
| fleurs-sv/swedish WER | 5.81% | 5.81% | 5.81% |
| fleurs-sv/general WER | 8.99% | 8.99% | 8.99% |
| fleurs-en/general WER | 4.71% | 4.71% | 4.71% |
| dict-sv / dict-en WER | 5.89 / 4.71% | 5.89 / 4.71% | 5.81 / 4.71% |
| dict-sv r2f p50 / p95, real time | 0.36 / 0.75 s (not quiet) | 0.32 / 0.43 s | 0.31 / 0.41 s |
| dict-en r2f p50 / p95, real time | 0.40 / 0.66 s (not quiet) | 0.26 / 0.34 s | 0.26 / 0.38 s |

**whisper.cpp release wait (measurement only).** whisper.cpp 1.9.5
(Homebrew) `whisper-server`, KBLab GGML (fp16), `-l sv`, warm, one POST per
dict-sv clip; the wait is the POST's wall time, a one-shot decode of the
whole clip after release.

| dict-sv | WER | release wait p50 / p95 |
|---------|-----|------------------------|
| whisper.cpp KB, greedy (`-bs 1`) | 6.43% | 0.47 / 0.62 s |
| whisper.cpp KB, beam 5 | 6.36% | 0.56 / 0.76 s |
| MLX KB 8-bit, whole clip at once through DictationSession | 5.81% | 0.36 / 0.48 s |
| MLX KB 8-bit, fed in real time (Bark's actual wait) | 5.81% | 0.31 / 0.41 s |

whisper.cpp is no longer 3x behind as on WhisperKit, but MLX is still faster
and more accurate, and Bark's segmenting means the real wait is only the last
segment.

**Qwen3-ASR 1.7B on Swedish (measurement only).** `mlx-community/Qwen3-ASR-1.7B-bf16`
via mlx-audio 0.6.4, language forced to Swedish, scored with `score.py`'s
normalizer: **fleurs-sv WER 19.92%** against KB's 5.81%. Not a candidate for
Swedish.

## Dependency pass (2026-12-04)

Only FluidAudio had a newer stable release. mlx-swift 0.33.0, Sparkle 2.10.1
(2.11.0 is a beta) and swift-numerics 1.1.1 are still the newest.

- **FluidAudio 0.18.5** (from 0.18.2). Its VAD folder is unchanged, so Silero
  and p1a are untouched. The offline diarizer now releases Core ML outputs per
  embedding batch, and the audio loader behind `makeDiskBackedSource` was
  rewritten. AMI, both sets, 12 files: RTTMs byte-identical to 0.18.2. Speed
  not compared: the Mac was busy (32 to 39 s per set against 28 s on a quiet
  Mac in November, about 350x real time either way).
- **prep.py**: pyarrow 26.0.1, soundfile 0.14.0, numpy 2.5.5. All 898 clips
  rebuilt with the new pins hold the same samples as the existing sets (the
  files differ only in libsndfile's PEAK timestamp).
- **Not bumped, on purpose.** whisper-normalizer 1.0.1 changes the English
  normalizer: the same transcripts score 4.31% where 0.1.15 scores 4.71%
  (fleurs-en), so every English number above and `baseline-mlx.json` would stop
  comparing. `quantize.py` stays on mlx 0.32.3, the version that built the
  weights the manifests checksum (0.32.5 is out).
- xcodegen 2.49.0 on the build Mac (was 2.46.0); the app builds.
