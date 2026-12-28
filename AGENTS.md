# SpeechKit

A public SwiftPM library with three products: `SpeechKit`, optional
`DictationLibrary` and optional `SpeakerRecognition`. It targets iOS 26 and macOS 26 with Swift 6.4.

## Ownership

| Path | Owns |
| --- | --- |
| `Package.swift` | Products, minimum platforms, test resources; no Xcode project or Tuist |
| `SpeechKit/Sources/Transcription` | Provider-neutral contracts, provider adapters, realtime sessions and durable recording |
| `SpeechKit/Sources/Synthesis` | Typed synthesis providers, streaming and playback |
| `SpeechKit/Sources/Shared/Networking` | Router/relay access, URLSession factory and bounded transports |
| `DictationLibrary/Sources` | Account-fenced capture, CloudKit publication and explicit archive replication |
| `SpeakerRecognition/Sources` | Device-local speaker model, watcher, label filtering, profile store and history replay |
| `SpeechKit/Tests`, `DictationLibrary/Tests`, `SpeakerRecognition/Tests` | Offline Swift Testing suites and opt-in live provider tests |
| `.github/workflows`, `.xcode-version` | Hosted CI, release admission, publication and CI toolchain |

## Commands

| Command | Purpose |
| --- | --- |
| `just` | List commands |
| `just build` | Build all products for macOS with SwiftPM |
| `just test` | Run offline tests (`swift test --jobs 4`) |
| `just build-ios` | Compile all products for generic iOS without signing |

Local commands use the selected Xcode. CI selects `.xcode-version` through
`scripts/select-xcode`. Put local diagnostics in ignored `.local/`; never commit
credentials, personal configuration, raw provider output or recordings.

## Invariants

- Transcription and synthesis are sibling capabilities. Provider adapters own
  wire formats, limits and finalization; core APIs remain provider-neutral.
- `SpeakerRecognition` owns recognition policy and its compiled model. Apps own
  settings, account isolation, profile directory, diagnostics and history decoding.
  Word timing in core `SpeakerPhrase` is typed from the audio start; adapters
  translate wire formats. Profiles never leave the caller's isolated directory.
  `VoiceCheck` owns live finalization and batch filtering. Its caller supplies
  the added wait budget and maps public failures into app diagnostics. Its label
  fetch receives the admitted 16 kHz mono PCM16, so uploads and embeddings use
  the same samples without a caller-owned second buffer. A late
  reply cannot replace delivered text; pre-delivery cancellation prevents
  delivery, and post-delivery teardown preserves learning. Retire the store
  before replacing an account. Retirement and Forget My Voice revoke late
  filtering and learning; teardown after delivery preserves learning.
  Doubt or failure keeps everyone's text. Regenerate the single committed model
  with `just speaker-model`; `scripts/check-speaker-model` checks its binary,
  conversion script and reference fixture against the committed checksum.
- `SpeechProviderAccess` owns credential placement. All requests use its router
  or caller-owned relay and the shared URLSession factory. No personal endpoint,
  provider credential or key-file path belongs in the package.
- Realtime finalization promises all committed audio's text. Keep ordered input,
  bounded buffers, explicit cancellation and cleanup; never silently truncate.
  Progressive uploads own an 8 s no-progress watchdog; the realtime adapter
  advertises an 8 s finalization allowance before unprocessed audio. Azure
  saved-audio uploads use the same upload watchdog and a 30 s response deadline.
  Keep those limits out of shared URLSession configuration. Speech upload metrics
  contain connection timings and byte counts only, never headers or payloads.
- Recording writers keep a durable original before provider work. Format version
  1 headers and 8 MiB archive chunks are persistent contracts. Never delete audio
  because its metadata is unreadable or an upload merely started.
- DictationLibrary owns account leases and publication. The caller supplies the
  CloudKit container and an isolated local directory. Account changes never
  adopt another account's captures. A capture planned while the account is
  unconfirmed records the last verified account as `expectedAccount` and is
  assigned only after a pass re-verifies that same account; under any other
  account it stays local and keeps waiting. A capture with neither stamp nor
  expectation (an unverified plan, or any capture from before 0.11) is assigned
  to the confirmed account by the next pass once sealed and its writer finished,
  unless `account.json` records a switch from a different account (`since`,
  kept across sign-out) after the capture started; those stay local and
  unlisted. There is no manual assignment or release API. `CKAccountChanged`
  alone never ends a session. Each publication pass releases the current
  account's oldest fully acknowledged originals until the store is at most half
  full, so capture never stops for audio CloudKit already holds; this is the
  only release path. Unacknowledged, held and other-account originals are never
  released, and an original is released only after CloudKit confirms its
  capture and chunk records.
- Pending captures are sealed, unpublished and owned by, or awaiting, the
  current account; status and publication share that predicate. Each pass recovers interrupted
  captures before verifying its account, sends pending selected results, then
  publishes newest first, captures that stopped an earlier pass last. The last
  audio chunk, the capture and its saved results go in one atomic request, so
  one dictation is one iCloud write; earlier chunks go first, one per request.
  Record types, names and payloads are unchanged, and readers accept any order.
  A refused batch is resent record by record in that order. Only a `.selected`,
  nonempty, non-failure result of a capture stamped for the confirmed session
  with recoverable audio may precede its capture, sent alone when the original
  is unsealed after 2 s, over 1 MiB or already uploading without it, or when the
  audio took over 5 s or failed (later texts then go alone until audio is fast
  again); never send
  an unfiltered parent, an unmarked result or text without recoverable audio
  early. A pass waits at most 10 s for the first result of a fresh, small,
  uninterrupted capture. After a successful send,
  persist its receipt even if cancelled, fenced by the account and the receipt
  generation, by merging it into the durable set on the actor; never write a
  receipt set loaded before a suspension, and never send a record in flight.
  Pass-wide CloudKit/account failures stop publication and reclamation; other
  errors remain typed capture failures. `BoundedCloud` gives every CloudKit call
  a deadline sized by its bytes; never call `CloudKitLibrary` past it, because
  one call that never returns stops every later upload. The store owns retries between passes
  (2 s to 5 min backoff, Retry-After first), including re-fetching a profile
  the current session failed to fetch, and reports every pass through
  `publicationOutcomes()`; hosts own logs and background execution and need no
  retry control.
  Empty finished captures with results remain available to late writers in the
  same store; recovery removes them after reopening. No-audio captures without
  results are removed by recovery on the store actor.
- The store's account is one state: unknown, signed out, unconfirmed, or
  confirmed with or without a fetched profile. Derive the session and every
  confirmation check from it; never add a flag beside it. The storage limit
  refuses only new recordings, more recorded audio and downloaded originals:
  text, receipts, catch-up and sealing are always written.
- One store holds the exclusive producer lock before reading its directory.
  Claim interrupted captures on the actor before sealing off actor.
  The store owns an in-memory capture index: loaded
  off the actor on first use, never persisted, never authoritative over disk.
  An operation marks each capture it changed for re-reading once it finishes;
  unsealed captures and failed reads are re-read on every use; settled captures
  are re-read only by a new store, so out-of-process writers require reopening
  it. The index only picks candidates: a decision that changes disk, such as
  publishing, resetting receipts or releasing an original, re-reads the capture
  from disk first. Each failure source clears or replaces only its own
  failures. Publication checks immutable record receipts before opening payloads.
- `DictationArchive` keeps a derived, rebuildable catalog per partition. Every
  reader write runs in a mutation scope (dirty marker, write, catalog, marker
  removal); any doubt rebuilds the catalog from disk, and the catalog
  generation in `state.json` detects writes by older versions. Never make the
  catalog authoritative over disk or skip the scope for a new write path.
  Records skipped as `problems` are re-fetched once per reader instance and
  partition; never drop a problem without that fetch. Result-only folders are
  catalogued and delivered as unpaired results; export, reseed and replication
  account for them and an export is never complete while one exists. Close
  the mutation scope per fetched page before the next network wait.
- Recent sharing is iOS-only, opt-in per store, and never authoritative: the
  private store and CloudKit stay the source of truth and losing the group
  loses nothing. Only the publisher writes items; either role cleans up. Every
  group mutation that can race with cleanup runs under the group lock with no
  suspension, copying and hashing outside it and revalidating generation,
  reservation, consent and confirmation before install, manifest last. Reads
  and copies require the confirmed session, an unchanged confirmation
  generation and consent (`archiveEnabled`, the capture's frozen plan, no
  explicit off). A stale cached profile never clears an explicit off, and
  re-enabling never republishes earlier captures. No plan, dictionary or
  identifier enters the group; keep its limits, seven-day expiry and
  departure purge.
- Local-only fields stay optional and out of published payloads, and persisted
  formats stay readable by the released versions consumers still ship; add a
  decoding test with a released-format decoder for each new field.
- Every target builds with `NonisolatedNonsendingByDefault`, so a nonisolated
  async function runs on the caller's actor. Mark `@concurrent` any nonisolated
  async function whose CPU or file work grows with an audio, image or archive
  payload; actor methods stay on their actor. Callback types run on whichever
  actor invokes them, such as the player's playback callbacks.
- Speaker recognition separates profile contrast (whether labels are useful)
  from profile-independent voice coherence (whether a recording may teach).
  Keep the newest 24 eligible samples, including coherent mismatches. Derive
  the owner from a strict majority. Ties and conflicting voices keep everyone.
  Older history must never evict a newer live sample.
  A transcript without words, or one that marks another speaker, never
  teaches. A successful labelled pass can only withhold learning: multiple speakers or
  any dropped label prevent learning. The standalone
  coherence gate always applies, including when the reply attributes all speech
  to one speaker.
  The caller states whether its transcript breaks lines at speaker turns; the
  package owns what such a break means: it requests labels and lets the filter
  drop a label under 1 s when the user is also recognized.
  Callers own transport wait budgets; every attempted labelled check reports its
  elapsed time and timeout keeps everyone's text.
- Whatever the package can do automatically (sync, ownership, uploads,
  storage, retries) happens without a host control. The only user decisions
  are the profile's `archiveEnabled`, Transcribe Again and restoring after an
  intentional iCloud deletion; add no API that asks for another.
- Check provider request fields on the request intercepted from the public
  adapter. When testing audio reclamation, require the entry to survive before
  checking that its original is gone.
- Tests use Swift Testing and synthetic inputs. Default tests stay offline;
  optional paid suites use environment-provided router or relay access. Audio
  fixtures and diagnostics are local and ignored. Do not publish transcripts.
  Changed external API behavior requires a successful live test through the
  public provider/session/engine with the consumer's route, model and nonempty
  options before handoff or release. Missing credentials and skipped tests do
  not pass that gate.

The [architecture record](docs/architecture.md) and [API guide](docs/api-guide.md)
carry the longer contracts. Preserve them when behavior changes.

## Release

Pushes to `main` and pull requests run offline macOS tests and an unsigned iOS
build on the hosted `xcode-27` runner. Linux is deliberately excluded because
the products import Apple-only audio, locking and CloudKit frameworks.

Push an annotated MAJOR.MINOR.PATCH tag on `main`, higher than every existing
version tag. Every tag push triggers `release.yml`; admission rejects other
tags and waits up to 35 minutes for successful push CI on that exact commit.
It fails after two minutes if the commit has no push CI run. The downstream
Ubuntu publisher alone has `contents: write`; it executes no package code and
publishes the annotation verbatim as release notes, with the bare version as
the title. It checks current tags so a superseded run cannot replace Latest.

Tags are immutable. Rerun failed jobs for transient failures while the tag is
newest; ship fixes as the next patch. Consumers choose their version pins, so
rollback means selecting a previous tag rather than moving one. There are no
app archives, signing credentials, self-hosted runners or deployment services.
