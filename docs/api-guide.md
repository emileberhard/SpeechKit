# SpeechKit

Reusable Swift speech recognition library for iOS and macOS with
provider-neutral batch and realtime transcription APIs.

Transcription supports pluggable batch and realtime providers:
- OpenAI audio transcriptions
- Azure Speech / MAI-Transcribe-2.5 and 2 (batch and progressive upload)
- AssemblyAI Universal-3.5 Pro async and v3 realtime streaming
- ElevenLabs Scribe v2 (batch)
- Gemini audio transcription (generateContent inline audio)
- Gemini 3.5 Transcribe (Interactions + Files APIs)
- Gemini 3.5 Transcribe Live
- ElevenLabs Scribe v2 Realtime session API
- OpenAI Realtime transcription session API

`DictationRecordingStore` saves dictation audio to disk while it is recorded, so
process interruption or failed transcription leaves a recoverable local recording.
Uninstalling the app can remove its container; keep independent backups where required.

Both router and relay access carry the same optional session transport; omitting its server-trust hook keeps system trust evaluation.

## Upgrading from 0.18

The recording, profile and archive formats are unchanged. Keep your existing
directories and CloudKit container.

- For AssemblyAI and ElevenLabs streaming, use `RealtimeDictation` or
  `connectTranscription()` on the provider session. Set language hints on the
  configuration. Send PCM16 at the session's sample rate. The low-level
  provider event streams and custom model and VAD tuning options are gone.
- For Azure, choose `.maiTranscribe2` or `.maiTranscribe25`. Use
  `transcribeSpeakers` for word timing. The progressive session no longer
  exposes the uploaded byte counter.
- Pass local terms to `makePlan(context:capabilities:dictionary:)` instead of
  updating a cached profile with `updateDictionarySnapshot`.
- Speech synthesis, playback and `DictationCleanup` were removed. If your app
  depends on them, stay on 0.18.0 until you have a replacement.

## Azure Speech and progressive upload

Azure Speech supports completed WAV/MP3/FLAC files through the existing
`TranscriptionEngine` API and recording-time upload through a reusable
`ProgressiveTranscriptionProvider` capability:

```swift
let provider = AzureSpeechTranscriptionProvider(
    configuration: try AzureSpeechProviderConfiguration(
        access: .router(router),
        model: .maiTranscribe25,
        modelOptions: .init(transcribeStyle: .clean),
        profanityFilter: AzureSpeechProfanityFilter.none
    )
)
let session = try await provider.startProgressiveTranscription(
    .init(languageHints: ["sv", "en"], customVocabulary: ["SpeechKit"])
)
// Capture PCM16 little-endian mono at provider.progressiveSampleRate.
// Await each append in capture order; do not do network work in an audio tap.
try await session.appendAudio(pcmChunk)
let result = try await session.finish()
```

Call `cancel()` when abandoning the recording. Capture and network failures must
also cancel the session. Save the same chunks through
[`DictationRecordingStore`](#crash-safe-dictation-recordings) so a failed upload
can be transcribed again.
The session sends audio while recording but returns one final result after EOF.
It bounds queued bytes, rejects replay/redirects, and never silently drops audio
or retries a request. The native Foundation output stream has a dedicated run
loop so it cannot block an audio callback or Swift's cooperative executor.

The shared HTTP upload mechanism is provider-neutral. Adapters supply request
headers, body prefix/suffix, sample rate, size limit, and response decoding
through `ProgressiveTranscriptionSession`'s public initializer. Only adapters
verified to accept unknown-length HTTP bodies and their audio container should
conform to `ProgressiveTranscriptionProvider`; Azure is the first verified one.

`AzureSpeechModel` offers MAI-Transcribe-2.5 and 2. Both use one language hint as
a strong override; multiple hints leave automatic detection enabled and produce a
result warning. Both reject arbitrary instructions. Returned `modelID` records the requested model because
Azure does not echo an independently verified served-model ID.

MAI-2's live endpoint accepts at most 50 context items. Its adapter sends the
first 50 normalized dictionary terms and returns a warning if more were supplied;
it never changes the caller's canonical dictionary. The live regression includes
57 terms, since an empty-dictionary smoke test missed this service limit.

The router (`/vendors/azure-speech`) or the relay owns the Azure resource
endpoint and key; no Azure credentials reach the app.

For MAI-Transcribe-2.5 or 2 speaker attribution, call
`try await provider.transcribeSpeakers(request)` with a `TranscriptionRequest`.
It explicitly requests diarization and word timestamps and returns
`[SpeakerPhrase]`: anonymous integer labels, phrase text and word ranges measured
as `Duration` from the audio start. It preserves the configured transcript style,
language hints and compatible dictionary terms. Ordinary transcription never
enables diarization. Attribution rejects missing labels or word times, invalid
timing ranges and incomplete phrase text rather than returning a partial
transcript. Callers that use attribution as an optional check must keep their
original transcript on failure. The optional `uploadFinished` callback reports
the elapsed time until URLSession has sent the request body; it does not claim
that the server has processed it. No callback means upload timing is unknown.

`profanityFilter` sets Azure's `profanityFilterMode`; omitting it keeps
Azure's default, which masks profanity with asterisks. MAI-Transcribe-2.5 takes
up to 10,000 dictionary terms and MAI-Transcribe-2 50, each at most 50
characters; longer and excess terms are left out with a warning.

The default REST API version is `2025-10-15`. MAI-Transcribe-2 remains a preview
model. Progressive WAV uses the unknown-length convention verified against this
API; future models and other endpoints need their own compatibility test.
See [Microsoft's MAI documentation](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe).

Run the opt-in Azure smoke test through the router (see
[Integration Tests](#integration-tests) for the key):

```bash
RUN_TRANSCRIPTION_INTEGRATION_TESTS=1 swift test --filter AzureSpeechIntegrationTests
```

## Credentials, llm-router and relays

Every provider configuration takes a `SpeechProviderAccess`. Provider keys never
reach the app: `.router(LLMRouter)` sends each request through a compatible llm-router
with a router key, and `.relay(SpeechRelay)` sends it to a relay the caller
owns. Both authenticate with `Authorization: Bearer <token>` only.

```swift
let router = try LLMRouter(origin: URL(string: "https://router.example.com")!, key: routerKey)
let configuration = try OpenAIRealtimeSessionConfiguration(access: .router(router))
```

The origin has no path. SpeechKit maps each provider request onto the router's
route, keeping the upstream path and query, and uses `wss`/`ws` for realtime
sessions:

| Provider request | Router route |
| --- | --- |
| `api.openai.com/v1/audio/transcriptions` | `/v1/audio/transcriptions` |
| Other `api.openai.com` paths, such as realtime | `/vendors/openai/...` |
| `api.elevenlabs.io` | `/vendors/elevenlabs/...` |
| `generativelanguage.googleapis.com` | `/vendors/google/...` |
| `api.assemblyai.com` | `/vendors/assemblyai/...` |
| `streaming.assemblyai.com` | `/vendors/assemblyai-streaming/...` |
| Azure Speech | `/vendors/azure-speech/...` |
| MAI realtime | `/vendors/azure-mai/...` |

These paths describe the requests the client makes. Check which routes and
models your server enables before choosing a provider. The router replaces
the bearer token with the provider credential. Its own
failures and the provider's surface as ordinary `SpeechKitError.httpFailure`,
`.webSocketHandshakeFailed` or `.webSocketClosed`.

```swift
let relay = try SpeechRelay(
    baseURL: URL(string: "https://gateway.example:8787/speech/openai")!,
    bearerToken: installationToken
)
let configuration = try OpenAIRealtimeSessionConfiguration(access: .relay(relay))
```

A relay the system's default networking cannot reach, such as one behind a
proxy or with a pinned self-signed certificate, takes a `SpeechRelayTransport`.
SpeechKit applies its `configure` to every session configuration it builds for
that relay, including progressive uploads. The optional `uploadLog` callback
receives content-free upload connection metrics (connect, TLS, first-byte
timing and bytes sent); missing end times are reported as incomplete.
`configure` must only assign
settings and stay safe to apply twice. `acceptsServerTrust` decides each
server-trust challenge. The transport owns those sessions, one per kind
of traffic, and invalidates them when the last relay holding it goes away.

```swift
let transport = SpeechRelayTransport(
    configure: { $0.proxyConfigurations = [proxy] },
    acceptsServerTrust: { trust in pin.matches(trust) }
)
let relay = try SpeechRelay(baseURL: speechURL, bearerToken: installationToken, transport: transport)
let router = try LLMRouter(origin: routerURL, key: routerKey, transport: transport)
```

The relay contract:

- A request for provider URL `https://api.provider.test/v1/path?query` goes to
  `<baseURL>/v1/path?query` with the same method, headers and body. Realtime
  sessions use `wss` for an `https` base URL and `ws` for `http`.
- The request carries `Authorization: Bearer <token>` and no provider
  credential, neither header nor `key` query item. The relay injects the
  provider credential and streams bodies and WebSocket frames unchanged.
- Gemini's resumable upload session URL must point at the configured upload
  host; SpeechKit maps it onto the relay and rejects any other host.
- The relay marks every refusal it generates itself, never a provider's
  response: an HTTP response, including a refused WebSocket upgrade, carries
  `X-Speech-Relay-Rejection: <kind>`, and a WebSocket the relay ends itself
  closes with reason `speech-relay-rejection:<kind>`. The relay defines the
  kinds. Only in relay mode, SpeechKit surfaces either marker as
  `SpeechKitError.relayRejected(kind:)` for every provider, so relay failures
  never depend on a provider's error format or on status-code guesses. The relay
  must not forward a provider header of that name.
- Unmarked failures belong to the provider: a rejected WebSocket upgrade surfaces
  as `SpeechKitError.webSocketHandshakeFailed(statusCode:)`, a server close as
  `SpeechKitError.webSocketClosed(code:reason:)`, and HTTP failures as
  `SpeechKitError.httpFailure`.

## Linux

Batch transcription, `TranscriptionEngine`, `RealtimeDictation` and the realtime
sessions of OpenAI, AssemblyAI, ElevenLabs and Gemini work on Linux as described
here. These parts are for Apple platforms only: `DictationRecordingStore`,
progressive upload, compressing PCM16 to FLAC or M4A, and `SpeechRelayTransport`.
The relay and router must therefore have a certificate the system trusts, or be
reached over `http`. A saved Azure recording uploads without the stall limit and
never calls `uploadFinished`; the request timeout still ends it. Of a `URLSession`
given to a realtime session, only the request timeout counts.

Resolving on Linux adds `swift-nio` and `swift-nio-ssl` to `Package.resolved`,
resolving on a Mac leaves them out. A package that is built on both and commits
that file should list the two itself, at the versions in SpeechKit's manifest;
then both platforms resolve the same.

## Quick Start

```swift
import SpeechKit

let audio = try TranscriptionAudio(
    data: audioData,
    fileName: "recording.m4a",
    mimeType: "audio/m4a",
    fileExtension: "m4a"
)

let request = TranscriptionRequest(
    audio: audio,
    languageHints: ["en", "sv"],
    customVocabulary: ["Example Project", "sample app"]
)

let provider = OpenAITranscriptionProvider(
    configuration: try OpenAIProviderConfiguration(
        access: .router(router),
        model: "gpt-4o-mini-transcribe-2025-12-15"
    )
)

let engine = TranscriptionEngine(provider: provider)
let result = try await engine.transcribe(request)
print(result.text)
```

## Upload limits

`TranscriptionEngine.maximumAudioByteCount`, forwarded from each provider's
`maximumAudioByteCount`, is the largest audio file one request accepts for the
configured model and route. Pass it, or a smaller transport limit such as a
relay's request-body cap, to `DictationRecording.transcriptionAudio(maximumByteCount:)`.

| Provider | Audio limit | Request body |
|---|---|---|
| `OpenAITranscriptionProvider` | 25 MB ([docs](https://developers.openai.com/api/docs/guides/speech-to-text)) | multipart |
| `ElevenLabsTranscriptionProvider` | 3 GB ([docs](https://elevenlabs.io/docs/capabilities/speech-to-text)) | multipart |
| `AssemblyAITranscriptionProvider` | 2.2 GB local upload ([docs](https://www.assemblyai.com/docs/faq/are-there-any-limits-on-file-size-or-file-duration-for-files-submitted-to-the-api)) | raw upload |
| `GeminiTranscriptionProvider` (inline) | 14.25 MB of audio ([docs](https://ai.google.dev/gemini-api/docs/audio)) | base64 JSON |
| `GeminiTranscribeProvider` (Files API) | 2 GB ([docs](https://ai.google.dev/gemini-api/docs/files)) | raw upload |
| `AzureSpeechTranscriptionProvider` | 250 MB, under 2 hours ([docs](https://learn.microsoft.com/en-us/rest/api/speechtotext/transcriptions/transcribe)) | multipart |

Gemini's inline request is capped at 20 MB including the prompt, and base64
grows audio by a third, so the limit keeps 1 MB for the prompt. The limits are
byte counts only: provider duration limits (Azure's 2 hours, OpenAI's per-model
limits) still apply, and Azure accepts only WAV, MP3 and FLAC, so an AAC export
does not suit it.

## DictationLibrary (optional product)

`DictationLibrary` is a separate library product that gives built-in dictation in
several apps one account-fenced personal profile, a crash-safe archive of
original audio, and a private CloudKit library
(your app-owned container, private database, existing
`TranscriptionHistory` zone, additive record types only). Apps keep microphone
sessions, UI and insertion; hosts supply provider access and the library never stores credentials.

Both `DictationLibraryStore(directory:source:capacityBytes:containerIdentifier:)`
and `DictationArchive(directory:capacityBytes:containerIdentifier:)` require the
app's explicit CloudKit container identifier. Match its entitlement and keep a
separate local directory per container. The library never chooses a container.

- `DictationLibraryStore` (producer, per app): `refresh()` verifies the iCloud
  account and loads the profile; `makePlan(context:capabilities:)` freezes the
  verified profile and account session. Until the first verification of a
  launch, and after `CKAccountChanged` until the store confirms the same
  account again, `makePlan` freezes the last verified account's cached profile
  instead; such a plan has no `accountSession`, and its capture waits for that
  account (see `awaitingVerification` below). A device that has never verified
  an account, or whose account signed out, throws `accountUnavailable`. An app that owns the canonical
  dictionary passes it to `makePlan(context:capabilities:dictionary:)`, which
  freezes it in the same step, so a concurrent refresh cannot replace it.
  `beginCapture(plan:)` rejects a plan from an earlier account session.
  `DictationCaptureWriter.append(_:)` takes raw
  `AVAudioPCMBuffer`s before provider conversion; `finish()` seals a 48 kHz mono
  Opus CAF (`originalURL`). A process that cannot own the store, such as a
  keyboard extension, writes with `DictationCaptureWriter.detached(id:plan:source:expectedAccount:folder:capacityBytes:)`
  into a folder named by the capture ID, under its own capacity; the owning
  app passes that folder to `adopt(folder:)`, which moves it into the store
  (sealing a journal left by a killed writer), assigns it once its expected
  account is confirmed, and is idempotent. The caller must hand over only
  folders whose writer has finished or died: another process's writer is
  invisible to the store. `DictationCaptureWriter.sealedOriginal(in:)` seals
  such a folder's journal into `original.caf` without a store and returns the
  existing original when there is one. `addResult(_:)` stores immutable result versions, each
  with the `DictationPlan` it ran under, in the capture's original account
  partition; it is `async` because it waits for the store's opening byte count.
  `publishPending()` creates deterministic records and is idempotent.
  `DictationResultVersion` takes an optional `delivery` last:
  `.selected` marks the version the user receives, `.unfiltered` the raw
  parent an Only Mine child replaces, and `.retranscription` an explicit new
  version; old data and other versions stay `nil`, and nil is omitted from the
  encoded bytes. Persist the selected child first, with `parentResultID` set,
  even when its text is empty, and retry with the same ID and bytes. A
  `.selected` result whose text is nonempty and whose kind is not `failure`
  is published on its own as soon as `addResult(_:)` stores it, provided the
  capture belongs to the confirmed session and has recoverable audio (journal
  samples or a sealed original); it does not wait for another capture's upload,
  and a pass retries it first. When the original is at most 1 MiB and sealed
  within 2 s, text, audio and capture go in one atomic CloudKit write; if that
  takes over 5 s or fails, the text goes alone. Every
  other result keeps chunks, capture, results order. Receipts are merged into the capture's
  durable set when each send completes, and a record in flight is never sent
  twice. Call `publishPending()` after sealing and on lifecycle recovery as
  before; it reconciles audio. `entry(for:)` reads one listed capture and
  `unpublishedEntries()` the owned sealed captures still pending, both from the
  capture index.
  Its returned `DictationPublicationStatus` includes `unverifiedCaptureCount`.
  The store retries publication itself: a failed pass or `refresh()`, or a
  failed profile fetch (even when the cached profile was served), schedules the
  next pass with jittered exponential backoff from 2 s to a 5-minute cap, never
  sooner than CloudKit's Retry-After, and that pass fetches the profile again;
  new captures, results, a successful pass with a fetched profile and account
  notifications reset it, and a restored network path starts a pass at once
  unless the server asked for the wait.
  A signed-out account waits for the next account notification. Hosts need no
  retry control: they observe every pass, requested or automatic, through
  `publicationOutcomes()` (trigger, duration, status or error, next attempt)
  and log it. `deliveries()` returns the last 500 dictations with when each was
  saved, last attempted, sent (text and whole) and its last error as a domain
  and code; `DictationArchive.deliveries()` adds when this device received
  them. It is a local file without text or audio, meant for a host's
  diagnostics.
  The store's read, recovery, publication and release calls share a capture
  index, which the first of them loads off the actor; later calls re-read only
  changed, unsealed or unreadable captures, so `status()` and
  `recoverInterruptedCaptures()` stay cheap to call on every foreground refresh.
  `entries()` reads manifests off the actor. `recoverInterruptedCaptures()`
  retries unresolved candidates on later calls.
  `accountEvents()` is the single owner of `CKAccountChanged` and yields only
  when the session changes: a different account or a sign-out. Other
  notifications keep the session; the store re-confirms the account and
  publishes without a caller. `accountSession()`
  and `validateAccountSession(_:)` are synchronous and never wait for the
  store's other work; `accountSession()` already returns a session before
  `accountEvents()` delivers it. `DictationPlan.accountSession` is the session
  a plan and its capture belong to, or nil for a plan made while the account was
unconfirmed; it is not encoded, so a decoded plan has none. `status().failures`
  exposes individual recovery/publication failures without blocking healthy captures.
  Profile edits require the editor's frozen account session.
  A successful iCloud save updates the held profile even if the next fetch fails.
  An app with newer local dictionary terms passes them to `makePlan(context:capabilities:dictionary:)`;
  this changes no CloudKit vocabulary records.
- Recent sharing (iOS containing apps): pass
  `recent: .publisher(groupIdentifier:environment:)` in the producer that
  should hand dictations to another app on the device, and
  `.reader(groupIdentifier:environment:)` in the app that shows them. Both
  name the same App Group (from host build configuration) and the same
  environment (`"Production"` in ordinary builds, `"Development"` only in
  isolated signed test builds); Mac apps pass nil. When the group cannot be
  resolved the store works as before, recent calls throw
  `recentSharingUnavailable`, and `status().recentSharingFailure` reports the
  latest group failure. The publisher copies each confirmed, consenting
  capture's selected result after it is saved and its sealed original after
  sealing or recovery into the group, without waiting for CloudKit, and every
  pass reconciles the newest captures. Consent is the profile's
  `archiveEnabled` and the capture's frozen plan. `confirmedSession()` returns
  the session only while the account is confirmed. `recentEvents()` yields once
  at once and again, content-free and coalesced, on confirmation, profile and
  sharing changes and on another app's writes; reread then and on activation.
  `recentDictations(session:)` returns the account's items newest first by
  result time (capture start for audio only), `[]` while sharing is off, and
  throws `accountChanged` for a stale or unconfirmed lease; after identity is
  confirmed it reads with the cached profile and does not wait for the profile
  fetch. `copyRecentOriginal(for:to:session:)` verifies size and SHA-256 of the
  open file into the caller's private destination, rechecks the account and
  consent before returning, and returns false when the item or its audio is
  missing. Call `setRecentSharingEnabled(_:session:)` when the user edits the
  archive preference: off purges the account's group copy at once and blocks
  writes until it is switched on again or a fetched profile has confirmed off
  and a later fetch shows on; a stale cached profile never re-enables it.
  Switching on shares only later dictations. The group keeps at most 32
  captures, 1 MiB of manifest and 64 MiB in total, drops the oldest audio and
  then the oldest text, expires copies seven days after capture, and purges a
  departed account; either app cleans up at confirmation and before writing.
- Errors: not signed in (`accountUnavailable`), not configured
  (`notConfigured`), cloud failure (`cloudFailure`) and `profileUnavailable` are
  distinct; all errors have user-facing `LocalizedError` text.
- A capture planned against the last verified account records that account
  locally and reads as `awaitingVerification`: it counts as pending, takes
  results like a current capture, and publishes after a pass verifies the same
  account. Under a different account it stays local and publishes if its
  account signs back in. Captures from unverified plans
  (`DictationPlan(unverifiedProfile:...)`) and from releases before 0.11 are
  ownerless: the next pass with a confirmed session assigns them to that account
  once sealed and finished, unless the device recorded a switch from a different
  account after the capture started. Until then, adoptable ones read as
  `awaitingVerification` and count as pending; the rest are held, unlisted and
  counted in `heldCaptureCount` (ownerless ones also in `unverifiedCaptureCount`).
  Nothing needs a manual decision.
  `ownership(ofCapture:)` tells apps whether a recording ID is a known archive
  capture (`current`, `awaitingVerification`, `otherAccount`, `held`) or
  `unknown`. `capture(id:)` and `validateCapture(id:)` accept `current` and
  `awaitingVerification` captures.
- Unacknowledged originals are never evicted. At the cap `beginCapture` throws
  `capacityExceeded`, and a recording that reaches it keeps the audio so far:
  `finish()` seals that and throws `IncompleteLibraryCapture` with
  `capacityExceeded` as its cause. Sealing frees more than it writes, and the
  profile cache, release markers, result text, upload receipts and account
  stamps are small, so all of them are written even at the cap: a full store loses no
  text and can still refresh, finish uploads and free space. `publishPending()`
  releases the current account's oldest originals whose records are all
  acknowledged by CloudKit until the store is at most half full, or until only
  unacknowledged, held and other-account audio remains; this is the only
  release path. It first fetches each
  candidate's capture and chunk record metadata; an original CloudKit no longer
  fully holds is kept and reported in `status().failures`; a failed fetch keeps
  every original and reports the oldest candidate for that pass. An acknowledged capture's `originalURL` can
  therefore disappear at any later publication. CloudKit acknowledgment is not
  an independent backup. `reseedPublication(session:)` re-uploads retained originals
  after a recognized iCloud key reset.
- `DictationArchive` (reader and local replica, per account): opening it reads
  nothing. `refresh()` is a
  metadata-only change-token catch-up (`desiredKeys` excludes the audio asset);
  a record that is malformed, conflicts with a stored file or has an unsupported
  version is reported in the returned `problems` by record name without
  stopping the catch-up. Skipped records are retried once per launch: the
  first `refresh()` of each reader instance fetches them by name and applies
  them again, and one that applies or no longer exists leaves `problems`.
  `changes(since:)` returns the entries added or changed since a
  `DictationCatalogCursor` from an earlier call, served from a persisted
  catalog. Keep the returned cursor (it is `Codable`) and pass it next time;
  `nil`, a cursor from another catalog generation, or a rebuilt catalog returns
  every entry with `isComplete` set, which means replace rather than merge.
  Results whose capture has not arrived are catalogued too and returned in
  `unpairedResults`; when the capture arrives its entry changes and carries
  them. `entry(for:)` reads one capture by ID (nil while it has none).
  `projectChanges(since:session:apply:)` verifies the account once, then hands
  the changed entries and unpaired results to `apply` in bounded batches read
  from disk, with no network per batch, drains changes made meanwhile and
  returns the cursor to store only after `apply` succeeded for everything; an
  invalid cursor replays everything in batches. `refresh(onPage:)` commits each
  changed page's files, token and catalog, then calls `onPage` with the
  affected capture IDs before it waits for the next page, so a kill between
  pages needs no rebuild; `refresh()` is the same without a callback. Each
  reader instance's first refresh also fetches the capture record of every
  unpaired result once, repairing a capture the change feed did not deliver.
  `entries()` is `changes(since: nil).entries`, a full read. Both read their
  files on the concurrent pool, so a main-actor caller only awaits the delta;
  `original(for:)` downloads and SHA-256-verifies audio on demand;
  `retainAllOriginals()` replicates everything within `capacityBytes`, up to
  eight recordings at a time, and reports a shortfall; `addResult(_:session:)` (`async`) durably appends new versions to their frozen
  account partition, including late results after an account switch.
  `publishPendingResults(session:)` separately uploads that outbox; a result
  iCloud refuses stays pending and is thrown after the others are sent.
  `capacityBytes` limits downloaded originals only: at the limit the catch-up
  and new versions are still written.
  `reseedPublication(session:)` restores retained metadata, versions and audio
  after an explicit same-account recovery decision. `export(to:)` writes the sealed
  snapshot below. Cloud deletions are never applied; a deleted zone throws
  `cloudDeletedRequiresDecision`.

Export snapshot: `<exportsRoot>/<sha256(account)>/<yyyyMMdd'T'HHmmss'Z'>-<nanoseconds>-<UUID>/`,
renamed into place after writing the manifest last. The latest export and the
previous complete export are kept when available. Files are hard links to the
write-once replica.

Companion exporters can use `DictationExportStaging(in:)` on their own
account directory. Hold the instance through the final rename of its
`directory`. A competing exporter gets EWOULDBLOCK. Releasing the instance
cleans its unpublished work. After a crash, the next open or an explicit
`DictationExportStaging.reclaimInterrupted(in:)` before capacity checks
reclaims only the temporary directory named in the durable marker.

`manifest.json`: `formatVersion` (1), `account.hash`, `createdAt`, `complete`
(true only when the catch-up reached the end, every original is present, no
record was rejected and no result lacks its capture), `freshness`
(`lastCatchUpAt`, `catchUpReachedEnd`), `completeness` (counts,
`missingAudioCaptureIDs`, `problems`, `unpairedResultCaptureIDs`, nil in
manifests written by earlier versions) and `files`
(`path`, `byteCount`, `sha256`) for `captures/<id>/capture.json`,
`captures/<id>/results/<id>.json` and `captures/<id>/original.caf`; an unpaired
result's folder has results only. Dates are seconds since 1970. An export
written by an older reader omits unpaired results; its `complete` flag cannot
certify an archive that received results before captures.
`reseedPublication(session:)` uploads each retained original before its capture
record, then its results, and restores unpaired results, listing them in
`unpairedResultCaptureIDs`.

CloudKit schema (additive): record types `DictationProfile`, `DictationCapture`,
`DictationResultVersion` (fields `payload` ENCRYPTED BYTES, `contentHash`
ENCRYPTED STRING), `DictationOriginalChunk` (the same plus `asset` ASSET) and
`DictationVoice` (field `voice` ENCRYPTED BYTES).
`DictationLibrarySchema.schemaBootstrapRecords(assetDirectory:)` produces
synthetic records for Development bootstrapping. Reading the dictionary queries
`VocabularyEntry`, which needs its `recordName` index queryable in Production.
The 8 MiB original chunk size is part of format version 1; changing it requires
a wire-format migration.

Tests: `swift test --filter DictationLibraryTests` (offline, with a fake CloudKit
server that applies `desiredKeys`). CloudKit behavior itself needs a signed app.

## Crash-safe dictation recordings

`DictationRecordingStore` keeps every dictation on disk from the moment it is
spoken until the app has stored its transcript. Feed it the PCM16 chunks you
already stream to a realtime session, and build your own recovery UI from
`recordings()`.

```swift
struct DictationOwner: Codable, Sendable {
    let conversationID: UUID
}

let store = DictationRecordingStore<DictationOwner>(
    directory: applicationSupport.appending(path: "dictation-recordings"),
    retention: try DictationRecordingRetention(maximumCount: 5, maximumAge: .seconds(7 * 86_400))
)

let writer = try await store.startRecording(owner: owner, sampleRate: 16_000)
// Audio tap, for each PCM16 chunk: writer.append(chunk)
// Stop capture, then:
let recording: DictationRecording<DictationOwner>
do {
    recording = try await writer.finish()
} catch let incomplete as IncompleteDictationRecording<DictationOwner> {
    recording = incomplete.recording
    // Tell the user that only part of the dictation was saved.
}
// Or, when the user cancels the dictation: try await writer.discard()

let audio = try await recording.transcriptionAudio(maximumByteCount: engine.maximumAudioByteCount)
let text = try await engine.transcribe(
    TranscriptionRequest(audio: audio, languageHints: ["sv"], customVocabulary: [])
).text
// Unless a receipt for recording.id already exists, save the text and a receipt
// holding recording.id and recording.startedAt in one transaction. Only once
// that save has committed:
try await store.discard(recording)

// On launch, or when showing recovery UI. Listing also prunes.
for recording in try await store.recordings() {
    if receipts.contains(recording.id) {
        try await store.discard(recording)
    } else {
        offerRecovery(recording)
    }
}
// Delete receipts whose recording started more than maximumAge ago.
```

A recording whose transcription failed retries on its own:
`DictationRetrySchedule.delay(afterFailures:)` returns 10 s, 30 s, 1 min, 5 min
and 10 min after the first through fifth failure, each counted from that
failure, and nil after the fifth retry fails. Hosts run at most one attempt per
recording, skip failures a retry cannot fix (no audio, a signed-out account) and
keep their manual retry available throughout.

The contract:

- **Audio thread.** `append(_:)` is synchronous, never throws, and is safe to
  call from an `AVAudioEngine` tap: under a lock it hands the chunk to the file
  with one `write(2)` (repeated only for a short write), with no user-space
  buffer. Each second of audio requests a background `fsync`. At most one
  runs per writer, coalescing any further requests until it returns.
  Finishing and discarding wait for that flush. It does file I/O, so do not call it from a real-time
  render callback. Chunks are PCM16 little-endian mono at the recording's
  sample rate and must contain whole samples.
- **Failures.** The first failure is sticky: a failed write or sync, or a chunk
  with a partial sample, stops the writer, is logged once through `os.Logger`
  (subsystem `SpeechKit`, category `DictationRecordingStore`, with the error
  domain and code but no audio or owner), and every later chunk is dropped, so
  the saved audio stays one contiguous prefix. `finish()` then throws
  `IncompleteDictationRecording`, whose `recording` is the saved prefix, left
  interrupted and recoverable, and whose `cause` is the first failure. When
  nothing was saved it throws the cause itself. Report the incomplete save
  whenever your result depends on the saved audio.
- **Stopping.** Stop capture, then call `finish()` before any network work: it
  syncs the audio, atomically marks the recording finished and returns it. A
  failed sync or manifest write throws. An `append` after `finish()` or
  `discard()` is ignored, so a tap buffer still in flight is harmless. A writer
  released without `finish()` becomes an interrupted recording
  (`wasInterrupted`), as does one lost to a crash or kill.
- **Cancelling.** `writer.discard()` closes the file and deletes the recording,
  also after a write failure, so a cancelled dictation never comes back as a
  recovery offer.
- **Discarding.** Call `store.discard(_:)` only after the transcript is stored
  where it cannot be lost. Until then the recording is the only copy. Discarding
  a recording that is already gone is not an error.
- **Duplicate protection.** Store a receipt holding `recording.id` and
  `recording.startedAt` in the same transaction as the transcribed text. Only a
  durably saved receipt authorizes discarding the audio: discard after the save
  that holds it has committed, and when listing, trust only receipts read back
  from storage, never an unsaved or pending change. If the app dies between that
  save and `discard`, the recording is listed again: discard it when its receipt
  exists instead of offering it. Check for an
  existing receipt before inserting the text: a SwiftData
  `@Attribute(.unique)` upserts on a collision rather than rejecting it, so it
  cannot stop a second insert, for example from a double tap. Delete receipts
  only by age, once their recording started more than `maximumAge` ago and can
  never be listed again; never because a recording is absent from a listing,
  which leaves out recordings still being written. `writer.id` is the
  recording's `id`.
- **Retention** is the app's policy; there is no default. `startRecording` and
  `recordings()` both prune: they delete recordings older than `maximumAge` and
  the oldest beyond `maximumCount`, leaving room for the recording being
  started. A failed start deletes no other recording. Recordings still being
  written count toward the limit but are never deleted. A recording folder
  without audio is deleted, but audio is never deleted because its manifest is
  missing or unreadable: such audio is not returned, counts toward the limit and
  ages out by the audio file's modification time. A recording whose `Owner` no
  longer decodes is likewise not returned but still ages out and counts toward
  the limit. Pruning is housekeeping: a deletion that fails is logged through
  `os.Logger` and never fails a start or a listing. The store only touches
  folders named by a recording UUID; still, give it a directory of its own.
- **Open recordings** are never listed or pruned, even through a second store
  over the same directory, and listing, creation and pruning are serialized
  process-wide. This tracking is per process, so two processes that record at
  the same time, such as an app and its extension, must not share a directory.
- **Durability.** Each recording's manifest is written atomically before its
  audio file exists, and the audio file is append-only. Once `append` returns,
  its bytes are in the file: an app crash, kill or reinstall loses at most the
  chunk being written (about 100 ms); an OS crash or sudden power loss is
  best-effort and can lose the last few seconds. A torn trailing byte is
  ignored. On iOS the directory and files use
  `completeUntilFirstUserAuthentication`, so recording continues while the
  phone is locked, and the store directory is excluded from backup.
- **Uploading.** `transcriptionAudio(maximumByteCount:)` returns WAV
  (`audio/wav`) when it fits the provider's upload limit, and otherwise mono AAC
  in `.m4a` (`audio/m4a`, about 32 kbps at the recording's sample rate). It
  reads the saved audio without holding a second full copy in memory. It
  throws `DictationRecordingError.audioTooLarge` when even the AAC does not fit,
  and `.recordingMissing` when the recording was discarded or pruned.

## Realtime dictation

`RealtimeDictation` runs one dictation through any
[`RealtimeTranscriptionSession`](#provider-neutral-realtime-sessions). It starts
connecting when it is created, so capture can start at once. Record the same
chunks with `DictationRecordingStore` and transcribe the saved recording when
the realtime text is not finalized:

```swift
let dictation = RealtimeDictation(session: session)
let writer = try await store.startRecording(owner: owner, sampleRate: dictation.sampleRate)
// Audio tap, for each PCM16 chunk at dictation.sampleRate:
//     writer.append(chunk)
//     dictation.append(chunk)
// Stop capture and call dictation.endInput() at once, so the provider starts
// finalizing while the app releases its audio session. Then finish the writer
// as shown above, and:
let text: String
do {
    text = try await dictation.finish()
} catch is RealtimeDictationError {
    let limit = min(engine.maximumAudioByteCount, relayRequestBodyLimit)
    let audio = try await recording.transcriptionAudio(maximumByteCount: limit)
    text = try await engine.transcribe(
        TranscriptionRequest(audio: audio, languageHints: ["sv"], customVocabulary: [])
    ).text
}
```

- **Audio thread.** `append(_:)` is synchronous, never throws and never waits
  for the network. Chunks reach the provider in order once it is connected. Up
  to 60 seconds of audio waits for a slow connection or uplink; beyond that the
  dictation fails with `.audioBufferOverflow` and drops later audio, since the
  saved recording is the better source by then. After any failure, audio is
  dropped. A chunk with a partial sample fails the dictation with
  `SpeechKitError.invalidRequest`.
- **Finishing.** `finish()` sends the remaining audio and the provider's final
  commit, and returns text only once the provider has finalized that commit.
  An empty but finalized transcript is `""`, as is a dictation without audio,
  which commits nothing.
- **Failures** are `RealtimeDictationError`: `.connectionFailed` and
  `.streamFailed` carry the underlying error, so a relay rejection
  (`SpeechKitError.relayRejected`) stays inspectable one level down;
  ElevenLabs and AssemblyAI report a refused WebSocket upgrade as
  `.streamFailed` because their connect returns before the handshake. The
  others are `.commitFailed`, `.streamEnded`, `.finalizationTimedOut` and
  `.audioBufferOverflow`. Every one means: use the saved recording.
- **Waiting.** The wait for the final transcript starts at `finish()`. It is the
  session's `finalizationTimeout` (5 seconds for WebSocket providers, 8 seconds
  for progressive upload) plus the audio the provider has not yet had real time
  to process: audio still queued, and audio sent faster than real time after a
  slow connect. Progressive uploads also fail with
  `ProgressiveTranscriptionError.stalled` after 8 seconds without sent body
  bytes, response headers or response data while bytes remain unsent or the
  finished body awaits a response. Idle capture with no queued bytes does not
  count as a stall. Azure saved-recording uploads use the same 8-second upload
  stall limit and a 30-second response deadline after the body is sent.
  Shared URLSession configuration values are unchanged.
- **Cancelling.** `cancel()` tears the session down. Cancelling the task that
  awaits `finish()` throws `CancellationError`, never partial text.
- **Ownership.** The dictation connects and disconnects its session; do not
  use the session elsewhere.

## Provider Configs

- `OpenAIProviderConfiguration(access:model:)`
- `AzureSpeechProviderConfiguration(access:model:apiVersion:modelOptions:profanityFilter:)`
- `AssemblyAIProviderConfiguration(access:pollInterval:)`
- `AssemblyAIRealtimeSessionConfiguration(access:keyterms:languageHints:)`
- `ElevenLabsProviderConfiguration(access:)`
- `GeminiProviderConfiguration(access:model:)`
- `GeminiTranscribeProviderConfiguration(access:modelID:mode:)`
- `MAIRealtimeSessionConfiguration(access:language:modelID:)`
- `GeminiRealtimeSessionConfiguration(access:modelID:customVocabulary:languageHints:mode:)`
- `ElevenLabsRealtimeSessionConfiguration(access:keyterms:languageHints:sampleRate:includeTimestamps:commitStrategy:vadSilenceThreshold:onTimedWords:)`
- `OpenAIRealtimeSessionConfiguration(access:modelID:customVocabulary:languageHints:sampleRate:turnDetection:transcriptionDelay:noiseReduction:)`

## Provider-Neutral Realtime Sessions

Every realtime session, plus Azure's progressive upload through
`ProgressiveRealtimeTranscriptionSession`, conforms to
`RealtimeTranscriptionSession`. Use it when an app lets people choose the
provider:

```swift
let session: any RealtimeTranscriptionSession = OpenAIRealtimeSession(
    configuration: try OpenAIRealtimeSessionConfiguration(
        access: .router(router),
        languageHints: ["sv"]
    )
)
let events = try await session.connectTranscription()
// Stream PCM16 mono chunks at session.sampleRate with sendAudioChunk(_:).
try await session.requestCommit()

var transcript = RealtimeTranscript()
for try await event in events {
    switch event {
    case .committedTranscript(let text):
        transcript.append(text)
    case .finalizationCompleted:
        await session.disconnect()
    }
}
print(transcript.text ?? "")
```

For dictation, prefer [`RealtimeDictation`](#realtime-dictation), which owns this
loop, its buffering and its failure handling. `finalizationTimeout` is each
session's allowance for answering the final commit once it has the audio.

`.finalizationCompleted` marks the end of the explicit `requestCommit()`: every
segment for audio sent before it has been delivered. OpenAI, AssemblyAI, Gemini
and progressive upload emit it only for that commit, so automatic (VAD) commits
arrive as `.committedTranscript` alone. OpenAI delivers segments in the order
their items were committed, whatever order the provider completes them in, and
a rejected commit after the VAD has already committed everything counts as an
empty commit. A failed transcription ends the stream with the provider's
reason, even if the corresponding item never sends a completed transcript.

ElevenLabs also finalizes automatic commits. Like `RealtimeDictation`, ignore
finalizations until you request the final commit. A VAD commit that arrives
while your commit is in flight is indistinguishable from the final one. If you
pause for the VAD silence threshold and speak again just before stopping, the
last few hundred milliseconds of speech can be lost.

The stream stays open until `disconnect()`, then finishes normally. Only
provider or transport failures throw. `RealtimeTranscript` joins committed segments and skips
segments that contain only sound-event tags such as `[music]`.

### ElevenLabs

```swift
let session = ElevenLabsRealtimeSession(configuration: try .init(
    access: .router(router),
    keyterms: ElevenLabsRealtimeSessionConfiguration.compatibleKeyterms(
        from: ["SpeechKit", "Stockholm"]
    ),
    languageHints: ["sv", "en"],
    includeTimestamps: false
))
```

One language hint pins ElevenLabs' `language_code`. With several ordered hints,
SpeechKit leaves automatic detection enabled and sends a compact, dynamically
generated language context as `previous_text` on the first audio chunk only.

With `commitStrategy: .vad`, `vadSilenceThreshold` defaults to three seconds.
A shorter threshold such as `.milliseconds(600)` can separate languages at
natural pauses. It also creates more automatic commits, including near stop.
Supplying `onTimedWords` enables timestamps. It receives each commit’s timed
words in stream time before finalization, omitting spacing and untimed tokens.
Keep the callback short. A caller can compare the ranges against captured
speech and retry the saved recording when a passage has no matching words.

### AssemblyAI

AssemblyAI realtime uses the Streaming v3 protocol with Universal-3.5 Pro.
Audio chunks are raw PCM binary frames. `requestCommit()` is
final for the session: it sends `ForceEndpoint`, which ends an active turn, and
then `Terminate`. Every turn arrives before the provider's `Termination`, which
is the finalization, so a turn that already ended during a pause before the stop
is kept. Later audio or a second commit throws. Without a commit,
`disconnect()` sends `Terminate` and keeps reading for up to five seconds so the
server can flush in-flight turns before the socket closes.

### OpenAI

```swift
let session = OpenAIRealtimeSession(configuration: try .init(
    access: .router(router),
    modelID: "gpt-realtime-whisper",
    languageHints: ["en"],
    transcriptionDelay: .high,
    noiseReduction: .nearField
))
```

`gpt-realtime-whisper` requires turn detection to remain disabled. Its
`transcriptionDelay` can trade latency for accuracy, and callers should use
`requestCommit()` when an utterance ends. Other transcription models can use
`.semanticVAD(eagerness: .low)` for conservative automatic commits. A manual
`requestCommit()` should still be sent when the user explicitly finishes so
the final buffered audio is processed immediately.

Realtime vocabulary support mirrors each provider's API: OpenAI sends the
dictionary as transcription prompt context for realtime transcription models
that support prompts, while ElevenLabs sends compatible terms through the
realtime `keyterms` query parameter.

### MAI

`MAIRealtimeSession` streams to Microsoft's `mai-transcribe-2-streaming` and hands
over what the model says as it says it, for apps that show words while a person
still talks:

```swift
let session = MAIRealtimeSession(configuration: .init(access: .router(router), language: "sv"))
let events = try await session.connect()
async let sending: Void = {
    for await chunk in microphone { try await session.sendAudioChunk(chunk) }
    try await session.requestCommit()
}()
for try await event in events {
    switch event {
    case .finalized(let text): (final, ahead) = (final + text, "")
    case .provisional(let text): ahead = text
    case .completed: await session.disconnect()
    }
}
try await sending
```

Chunks are PCM16 mono at `MAIRealtimeSession.sampleRate`, sent in order by one task.

`.finalized` adds to what is certain and takes the place of the guess before it.
`.provisional` replaces the guess about everything after what is certain, may repeat
itself and is empty when there is nothing to guess.
`requestCommit()` finishes the text; `.completed` follows once all of it has been
delivered. The model detects no turns, so nothing is committed on its own, and an
error from the service ends the events. The
session sets no deadlines of its own. Cancelling a call that waits for the service
closes the connection, so an app can put its own limit around any of them. So does
cancelling whoever reads the events: to give up on a silent service, watch the time
in a task beside the reader.

It is not a `RealtimeTranscriptionSession`: that contract has no provisional text.

## Integration Tests

These tests hit paid external APIs and are opt-in.

Generate/update audio fixtures with ElevenLabs:

```bash
./scripts/generate-fixtures-elevenlabs.sh
```

Run integration tests:

```bash
RUN_TRANSCRIPTION_INTEGRATION_TESTS=1 swift test --parallel --num-workers 32 --filter TranscriptionIntegrationTests
RUN_TRANSCRIPTION_INTEGRATION_TESTS=1 swift test --parallel --num-workers 32 --filter RealtimeTranscriptionIntegrationTests
RUN_TRANSCRIPTION_INTEGRATION_TESTS=1 swift test --filter DictationRecordingIntegrationTests
```

The realtime command runs `RealtimeDictation` through one representative
model per provider API with representative provider configurations: one short
fixture segment paced at 100 ms per chunk, then a commit right after the final
audio bytes. It also checks a sub-two-second ElevenLabs dictation and a
minute of audio buffered before the connection for the commit-only routes. It
runs serially to keep paid requests bounded.

Set `SPEECHKIT_ROUTER_URL` to your router origin and `SPEECHKIT_ROUTER_KEY` to
its bearer token. No local credential file or personal endpoint is read.
Live suites remain opt-in; missing credentials cancel them and do not count
as successful integration runs. Audio fixtures are generated locally and are
excluded from Git; see [fixture provenance](../SpeechKit/Tests/Transcription/Fixtures/README.md).

To run the same suites through a relay instead, set `SPEECHKIT_RELAY_URL` to the
relay's speech root (for example `https://gateway.example:8787/speech`) and
`SPEECHKIT_RELAY_TOKEN` to its bearer token. Each suite appends its provider
name (`openai`, `elevenlabs`, `gemini`, `assemblyai`, `azure`).
For a relay with a self-signed certificate, `SPEECHKIT_RELAY_CERT_SHA256` is
the hex SHA-256 of its leaf certificate; behind an HTTPS CONNECT proxy, also set
`SPEECHKIT_RELAY_PROXY` (`host:port`), `SPEECHKIT_RELAY_PROXY_USER`,
`SPEECHKIT_RELAY_PROXY_PASSWORD` and `SPEECHKIT_RELAY_PROXY_CERT_SHA256`.

## Benchmarks

Opt-in benchmarks time the append hot paths: capture conversion, recording
journals, realtime input and streamed upload bodies. Each prints the median and
minimum of 15 runs. Compare runs on the same machine before and after a change
to audio buffer handling:

```bash
SPEECHKIT_BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter AppendBenchmark
```

The publication benchmark seeds 2,000 published captures and measures a
reopened store's first use and a publication pass after one dictation, each
with the longest wait of a concurrent `profileState()` call. Run it after
changes to the library store's scheduling or file access:

```bash
SPEECHKIT_BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter PublicationBenchmark
```

The replica benchmark writes a synthetic 11,000-capture reader partition and
measures the catalog rebuild, one full read, a reopened empty-delta refresh and
the median warm empty-delta refresh. Run it after changes to the reader's
catalog or file access:

```bash
SPEECHKIT_BENCHMARK=1 swift test -c release -Xswiftc -enable-testing --filter ReplicaBenchmark
```

## Timed transcripts

`transcribeTimed` on `AzureSpeechTranscriptionProvider` and
`ElevenLabsTranscriptionProvider` returns the text with speakers and word times.
Use it for files. It waits up to five minutes for an answer and repeats a request
answered with a busy or server error, which a provider may bill twice:

```swift
let transcript = try await provider.transcribeTimed(request)
print(transcript.result.text)
for turn in transcript.turns {
    print(turn.speaker ?? -1, turn.range.lowerBound, turn.text, turn.words.count)
}
```

A speaker number identifies a voice within one request only. Speaker and words can
be missing. ElevenLabs words without times are left out of `words`, and a turn with
no timed word is left out of `turns`; only `result.text` is always the whole
transcript. With ElevenLabs a turn ends when the speaker changes, so one voice
gives one long turn.

## The speechkit command

Each release has an archive with the `speechkit` command for macOS on Apple silicon
and one for x86-64 Linux with glibc 2.38 or newer and libcurl. It needs no Swift
toolchain, and `ffmpeg` to transcribe.
Keep the executable and its resource bundle together. `speechkit --help` documents
the options, the JSON and the exit statuses.

```bash
export SPEECHKIT_ROUTER_URL=https://router.example.com SPEECHKIT_ROUTER_KEY=…
speechkit transcribe interview.mp4 --provider azure --language sv --term Kajsa
ffmpeg -v error -i talk.m4a -ac 1 -ar 16000 -f s16le - | speechkit detect
```

## Optional speech detection

Add the `SpeechDetection` product to tell speech from other sound. Create one
`VoiceActivityDetector` per audio stream and give it consecutive frames of
`frameSamples` (512) samples of 16 kHz mono audio between −1 and 1:

```swift
import SpeechDetection

var detector = try VoiceActivityDetector()
let isSpeech = try detector.probability(ofFrame: frame) > 0.5
```

The detector remembers what it heard, so never feed it two streams or skip
frames. After a gap, start a new one. It throws `VoiceActivityDetectorError` for
another frame length and for a sample outside −1 to 1, and then still knows
exactly what it knew before that frame.

## Voice prints

`VoicePrint` in the `VoicePrints` product is one voice as a model hears it: a list
of numbers of unit length. `similarity(to:)` compares two, `mean(of:weights:)`
combines several.

A print belongs to the model that made it, and only prints of the same model can
be compared. The model is therefore part of the type: declare it once with the
length of its prints and a `version` that changes whenever its weights, precision
or input window do.

```swift
import VoicePrints

enum MyModel: VoicePrintModel {
    static let version = "my-model-1"
    static let dimension = 192
}

guard let print = VoicePrint<MyModel>(normalizing: output) else { return }
```

Numbers of another length, all zeros or not finite make no print, and neither does
the mean of no prints. The encoded form is `{"model": version, "values": [numbers]}`
and stays stable. Decoding throws for another model and for values that are not a
print.

## Optional speaker separation

Add the `SpeakerSeparation` product to follow who speaks in one stream of sound, on
macOS and Linux. It runs models and engines that you install and name by path:

| | Engine | Model |
| --- | --- | --- |
| `SpeakerSeparator` | NeMo-Speech.cpp 0.4.0, `libnemo_speech_asr_c` | a streaming Sortformer or Nemotron diarization model in GGUF |
| `VoicePrinter` | ONNX Runtime 1.32 or later, `libonnxruntime` | sound in as `[1, samples]`, one voice print out, both `Float32` |

```swift
import SpeakerSeparation
import VoicePrints

let separator = try SpeakerSeparator(configuration: .init(
    library: nemoSpeechLibrary,
    model: diarizationModel,
    geometry: .init(chunkFrames: 6, rightContextFrames: 1, queueFrames: 264, speakerCacheFrames: 264, updatePeriodFrames: 222)
))
let stream = try await separator.stream()
let heard = try await stream.hear(samples)
for frame in heard.frames { print(frame, heard[frame]) }
let end = try await stream.finish()

let printer = try VoicePrinter<MyModel>(library: onnxRuntime, model: voicePrintModel, threads: 4)
let print = try await printer.print(of: samples)
```

Sound is 16 kHz mono between −1 and 1, in pieces of any length. `hear` returns what the
engine keeps: a probability for each of `speakerCount` speakers in every frame of
`samplesPerFrame` samples, numbered from the start of the stream. `heard[frame][speaker]`
is one of them. Later answers may
revise frames that are still kept, and leave out the oldest ones. No frame lies
after the sound. `finish` returns the last frames, which wait for sound after them;
hear nothing more after it.

Let go of every stream and the separator before the process exits: with Metal, the
engine aborts a process that still holds a model.

The geometry is the model's: how much it takes at a time and how much it remembers,
in the model's own frames of 80 ms, whatever `samplesPerFrame` is. Shorter chunks
answer sooner and cost more. Speakers are numbered in the
order they were first heard, in each stream on its own.

`SpeakerSeparationError` tells a library that could not be used, what the engine
said when it failed, a model of another kind, and sound without a voice in it.

## Optional speaker recognition

Add the `SpeakerRecognition` product only to targets that recognize speakers.
`SpeakerPhrase` belongs to the core product and carries a speaker number, text
and `[Range<Duration>]` word spans measured from the start of the audio.
Adapters translate their wire formats before passing phrases to recognition.

The live path takes the user's voice from `VoiceProfileStore.voice(recording:startedAt:)`,
creates `VoiceCheck(voice:onFailure:)`, appends
16 kHz mono PCM16 during capture, then calls `finish(fetch:)` after all audio is
admitted. The closure has type `@Sendable (PCM16Audio) async throws -> [SpeakerPhrase]`
and runs when labels are requested. A transport that uploads audio calls
`await audio.data()` for exactly the admitted PCM16; one that already
holds the audio ignores the argument, and no copy is made.
Incomplete, over-limit recordings never invoke the closure. The check holds the
closure until `resolve`, `cancel()` or its own release, so the closure must not
strongly capture the check's owner.
`resolve(everyone:linesAreSpeakerTurns:waitingUpTo:)` takes the additional delivery budget after the
ordinary transcript arrives. That one deadline bounds both a watcher still checking,
such as for a saved recording, and any labelled reply. Pass `true` for `linesAreSpeakerTurns` only when the
transcript's model breaks lines at speaker turns, as MAI-Transcribe-2's clean
style does; a second line with words then requests labels and withholds
learning. It returns `VoiceCheckResult` with `text`, `everyone`, `outcome`,
optional `labelledReplyTime` and optional `labelRequest`, which says whether
the watcher or that line break started the label request. Failures report a stage
and the original error; they keep everyone's text. Cancellation
before delivery throws `CancellationError` and prevents delivery. `cancel()`
after delivery preserves learning, so normal session teardown is safe. A successful
labelled reply can only withhold learning: it requires at most one speaker and
no dropped labels, and the recording must still pass the standalone coherence
gate.

An app with its own policy, such as one that accepts only a known voice, uses the
model directly: `SpeakerEmbedder().embedding(of:)` turns 16 kHz mono samples into
a `VoicePrint<SpeakerModel>`. Pass speech only, because silence and noise count as
much as words. The app owns its reference prints and limits.

`VoiceProfileStore(accountDirectory:)` owns the local file. Apps supply an
isolated directory per account and call `retire()` before replacing its owner.
`VoiceProfile.isTrusted` indicates a clear majority among up to 24 recent
eligible samples. Read the profile again to observe subsequent learning.
`forget(learnedBefore:)` fences earlier checks and learning.

`learn(from:)` teaches an untrusted profile from earlier recordings. Pass every
finished recording that has words, wherever its audio is, once the library's
index has caught up:
`VoiceHistoryRecording(id:startedAt:finishedAt:transcripts:linesAreSpeakerTurns:pcm16:)`
takes the ID its live capture used, so a recording never counts twice, every unfiltered transcript of the recording and a closure that returns
16 kHz mono PCM16 and may download. It returns `nil` when there is nothing to do,
including for a trusted profile, and otherwise a `VoiceHistory` with `checked`,
`learned` and `unavailable` counts. Leave out recordings from which a voice was
removed. While the profile is untrusted, call again now and then: the store
decides when new or previously unavailable recordings justify another search.
A profile learned by an earlier model is discarded when it is read, so this call
is also what restores the user's voice after an update.

The optional `VoiceLibrary` product shares the learned voice between the user's
devices and apps through the shared iCloud library. Create
`VoiceSync(containerIdentifier:accountIdentifier:profiles:)` with the account the
store belongs to and call `sync(sharesSamples:)` before searching history, now
and then while the app runs, and after forgetting. The closure answers whether
the user shares dictations between apps; it is asked again right before a save,
so answer from `DictationLibraryStore.verifiedProfile()` after a `refresh()` that
succeeded, and check the app's own setting last. Without consent the call still carries Forget My Voice to
iCloud and shares nothing. Search history only once `hasReadICloud` is true, or a
voice forgotten on another device could be learned again. It throws `VoiceSyncError.accountChanged` when
iCloud's account is another one. The container's Production schema needs the
`DictationVoice` record type with the encrypted `voice` field.

A process without the store, such as a keyboard extension, filters with
`VoiceProfile.reference`: a `Codable` `OwnVoiceReference`, `nil` until the profile
is trusted. `OwnVoice(_:)` returns `nil` for a reference from another model.
Such a voice never learns. Publish the reference again after learning and
forgetting.

`VoiceCheck.filter(pcm16:phrases:everyone:linesAreSpeakerTurns:voice:onFailure:)`
is the batch form and does not relearn replayed recordings. See the
[speaker recognition design](speaker-recognition.md) for the rules and model
notice.

Speaker reply validation clamps a word that overruns the reported audio end,
and ignores out-of-audio word times while retaining their phrase text. An empty
reply is valid; missing labels for nonempty combined text remain an error.

### Publication passes

`status().pendingCaptureCount` counts current-account captures that are sealed
and not fully acknowledged. An active or empty recording is never pending.
`publishPending()` first recovers interrupted captures, even without a verified
account, then sends pending `.selected` results, then publishes newest first:
chunks, capture, results, with the last chunk, the capture and its saved results
in one atomic write. A pass waits up to 10 s for the first result of a fresh
recording of at most 1 MiB. Completed writes
keep their receipts across cancellation. A pass-wide account or CloudKit
availability failure throws and prevents reclamation; an individual capture
failure appears as `DictationCaptureFailure.error: DictationLibraryError` while
other captures continue. Cloud and storage failures expose `domain` and `code`
in separate cases, without embedding error descriptions.

`finish()` never deletes the capture directory. Recovery removes finished empty
captures without results, and removes empty captures with results after reopening
the store. This keeps late result writes valid within the creating store.
Hosts should hold background execution from sealing/result archiving through
publication and record pass outcomes in their own diagnostic path.

CloudKit calls use user-initiated QoS. Idempotent creates and fetches retry the
four transient CloudKit codes up to three attempts and 15 seconds of total sleep;
server Retry-After is honored or the pass stops. Offline/network-unavailable
errors and profile saves do not retry within a pass. Every call has a deadline
of 90 s per request plus one second per 16 KiB; reaching it is a retryable
`cloudFailure` with `NSURLErrorTimedOut`.
