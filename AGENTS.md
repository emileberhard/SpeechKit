# SpeechKit

A public SwiftPM package: the `SpeechKit` library, the optional
`DictationLibrary`, `SpeakerRecognition`, `VoiceLibrary`, `SpeechDetection`,
`VoicePrints` and `SpeakerSeparation`, and the `speechkit` command for scripts and
other languages. It targets iOS 26 and macOS 26 with Swift 6.4; `SpeechKit`,
`SpeechDetection`, `VoicePrints`, `SpeakerSeparation` and the command also run on
Linux.

Read the part of [docs/architecture.md](docs/architecture.md) or
[docs/speaker-recognition.md](docs/speaker-recognition.md) that covers what you
change: they hold the contracts, the measurements and the rejected alternatives.
[docs/api-guide.md](docs/api-guide.md) is what callers rely on. Update them with
the behavior.

## Ownership

| Path | Owns |
| --- | --- |
| `SpeechKit/Sources/Transcription` | Provider-neutral contracts, provider adapters, realtime sessions and durable recording |
| `SpeechKit/Sources/Shared/Networking` | Credential placement, router and relay access, the URLSession factory, response checks and bounded transports |
| `SpeechKit/Sources/Shared/Linux` | What Foundation lacks on Linux: the WebSocket client, uploads and logging |
| `DictationLibrary/Sources` | Account-fenced capture, CloudKit publication and explicit archive replication |
| `SpeakerRecognition/Sources` | The speaker model, recognition policy, voice profiles and history replay |
| `VoiceLibrary/Sources` | Sharing the learned voice through the dictation library's iCloud zone |
| `SpeechDetection/Sources` | Whether a frame of audio is speech: Silero VAD's weights and their evaluation |
| `VoicePrints/Sources` | What a voice print is and how two of the same model compare |
| `SpeakerSeparation/Sources` | Running NeMo-Speech.cpp and ONNX Runtime models for who speaks when and voice prints |
| `SpeakerSeparation/CNemoSpeech`, `COnnxRuntime` | The C headers of the two engines, as their versions ship them |
| `SpeechKitCommand/Sources` | The `speechkit` command's options, file decoding and JSON; everything else belongs in a library product |

Adapters own wire formats and limits; core APIs stay provider-neutral. Apps own
settings, account isolation, directories, diagnostics and background time.

## Work

`just` lists the commands; they build with the Xcode in `.xcode-version`, like CI.
Regenerate the committed models only with `just speaker-model` and `just speech-detector`.
`ONNXRUNTIME_LIBRARY` names the runtime the `VoicePrinter` tests need; without it they are skipped.

This repository is public. Keep local diagnostics in ignored `.local/`, and never
commit credentials, personal endpoints or configuration, raw provider output,
transcripts or recordings.

Default tests stay offline with synthetic input. Changed external API behavior
also needs a passing live test through the public provider, session or engine,
with the consumer's route, model and nonempty options, before release. Missing
credentials and skipped tests do not pass that gate. Check request fields on the
request intercepted from the public adapter. When testing audio reclamation,
require the entry to survive before checking that its original is gone.

## Rules a change can break unnoticed

- **Audio is never lost.** It is on disk before provider work starts. Unreadable
  metadata or a started upload never justifies deleting it. Only a
  publication pass frees an original, after CloudKit confirms its capture and chunks.
- **Realtime text is never silently cut.** Finalization covers all committed
  audio; overflow and stalls fail visibly.
- **Accounts never mix.** Assign a capture only as "Account continuity" in the
  architecture record allows. Recheck the account and session after each suspension.
  Derive the session and confirmation from the single account state.
- **Storage limits govern new audio.** Keep sealing, writing receipts and text,
  and catching up even when recording and downloading originals must stop.
- **Disk is authoritative.** The store's index and the archive's catalog only pick
  candidates: re-read a capture before changing it. Every archive write runs in a
  mutation scope, closed before the next network wait.
- **Receipts merge.** Merge a receipt into the durable set on the actor, even after
  cancellation. Never write back a set loaded before a suspension.
- **Stored formats stay readable by released versions.** New fields are optional,
  local-only ones stay out of published payloads, and each gets a decoding test with
  a released-format decoder.
- **Recent sharing is never authoritative.** Change the group only under its lock
  with no suspension, revalidate before installing, and write the manifest last. An
  explicit off wins over any cached profile.
- **Speaker doubt keeps everyone's text**, and nothing after delivery changes the
  text. Only the standalone coherence gate admits a sample; labels can only
  withhold learning.
- **The package decides what it can.** Sync, ownership, uploads, storage and retries
  need no host control. The only user decisions are `archiveEnabled`, Transcribe
  Again and restoring after an intentional iCloud deletion.
- **A lost reply is never requested again.** `transcribeTimed` repeats a request only
  after a status that says it failed, because the provider may already have done and
  billed the work.
- **The command's options and JSON are a contract with scripts.** Add fields; rename
  or remove one only in a major version.
- **`@concurrent` is deliberate.** Targets build with `NonisolatedNonsendingByDefault`,
  so mark any nonisolated async function whose CPU or file work grows with a payload.

## Release

CI runs the offline tests on macOS and Linux and unsigned iOS builds in parallel.
Push an annotated MAJOR.MINOR.PATCH tag on `main`, higher than every existing one,
after CI passes on that commit; its message, a Markdown list, becomes the release
notes. `release.yml` rejects any other tag and waits up to 35 minutes for that CI.
Rerun failed jobs for a transient failure while the tag is newest; ship a fix as
the next patch. Consumers pin exact versions, so rollback means an earlier pin.
