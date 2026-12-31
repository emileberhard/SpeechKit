# Architecture

`SpeechKit` owns speech transports and durable recording. `DictationLibrary`
adds CloudKit publication and explicit archive replication without changing
capture or provider behavior. Apps own permissions, UI, capture, user consent,
credentials and retention policy. The producer store alone keeps its cache of
CloudKit-acknowledged originals within half its cap, so capture never depends
on an app remembering to free uploaded audio.

Provider adapters encode each API and define the finalization contract.
One WebSocket connection implementation owns readiness, transport failures and
shutdown. Each connection starts with fresh transcript and commit state.
The ElevenLabs adapter exposes the VAD pause duration and timed words to the
capture owner. The service can omit whole passages from otherwise successful
commits. A single word count cannot distinguish that from pauses. Word times
give callers a way to check against their meter without retaining audio here
or adding a second speech detector. Automatic commit boundaries and word
times are estimates, so keep the recording until the caller accepts the text.
An OpenAI transcription failure ends the stream even if a final commit is
outstanding.
`SpeechProviderAccess` and the shared URLSession factory own authorization and
transport customization. Audio processing takes values; lifecycle owners bound
buffers and make cancellation and teardown explicit.

The archive receives a required container identifier instead of selecting a
particular app's container. A hardcoded default would couple every consumer to
one developer account; deriving it from the default entitlement would make the
shared-container choice implicit. Explicit injection is the smallest boundary
that preserves current callers and supports independent apps. The caller must
keep each container's cache in a separate directory. This assumes a store's
container never changes during its lifetime; changing that requires a new store
and directory. Existing zone names, record formats, account fencing and chunk
sizes remain stable so current app data stays readable.

The public repository starts with curated source history. Provider-generated diagnostics remain local. The speaker tests carry only
synthetic fixtures moved from the public consumer test suite. The fixture script records synthetic sentences and takes
credentials explicitly. Offline tests require no provider account.

The store keeps an in-memory index of capture summaries (account, seal, receipt
and file presence) keyed by structural folder path. The first call that needs
it loads it in a `@concurrent` task, so the actor keeps serving cheap calls such
as `profileState()`, `makePlan` and `beginCapture` meanwhile. Later calls
re-read only captures that store operations changed, marked once each operation
finishes because publication suspends between uploads; unsealed captures, whose
writer owns `capture.json`; and folders whose last read failed. A change another
process makes to a settled capture is therefore seen only by a new store. Immutable record
names and durable acknowledgements determine pending payloads before originals
or results are opened, and publication re-reads each pending manifest before
uploading it. Unpublished originals still undergo full hash validation; hashing,
chunk staging and `entries()` reads run off the actor, and resumed uploads seek
directly to missing chunks.

Decision, 2026-11-07. Dictation start must not queue behind library
maintenance. Every publication, status, entry and recovery call
used to enumerate and decode the whole archive synchronously on the actor, so a
start waited for the scan that follows each dictation. Moving the same scans off
the actor would keep their cost on every call, several times per refresh. A
persistent index would add a second durable truth and its crash-consistency
contract. The in-memory index removes the repeated scans while disk stays
authoritative; it costs one off-actor scan per store lifetime and relies on the
exclusive producer lock taken before opening the journal. A competing open
fails immediately with EWOULDBLOCK. Writers retain the lock while they can
still modify the directory.

The publication benchmark (see the API guide's Benchmarks section) seeds 2,000
published captures, then reopens the store 15 times and measures first use and
a publication pass after one dictation while a probe task repeatedly calls
`profileState()`. In a release build on an M6 Mac, medians before the index:
first use 107 ms with the probe blocked throughout, publication 335 ms with the
probe waiting up to 287 ms. With the index: first use 389 ms, now decoding every
manifest once and off the actor, with a longest probe wait of 0.4 ms;
publication 2.95 ms with a longest wait of 0.67 ms.

The index only selects candidates. Publication, receipt resets and releases
re-read each candidate's manifest and receipts from disk before acting, so an
operation still in flight elsewhere cannot mislead them; a capture whose folder
does not match its account stamp reads as invalid and is never indexed.

Failures have one owner per source: index reads clear a folder's failure when
it reads again, recovery and publication each clear theirs on success, and
`entries()` and each reclaim pass replace theirs. Recovery selects unsealed,
journaled and unreadable captures plus its own earlier failures on every call;
a recovered capture is sealed without a journal and is not revisited. The actor claims each
interrupted capture once, seals and hashes off actor, then commits the
manifest before removing the journal. Concurrent recoveries join that work. Storage status uses the
capacity owner's accounting, rather than recounting the tree on each foreground
pass. Opening starts one off-actor walk for the store's byte count, which results
and account verification await and a dictation start does not: a capture begun
before the walk ends is admitted against the bytes written since opening, and
bytes written during the walk can be counted twice until the store reopens,
erring toward a fuller store. Writes and removals update the count after that.
The reader loads its byte count with its catalog before its first operation.

A synthetic measurement with 33 published one-second captures and 32 immutable
results exercised reopening, recovery, refresh, publication, and the consumer's
status/held-count delivery twice (launch then foreground). Temporary read-site
instrumentation counted successful metadata reads and hash/chunk audio reads,
excluding fixture construction. Against `d5e03d9`, audio reads fell from 132
(1,953,468 bytes) to zero; metadata reads fell from 593 (272,398 bytes) to 168
(69,653 bytes). These are application read counts, not kernel disk I/O or device
CPU measurements. The optimized consumer uses the returned publication status.

Every target builds with `NonisolatedNonsendingByDefault`, the semantics all
current consumers already use for their own code. Nonisolated async APIs run
on the caller's actor, so callers keep non-Sendable state without crossing an
isolation boundary and avoid a hop for request setup and waiting. Work that
grows with a payload stays off that actor through `@concurrent`: multipart and
base64 request bodies, recording and capture files, and archive chunk reads. Keeping the old
default would hop on every call; marking every function `@concurrent`, as the
migration fix-its do, would keep the hop without documenting which work needs it.

## Build and release ownership

The public package remains SwiftPM-only. `SpeechKit`'s transcription,
`SpeechDetection`, `VoicePrints` and `SpeakerSeparation` also run on Linux; recording, the archive and
speaker recognition require Apple frameworks. Hosted macOS tests and a
generic iOS Release build cover the Apple platforms, and the same tests run in
Swift's Linux image. `DictationLibrary`'s
generated Xcode scheme includes its `SpeechKit` dependency, so unsigned iOS
builds of it, `VoiceLibrary` (with `SpeakerRecognition`) and `SpeechDetection` cover all products without
maintaining another project. The package has no lockfile, and on Apple
platforms no external dependencies. `.xcode-version` pins the Xcode for CI and
`just`. Every push to `main` finishes its CI, because a release tag may name any
pushed commit.

On Linux, `URLSession` never answers a WebSocket upgrade, and packages built on
SwiftNIO's own client drop the status and headers of a refused one, which the
relay contract needs. `SpeechKit` therefore has its own small client on SwiftNIO in
`Shared/Linux`, behind the same internal type as Apple's. The manifest adds
SwiftNIO and leaves out the files that need Apple frameworks only when it is read
on Linux, so an app's resolved packages stay what they were. Sources choose a
platform by file; a condition inside a file only imports `FoundationNetworking`
or replaces one setting or type. Files in `Shared/Linux` keep names of their own,
because SwiftPM compares names before it excludes files.

CI owns all compilation and offline tests. The tests, the iOS build and the
packaged command share no output, so they run as parallel jobs and the run passes
only when all do. Tag admission validates a plain,
annotated, newest SemVer on the default branch, then waits for that commit's
push CI rather than rebuilding it. Only the downstream Ubuntu publisher
gets a write token; it checks out and executes no package code. This replaces a
macOS release job that ran the tests again with release credentials. The
publisher reads the current tags before setting GitHub Latest, so an admitted
release overtaken during its wait can still publish without replacing a newer
release. It publishes the tag annotation verbatim as the release notes.

Libraries are distributed as source. The `speechkit` command is the only binary.
CI and unprivileged release jobs build it for macOS and Linux with
`scripts/package-command`, which
deletes the build and then runs the unpacked archive through a symbolic link,
because the detector's weights are a resource beside the executable and SwiftPM
otherwise falls back to the build directory. On Linux it carries the Swift
runtime, so the host needs no toolchain. Tags remain immutable, and consumers control their
pins; a library release neither upgrades nor deploys a consuming app.

## Account continuity

A capture must not wait for an explicit decision because the account was
briefly unverifiable. The store remembers the last verified account in its
root (`account.json`) with that account's cached profile. Before the first
verification of a launch, and after `CKAccountChanged` until the store confirms
the account again, a plan freezes that profile with the expected account instead
of a session. The capture records it as `expectedAccount` in its local
`capture.json`, stays in quarantine and reads as `awaitingVerification`. Each
publication pass verifies the identity first, then assigns sealed captures whose
expected account matches to that partition and stamps them. A capture whose
expected account differs from the verified one keeps its expectation, stays
local and silent, and publishes if that account signs back in.

A capture with neither a stamp nor an expectation is ownerless: a plan made
with no known account (`DictationPlan(unverifiedProfile:)`), or any capture an
app recorded before 0.11. The first pass with a confirmed session assigns it to
that account once it is sealed and its writer has finished, unless a switch
from a different account is recorded and the capture started before it.
`account.json` records that switch as `since`: the moment this account was
first verified after a different one. A sign-out marks the file `signedOut`
instead of deleting it, so planning forgets the account but the next
verification can still tell a different account from the same one returning;
iCloud account switches always pass through a sign-out. Adoption remembers the
lease's account before it assigns anything, so the switch is recorded even when
the pass did not go through `refresh()`. Ownerless captures failing the rule
stay local, are never listed and count only in `heldCaptureCount`.

`CKAccountChanged` posts for any account status change, and most carry the same
identity. The store keeps its session, stops stamping new captures and
re-verifies; only a different identity ends the session and yields nil from
`accountEvents()`, and a sign-out also forgets the last verified account.

Through 0.11 every ownerless capture waited for someone to choose Assign, and
they accumulated unnoticed; 0.12 removes that and the manual release, so sync
needs no decisions. Adopting into whichever account verifies next would move
audio into the wrong account after an account switch; the recorded switch
bounds that to captures started under the current account. An `account.json`
written by 0.11 has no `since` and counts as no switch, so captures held under
0.11 are adopted by the account it last verified. Both new fields are optional
and local; 0.11 decodes the file with synthesized `Codable` and ignores them,
treating a signed-out file as the last verified account, which only makes its
captures wait for that account. `expectedAccount` is optional, omitted when nil
and stripped from published payloads. If CloudKit ever reported a transient
different identity, expected captures keep waiting and publish when the real
identity returns.

## Reader catalog

A bulk download belongs to the account that supplied the catalog. Each worker
checks that account before joining a download keyed by account and capture.
A change of account stops the pass. Each downloaded chunk still needs an
identity check and the original still needs a matching hash before installation.

`DictationArchive` keeps a derived catalog per account partition
(`catalog.plist`): each capture's result and outbox IDs, whether its original is
present, and the catalog revision at which that last changed, plus the
partition's byte count. Every write through the reader runs in a mutation
scope: the outermost write creates `catalog.dirty`, and the scope's end writes
the catalog and then removes the marker. `state.json` names the catalog's
generation. Opening the reader reads nothing; the first call loads the catalog
off the actor, or rebuilds it with one enumeration when it is missing,
unreadable, of another format, marked dirty, or of a generation `state.json`
does not name. Older versions rewrite `state.json` without that unknown key on
every refresh, so a replica they refreshed is rebuilt. `changes(since:)` returns the entries whose
revision is above the caller's cursor; a cursor from another generation or ahead
of the catalog gets every entry, marked complete. `refresh()` writes
`state.json` only when the change token moved, records arrived or skipped
records were retried, and once when it finishes. A record that fails to apply is reported in `problems` by name and
no longer stops the catch-up or its token. Skipped records are retried once per
launch: each reader instance's first refresh of a partition fetches every
record named in `problems` by ID and applies it again, so a record a newer
consumer wrote in a form this version could not read is recovered once an app
update brings the newer decoder. A record that applies or no longer exists
leaves `problems`; one that fails again stays for the next launch.

Decision, 2026-12-03. The 2026-11-07 decision rejected a persistent index for
the producer store, which holds one device's captures and pays one scan per
store lifetime. The reader's replica holds every device's captures, over ten thousand
in an active library, and consumers recreated the reader on account changes and
read `entries()` after every refresh: about 2.5 whole-replica reads per refresh,
plus a byte-count walk at opening that took seconds on a main actor. The catalog is derived data: disk stays authoritative, any doubt rebuilds
it, and losing it costs one rebuild. The dirty marker and the generation in
`state.json` give crash and downgrade detection without a journal. The producer
keeps its in-memory index unchanged. If writers outside the reader ever modify
a replica, they must remove the catalog or write the dirty marker.

The replica benchmark writes a synthetic partition of 11,000 captures, each
with one result and a small original, and drives the reader against the fake CloudKit server,
so cloud round trips are excluded. In a release build on an M6 Mac, the first
refresh, which rebuilds the catalog, took 1.64 s, and one full read
(`changes(since: nil)`, what `entries()` cost on every refresh) 1.55 s.
Reopening the reader and refreshing with an empty delta took 52 ms. A warm
empty-delta refresh, `publishPendingResults` and `changes(since:)` together took
a median of 1.7 ms over 20 runs (0.8 ms in an earlier run). Each such cycle
still makes the zone-change request and the identity checks against CloudKit.

## Instant dictations

Decision, 2026-12-14. A transcript already in iCloud took 73 seconds to appear
in a reader: it waited for the capture's audio before its result could be
sent, and the reader reread its whole replica at launch. Three changes give the
newest text a direct route while keeping every existing owner and record type.

Early results. `DictationResultDelivery` marks which version the user received.
A `.selected`, nonempty, non-failure result is sent as soon as `addResult`
stores it, through the same store, receipts and typed failures, while another
capture's upload may be suspended; the pass sends such results first. Since
2026-12-25 it travels with a small sealed original in one write (see One write
per dictation). It is
eligible only for a capture stamped for the confirmed session that already has
recoverable audio, so a reader never receives text for a capture that can
vanish. Capture visibility still implies complete audio, unmarked results keep
the capture-first order and the reclamation predicate is unchanged. Receipts
became read-merge-write on the actor with an in-flight set, because a pass that
wrote the receipts it loaded before a suspension would erase a concurrent
early receipt; a reseed bumps a receipt generation instead of a pass-local
flag. The alternative of a second "latest" record or another sync engine would
add a mutable cloud record and a second owner of retries.

Result-only archive entries. Readers already stored a result before its
capture but could not list it. The catalog (format 2, so every reader rebuilds
once on upgrade) indexes result-only folders, `changes(since:)` and
`projectChanges` return their results as `unpairedResults`, and a capture's
arrival bumps its entry. Export, reseed and replication account for them, and
export never reports `complete` while one exists. Each reader instance fetches
missing captures for unpaired results once, the same way it retries skipped
records. `refresh(onPage:)` closes the mutation scope per page, after files and
the token are durable, and writes the catalog only when it changed, so a kill
while waiting for the next page leaves a valid catalog. `projectChanges` reads
keyed batches from disk without network and drains concurrent changes before
returning its cursor; the caller stores that cursor after its own commit.

Recent sharing. On iOS a producer and a reader of the same developer share an
App Group the hosts name. The library owns its format: per environment and
hashed account, one atomically replaced manifest of compact items (capture,
selected result, audio descriptor; no plan, dictionary or identifiers) and
immutable audio copies. Only the publisher writes, serialized in its store;
either app cleans up. Mutations that can race with cleanup run under a short
`flock` on a lock file in the group: reserve and evict, then copy and hash
outside the lock, then revalidate the cleanup generation, reservation, consent
and confirmation and install with the manifest written last. No lock is held
across a suspension, because iOS terminates a suspended app that holds a lock
in a shared container. Readers open snapshots without locking, verify the open
file's size and hash, and recheck the account and consent before returning.
Content-free `notify(3)` posts prompt active readers; nothing depends on
delivery. Consent is the existing `archiveEnabled`; an explicit off is a
durable marker in the group that only an explicit on, or a fetched off followed
by a later fetched on, clears, so neither app's stale cached profile can
re-enable sharing. Re-enabling never republishes earlier captures. Losing the
group loses nothing: the producer's private store and CloudKit remain
authoritative, and the group expires after seven days.

Limits are 32 captures, 1 MiB of manifest and 64 MiB of logical bytes for the
whole group including reservations and staging. Eviction drops the oldest audio
before the oldest text, records it so reconciliation does not churn, and skips
an original larger than half the budget. Files use
`completeUntilFirstUserAuthentication`, matching the journal, so delivery
works after first unlock with the device locked; both group members can read
the copy then. Assumptions that would change this: a Mac group or a second
writer would need writer arbitration, and a group shared by more than two apps
would need per-member consent.

## Timed transcripts and the command

Scripts, services in other languages and agents need what the dictation API leaves
out: who said what, and when. `transcribeTimed` on the Azure Speech and ElevenLabs
adapters returns the ordinary `TranscriptionResult` with turns, each with the
provider's own time range, an optional speaker and its words. It accepts replies
that the decoder behind `transcribeSpeakers` refuses, such as a turn without a
speaker, because a transcript loses nothing by keeping them, while the voice filter
would drop somebody's words. The methods share no protocol until a caller needs to
treat providers alike.

Nobody waits at a keyboard for a file, so these requests allow five minutes for an
answer. An hour of audio took 14 s with Azure on 2026-12-30, and ten minutes took
10 s with ElevenLabs. A status that says the provider is busy or failed is retried
four times, after `Retry-After` when present and not above a minute; a date there ends
the attempts. A request whose connection drops is not sent again.

`speechkit` is an executable target on top of the libraries, with no dependency of
its own. Two commands with a few options did not justify an argument parser that
every consumer of the package would resolve, or a nested package with its own
manifest. `ffmpeg` decodes every input to 16 kHz mono, which covers video and Linux,
and the audio travels as WAV: MAI-Transcribe answers HTTP 500 to FLAC written to a
pipe, whose header has no length. The provider is a required option because it decides
who receives the sound and which account pays. `detect` prints probabilities and
leaves thresholds, gain and pauses to its caller, like the library.

## Speech detection

`SpeechDetection` is an optional product without dependencies. It answers one
question, how likely a 32 ms frame is to be speech, and leaves thresholds,
pauses and capture to the caller. A `VoiceActivityDetector` value holds one stream's
state; streams share the weights.

It evaluates [Silero VAD](https://github.com/snakers4/silero-vad) v6.3 in plain
Swift. Every part of that network, from its spectrum to its recurrent gates, is a
matrix applied to a window of numbers, so one inner loop covers it and the
package needs no inference engine on any platform. The probabilities stay within
0.001 of the ONNX model on the reference audio. A frame takes about 0.07 ms in a
release build on an M6 processor. Apple platforms multiply with Accelerate, which
keeps unoptimized builds faster than real time; the loop for Linux takes 15 ms a
frame without optimization, so run a server in release.

ONNX Runtime and NeMo-Speech.cpp run the same model but add a binary dependency
of megabytes per platform for a network of 0.3 million numbers. Core ML does not
reach Linux. Reconsider an engine if
a successor of the model no longer fits in a short file.

`just speech-detector` extracts the 16 kHz weights from the pinned, SHA-256-verified
ONNX file and writes the reference probabilities the tests compare against.

## Speaker separation

`SpeakerSeparation` runs two models a server or a Mac app installs itself:
NVIDIA's streaming diarization models through
[NeMo-Speech.cpp](https://github.com/NVIDIA/NeMo-Speech.cpp), and any voice print
model in ONNX. It hands over each speaker's probability per frame and a `VoicePrint`.
Thresholds, names and memory stay with the caller.

Both engines are opened with `dlopen` through their C interfaces, so the package
ships and links no binary: a consumer chooses the build with Vulkan, Metal or
another backend and updates it on its own schedule. The committed headers fix which
versions fit. ONNX Runtime hands out its interface by version and refuses when it is
older than the header; NeMo-Speech.cpp's configuration carries its own size.
A library stays open for the life of the process, because neither supports being
unloaded after it has started threads.

Each engine has one serial queue of its own, as the executor of its actors, so work
that takes a second never holds a thread of Swift's pool. A `SpeakerSeparator` and all
its streams share that queue: the streams use one model, and the text of an error
belongs to the latest call on its thread. A `VoicePrinter` prints one stretch at a
time. Streams and models are closed where their last reference ends, not on the
queue, so nothing is left open when the caller goes on to exit.

`SpeakerRecognition` keeps its Core ML model, which needs no installation and works
on phones. Its prints and those of the same network in ONNX are different models to
`VoicePrint`, because precision and input window differ.

## Speaker recognition

`SpeakerRecognition` is an optional product depending on `SpeechKit` only for
`SpeakerPhrase`. It owns the ReDimNet2+ model and conversion,
watcher, filtering thresholds, profile learning and its local file store, and
history replay. Apps supply the isolated account directory and history as
16 kHz mono PCM16. They own settings, synchronization, diagnostics and
where unfiltered text is retained. The model loads through `Bundle.module`;
its compiled resource is copied unchanged so SwiftPM never compiles an
mlpackage in its build sandbox. Its Apache-2.0 notice travels in the resource
bundle. The core phrase carries speaker, text and word spans from audio start;
provider wire representations stay at their boundaries.

A separate product keeps the model out of consumers that need only speech
transport. Copying the engine into each app would give calibration and model
versions multiple owners; placing it in the core would add its model to every
consumer. A separate repository has no present benefit over a target. A new
model discards the profile and relearns it from the user's recordings. See [speaker recognition](speaker-recognition.md)
for model provenance, rules and calibration.

`VoiceLibrary` joins that profile to `DictationLibrary`'s CloudKit zone, so neither
product depends on the other. `SpeakerRecognition` owns merging and trust,
`DictationLibrary` the record schema and transport, and `VoiceSync` the account
check and conflict loop. [Sharing the voice](speaker-recognition.md#sharing-the-voice)
has the contract.

`VoiceCheck` owns the watch, label fetch, delivery race and post-delivery
learning. Apps supply the added wait budget because their label transports
have different upload costs. Cancellation before delivery prevents delivery;
normal teardown after delivery preserves learning. A retired store and the
synced forget date fence late writes. A fetch is cancelled at the deadline but
never joined, so uncooperative network work cannot hold up plain-text delivery.

## Publication reliability

A producer must publish a completed recording promptly without advertising an
incomplete original. One pending predicate selects only sealed, unpublished
captures in the current account. A pass owns interrupted-capture recovery before
account verification, then sends pending selected results (see Instant
dictations), then publishes newest first: audio chunks, capture metadata,
results, with the last chunk, the capture and its results in one atomic write.
Capture visibility still implies complete audio. The schema and atomic create
policy stay unchanged.

The store actor alone removes empty captures. Finished empty writers with
results remain addressable for late results during that store's lifetime;
reopening discards their results with the empty capture. Empty captures without
results can be removed immediately by recovery. Writer-side deletion would race
result writes and recreate a manifest-less directory.

A completed send's receipt is committed before cancellation is observed, after
checking that the session is still current and confirmed. Each pass verifies
the account identity once, before it adopts or sends anything; every following
send checks cancellation and the confirmed session without another identity
round trip, and an account notification during a pass clears that confirmation,
so the next send stops. Whole-pass account, network, service, rate, quota and
zone errors throw, so a stopped pass never reclaims originals. Other errors are
isolated to a capture. Typed cloud and storage failures retain domain and code;
the package emits no publication logs.

The CloudKit adapter configures database calls at user-initiated QoS, with all
other configuration defaults intact. Idempotent create and fetch operations get
at most three attempts, retrying network failure, service unavailable, rate
limiting and zone busy, with cancellable waits. Retry-After takes precedence over
jittered exponential backoff; total sleep is capped at 15 seconds. A larger
server delay stops this pass rather than retrying sooner than requested.
Network-unavailable and profile writes are not retried. Atomic partial failures
are unwrapped for the requested record so equal-hash conflicts acknowledge an
already committed write. Hosts own background time across sealing, results and
publication.

The store owns retries across passes, so no host needs a retry control. A
failed pass, a failed `refresh()`, capture failures caused by CloudKit, and a
profile the store could not fetch for the current session (even when a refresh
served the cached profile instead) each schedule the next automatic pass, with
jittered exponential backoff from 2 s doubling to a 5-minute cap. That pass
resolves the account and fetches the profile again whenever the session is
missing, unconfirmed or still lacks a fetched profile. New captures and
results, a successful pass with a fetched profile and an account notification
reset the backoff, and a satisfied network path after an unsatisfied one starts
the pending pass at once. A server's Retry-After takes precedence: new work and
a restored network do not shorten it. A signed-out account waits for the next
account notification instead of retrying. Every pass, requested or automatic,
reports one `DictationPublicationOutcome` through `publicationOutcomes()`,
which hosts log. Leaving retries to hosts produced a retry button in one app
and none in another, and a capture that failed once waited for the next
foreground.

### One write per dictation

Decision, 2026-12-25. A dictation used to be three or more CloudKit writes, and
every write asks Apple to wake the user's other devices. Apple rations those
wake-ups, so three per dictation used the ration three times as fast. The last
audio chunk, the capture and its saved results now go in one atomic
`modifyRecords` call. Record types, names, payloads and hashes are identical to
those of earlier releases, so old and new versions read each other's records;
the change feed may return a batch in any order, which readers already accept.

- Originals up to 1 MiB, more than a minute of speech, go with their text. A
  larger original would delay the text, so its selected text still goes first
  in its own write.
- On a weak network even a small original is slow. After 5 s the shared write is
  abandoned and the text goes alone, and texts keep going alone until audio is
  fast again. After a failed audio write the retry sends the text first.
- A result saved while its capture is sealing waits up to 2 s for the seal; a
  pass waits up to 10 s after sealing for the first result of a fresh, small,
  uninterrupted capture, then sends the audio without it.
- Every chunk but the last goes in its own request, so an interrupted long
  upload resumes from its receipts.
- One bad record refuses the whole batch, so the store then sends the records
  one by one, in the old order, and only the bad one stays pending. That path
  also confirms records whose first answer was lost.

Batching several captures in one write was rejected: one bad capture would hold
up the others, and dictations rarely arrive together.

### Calls that never return

Decision, 2026-12-25. Recordings could reach iCloud hours after their text.
CloudKit lets one operation run for seven days by default. A single upload that
never answered kept its pass open, every later request joined that pass, and
only restarting the app started a new one; the text kept arriving because it is
sent beside the pass. `BoundedCloud` now ends any CloudKit call after 90 s per
request plus one second per 16 KiB (about ten minutes for a full chunk), even if
the call ignores cancellation, and the timeout is an ordinary retryable failure.
`CloudKitLibraryCloud.bounded` is the only way to create a client, so no call can
skip the deadline.
A capture that stopped a pass goes last in the next one, a cancelled pass
schedules a retry, and text that fails beside a running pass is tried again by
it.

### Storage at its limit

Result text, upload receipts and the account stamp are written even at the
storage limit, like the profile cache. Refusing them lost the text of the
recording that reached the limit, and left a full store unable to record what
iCloud already had, so it never freed space.

Decision, 2026-12-28. Sealing a recording is not refused either. The original is
about an eighth of the 48 kHz journal it replaces, so sealing briefly adds that
much and then frees the journal. Refusing it left the recording that
reached the limit unsealed: it could not upload, so its space was never freed,
and when it held most of the store no later pass had room to seal it.

The archive follows the same rule. Its limit covers downloaded originals; the
catch-up, its token and new result versions are always written. A replica filled
with originals used to refuse the text of Transcribe Again and stop receiving
dictations from other devices.

### Delivery record

`deliveries()` on the store and on the archive returns, per dictation, when it
was saved, last attempted, sent and received, and the last error as a domain and
code. It is a local file, `deliveries.json`, that never leaves the device, holds
no text, audio, account or device name, and keeps 500 dictations, undelivered
ones first. A damaged file starts over empty; nothing depends on it.
