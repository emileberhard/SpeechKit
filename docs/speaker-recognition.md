# Speaker recognition

`SpeakerRecognition` is the optional SpeechKit product for device-local voice
recognition. Its caller supplies 16 kHz mono PCM16, the user's voice, a
label-fetch closure and a failure reporter. An `OwnVoice` comes from the account's
`VoiceProfileStore`, and then teaches it, or from an `OwnVoiceReference` that a
second process received, and then only filters.
Apps own account identity, settings, synchronization, diagnostics, service
protocols and storage of everyone's text. The profile stays on its device unless
the app adds `VoiceLibrary`, which shares it through the user's iCloud (see
[Sharing the voice](#sharing-the-voice)).
Failure, timeout and doubt preserve everyone's words.

## Sequence and lifetime

`VoiceCheck.append` feeds the watcher while capturing. After all audio has been
admitted, `finish(fetch:)` closes the watcher. With a trusted profile, it requests
labels as soon as the finished watcher asks for them, independently of the plain
transcript. Otherwise `resolve` requests them when the plain transcript marks
another speaker. The closure runs at most once. It receives the admitted audio as
`PCM16Audio`, whose `data()` assembles the 16 kHz mono PCM16 the filter embeds. A
transport that uploads audio asks for it; one that already holds the audio
ignores it and no second copy exists, which at 600 seconds saves a keyboard
extension 19 MB. Incomplete, over-limit recordings never
invoke the closure. `resolve(everyone:linesAreSpeakerTurns:waitingUpTo:)` starts the
caller's added wait budget when everyone's text arrives. That one deadline bounds
everything `resolve` waits for: a watcher still checking, as it can be when saved
audio is admitted faster than real time, and any labelled reply. A watcher still
checking at the deadline keeps everyone's text as undecided without requesting
labels. `resolve` filters labels if available, and
returns a typed result containing delivered text, everyone's text, outcome and
labelled-reply elapsed time. Every attempted label check reports elapsed time,
including failures and timeouts. Delivery races an independent timer; it does
not join a fetch that ignores cancellation. Late replies cannot replace a
result. The injected clock is internal and exists to verify this boundary.

The caller states whether its transcript breaks lines at speaker turns, which
MAI-Transcribe-2 and 2.5 do and paragraph-formatting models do not. When it does, a
transcript with more than one line that has words marks another speaker. The
package owns that reading; the caller owns the fact about its provider. A marked
speaker has three effects: a trusted profile requests labels even when the
watcher heard nothing, the filter may drop a label too short to judge (rule 5
below), and the recording does not teach the profile. A transcript without
words never teaches either: there is no speech of the user's to learn from.

`cancel()` before delivery cancels recognition and prevents delivery. After
delivery it leaves learning alone, because normal session teardown follows
immediately. Learning is owned by the check and releases its task after it
finishes. `VoiceProfileStore.retire()` atomically retires an account's writer;
Forget My Voice fences checks and learning by their start date. Apps retire the
store before replacing an account partition. The batch `VoiceCheck.filter`
uses the same filter without relearning replayed recordings.

The watcher admits at most 600 seconds of audio. An over-limit recording is
never filtered as a prefix and cannot teach the profile. Its recognition PCM
is discarded; ordinary application capture continues. Profile mismatch and
within-recording mixed-voice evidence have separate properties: label requests
and learning exclusions must remain independently owned even while they share
the initial rule.

### While capturing

`VoiceWatch` is fed the same 16 kHz PCM the provider receives, on its own task.
It cuts voiced audio into pieces at pauses, capped at 10 s so that a change of
speaker without a pause still separates. While a piece is open, a 2 s window is
embedded every second. When a piece of at least 1 s ends, one more window covers
its end, and the piece's print is the mean of its windows. That closing window
belongs only to the print: it overlaps its neighbour and would otherwise count
the same speech twice as evidence.

With a trusted voice the watcher requests labels only when a piece or window
recognizes the user at 0.45, and either a piece scores below 0.35 against the
duration-weighted mean of the other pieces, or at least two windows score below
0.35 against the user. The first condition keeps a coherent mismatch from
causing a request that cannot find an anchor. At stop, at most one piece is
still open, so the answer normally arrives while the provider is still
transcribing.

An app runs the watcher whenever Only Mine is selected in a verified account,
because learning needs its answer too, but it asks for voices only while the
profile is trusted. A process with only a reference has nothing to learn, so
without a trusted voice it never loads the model. Batch recovery and Transcribe
Again ask for diarization in their one request while the profile is trusted and
the recording is at most 10 minutes.

### Choosing the user's labels

`VoiceFilter` is an internal pure function in this product. Its inputs are the
diarized phrases, one embedding per label and the profile; its output is the
labels to keep.

1. A label's speech duration is the length of its merged word spans, including
   gaps of up to 150 ms between words; the 1 s and 2 s bars use that definition.
   Its evidence is its own speech: its word spans, padded and
   concatenated, longest first, up to 6 s, embedded as three 2 s windows whose
   last one ends where the evidence does. A single label is never embedded,
   because nothing could be dropped.
2. A label with under 1 s of speech is never embedded or judged; rule 5
   decides whether it is kept. A longer one anchors at 0.45 against the
   profile. It can be rejected only below 0.35 against both references, or
   below 0.30 with 1–2 s of speech. The interval between stays kept.
3. The **anchor** is the judged label that best matches the profile. If no
   judged label reaches 0.45 against the profile,
   everything is kept: the user is not recognizably there, or diarization split
   them into fragments.
4. Any other judged label is dropped only when two references reject it: the
   anchor's speech from the same recording, and the profile. A label matching
   either one at its rejection bar is kept. The same-recording check
   rescues the user's own voice when a change in microphone or room confuses
   the profile; the profile rescues it when diarization splits the user
   unevenly.
5. A label under 1 s is dropped only when the plain transcript marked another
   speaker and an anchor exists: the line break is the provider's evidence that
   another voice is present, and the user is recognized in the same recording.
   The break and the label split are one provider judgement, not two
   confirmations. Without both conditions the label is kept. Its audio is too
   short to embed reliably, so no embedding can veto the drop: a turn-boundary
   error can cost the user a word or two next to the remark, bounded below 1 s
   per label and recoverable from everyone's text.
6. If nothing is dropped, which is the case on a false alarm, the first
   request's text is delivered, so a false alarm costs latency but never
   changes the text. Otherwise the kept phrases are joined by a space. The
   combined `text` is the same phrases, but with line breaks the model inserts
   at some speaker changes. Phrases are speaker turns, so dropping an
   interruption can leave the turn before it without closing punctuation; that
   is accepted.

### Calibration on 2026-12-30

A private harness fed real recordings through this package's own listener. No
recording, transcript, print or identifier is part of the repository. The set
holds 619 dictations by one user (255 minutes, several microphones) and
78 minutes of other people: 906 voiced pieces from voice messages, table
conversations and a room webcam, named by the maintainer after listening. The
profile was the mean of 24 random dictations. Some of the lowest scores in the
user's recordings are noise or somebody else, so the user's rates are upper
bounds.

| Score against the profile | 1% | 5% | Median | 95% | 99% | Highest |
| --- | --- | --- | --- | --- | --- | --- |
| The user's 2 s windows (5,582) | 0.09 | 0.49 | 0.69 | | | |
| Other people's 2 s windows (612) | | | 0.14 | 0.26 | 0.30 | 0.35 |
| The user's dictations as learning samples (577) | 0.61 | 0.69 | 0.84 | | | |

**Watcher and learning.** To test detection, one real piece by another person was
spliced into each dictation.

| | Ordinary dictations | Spliced 1–2 s | Spliced 2–4 s | Spliced 4–10 s |
| --- | --- | --- | --- | --- |
| Labels requested | 8.8% | 98% | 98% | 98% |
| Admitted as a learning sample | 91.5% | 2% | 2% | 2% |

Lowering the piece and window bars to 0.20 cuts requests only to 7.3% and misses
17–23% of the short intrusions, so 0.35 stands. The learning gate compares the
recording only with itself: two windows that each have a match at 0.50 and score
below 0.20 against each other establish a second voice. Of four dictations that
the maintainer marked as holding several people, three request labels and the
same three teach nothing.

**Labels.** Each voiced piece served as a label, scored against the profile and
against the rest of its recording or another dictation.

| Speech | Bar | The user below both | Others below both |
| --- | --- | --- | --- |
| 1–2 s | 0.30 | 1.6% of 1,222 | 96.6% of 321 |
| 2–4 s | 0.35 | 0.8% of 1,444 | 97.3% of 339 |
| 4–10 s | 0.35 | 0.4% of 748 | 97.2% of 246 |

Being below both bars costs words only when the provider also gave those words
their own label. At 0.45, 95–99% of the user's labels anchor and about 1% of
the others do. Evidence helps up to 6 s: over 154 long dictations the user's
lowest score rises from 0.05 with one window to 0.34 with two and 0.52 with
three, while others peak at 0.32. Ten seconds adds inference and no
separation.

**Device.** On an iPhone 14 Plus, CPU only, a window takes 42 ms at the median and
43 ms at p95, so continuous capture costs about 4% of one core, and a label at
most 0.13 s. The first prediction takes 48 ms and loading 276 ms, both hidden
behind the first seconds of speech. The model adds 26 MB to a keyboard extension
and 39 MB to an app at peak. Two checks in a row of 599 s each, with labels, peak
at 39 MB in a bare keyboard extension that uses 8 MB itself and may use 77 MB.
The peak comes from loading the model, before audio accumulates.

### Labelled reply times, 2026-11-11

Sixty-seven labelled requests through the maintainer's own route, including
upload and provider time:

| Audio length | Requests | Median reply | p95 reply | Maximum |
| --- | --- | --- | --- | --- |
| Under 15 s | 21 | 0.872 s | 2.792 s | 3.829 s |
| 15–60 s | 34 | 1.610 s | 2.650 s | 3.538 s |
| 60–120 s | 9 | 2.412 s | 6.442 s | 6.442 s |
| 120–600 s | 3 | 2.329 s | 2.905 s | 2.905 s |

For a transport that already holds the audio, the recommended caller
budget is `min(6 s, 4 s + 5 ms per second of audio)`: 4.15 s at 30 s, 4.6 s at
2 minutes, capped at 6 s. It covers 65 of 67 replies. Two tail replies time out
and deliver everyone; extending ordinary waits to chase that spike is
deliberately rejected.

### Speaker turns in the transcript, 2026-11-13

This replay used the previous speaker model; what it shows about the provider's
line breaks does not depend on the model. A reported leak was a 0.6 s remark by another person inside the user's
dictation: below the 1 s bar, unflagged by the watcher, with a profile that had
lost trust because a recording without words had been learned as a miss. The
sample was 67 screened recordings, 340 ordinary ones and two reported leaks. A new
plain MAI-Transcribe-2 request per recording supplied the transcript the apps
receive; all 409 succeeded.

- **Line breaks:** none of the 340 ordinary recordings has one, so the new
  trigger adds no request there. Thirteen of 67 screened recordings and both
  leaks have one, each in a recording with an assigned other-voice label. The
  plain transcript and the labelled reply's combined text agree on whether a
  break exists in all 118 labelled recordings with a speaker assignment.
- **Requests:** of 21 recordings with another voice, the watcher flags 12, the
  transcript 15, either 18. The watcher still catches three that have no line
  break, so the transcript is an added trigger, not a replacement.
- **Other voices:** with requests as they happen live, 20 of 24 assigned
  other-voice labels are dropped, up from 12. Five of the eight under 1 s are
  dropped; the other three lack a line break or an anchor. Supplying labels for
  every recording would drop 21.
- **The user's words:** none of 119 assigned own-voice labels is dropped. All
  fourteen under 1 s sit in recordings without an anchor, so rule 5 never
  reaches them here. A recording that splits the user into a long and a short
  label and also breaks a line would lose the short part; the sample holds no
  such recording. The five labels rule 5 drops are all assigned to another
  voice; where the labelled text was kept (two of five), each is a
  self-contained remark between the user's phrases, and the other three
  coincide with a short separate line of the plain transcript.
- **Learning:** 4 of the 192 ordinary learning candidates come from recordings
  whose transcript has no words. Each scores below 0.10 against the profile and
  was a trust miss; none teaches now.

The provider's line break is an observed behaviour of the clean transcription
style, not a documented contract. If it stopped, the trigger and rule 5 would
go quiet and the watcher path would remain as before. It is also not
deterministic at the margin: for one synthetic clip with a half-second remark,
identical requests returned the break in some runs and not in others, and a
vocabulary list or an Opus round trip of the audio changed the outcome. Real
recordings were stable: repeating the
69 screened and leak requests with a 57-term vocabulary list kept all fifteen
breaks and added one, again only in recordings with another voice. One synthetic
voice saying "new paragraph" and "new line", in English and in Swedish, got
those words back with no break in six of six requests.

### Embeddings

`SpeakerEmbedder` makes `VoicePrint<SpeakerModel>` values with one Core ML model: [ReDimNet2+](https://huggingface.co/lab260/redimnet2-plus)
B6, 12.7 million parameters, 192 dimensions, Apache-2.0 weights. Its input is
exactly 2 s of 16 kHz audio; the spectrogram front end is part of the graph.
The front end stays at 32-bit precision and the rest is stored and computed at
16 bits, 25 MB in all, with a cosine of at least 0.999 against PyTorch. Audio
shorter than a window is tiled and longer audio is the mean of its windows.

- **Why this model:** on the maintainer's recordings it separated voices best of
  the nine models compared, WeSpeaker's among them, and it keeps doing so when the
  microphone changes. It was trained for channel and codec changes.
- **Why 2 s:** a mean of 2 s windows scores like the same model on the whole
  clip, 3 s windows add nothing, and one window arrives every second. A fixed
  input lets Core ML allocate once. A flexible one was several times slower and
  larger.
- **Why the CPU:** both apps and the keyboard recognize in the background, where
  the GPU is refused and the Neural Engine needs an iOS 27 entitlement.
- **Why the mean of samples:** matching against the best of the 24 stored samples
  instead gave no gain, also across microphones.

Only the compiled `SpeakerModel.mlmodelc` is committed. `just speaker-model`
regenerates it from pinned, SHA-256-verified upstream inputs, checks cosine
against PyTorch, compiles it and updates the synthetic reference and checksum.
`scripts/check-speaker-model` verifies the binary, converter and reference
together. SwiftPM copies the compiled model unchanged and loads it through
`Bundle.module`, so an app and its keyboard each carry a copy. The model's
[notice](../SpeakerRecognition/Sources/Resources/NOTICE.md) and
[license](../SpeakerRecognition/Sources/Resources/Apache-2.0.txt) travel with it.

The model loads when a capture starts and unloads after delivery and learning.
Background Assets would not reach the Developer ID Mac. Core AI is iOS 27 and
later only and reaches no processor that Core ML does not.

### Voice profile

A personal dictation device usually has one frequent speaker. Each eligible
recording contributes one sample: the duration-weighted mean of its pieces, all
its speech up to the recognition limit, with no further inference. The newest 24
form a rolling window in the app's local account directory, excluded from
backup and sync. Other speakers can contribute samples. Sharing a device
can change the dominant voice.

A sample needs at least five matches, counting itself, and a strict majority
of the window at 0.50 cosine similarity. Within that group, two samples
below 0.35 conflict. Exclude the less supported one,
or both on equal support. At least five samples and a strict majority of
the original window must remain. Their normalized mean represents the owner.
This prevents ambiguous samples from joining two evenly split voices while
tolerating an isolated weak pair in an otherwise coherent voice. Among the 577
real samples, 95% of pairs agree and 0.1% conflict.
Without a clear majority, filtering keeps everyone. A clear majority still
needs a recognized speaker in the recording before any words can be removed.

Live learning requires words, no marked speaker change, at least five seconds
of detected speech and no mixed-voice evidence. Multiple attributed speakers
or dropped labels also veto learning. Once the profile is trusted, only samples
that match its voice are learned, so a guest cannot take it over; Forget My Voice
is the way out of a wrong one.

A profile belongs to one model. A file from another model is discarded without
decoding its samples, because prints of different models cannot be compared and
keeping both models to translate would double the download. The voice returns
from history instead.

**Learning from history.** While a profile is untrusted, `learn(from:)` can
search the user's recordings of 5–120 seconds since any forget date whose
transcripts live learning would also accept, newest
first, until it has 24 samples or has heard 100 recordings. If those samples are
trusted on their own, they replace the window; otherwise it stays as it was.
Replacing instead of merging means a dictation cannot vote twice, once live and
once from history, and it needs no record of what live learning already used.
Recordings that could not be read count against the voice: a majority must hold
even if every one of them were someone else. A search cut short by a lost
connection therefore cannot settle on a voice from the readable half.

A search costs up to a minute or two of one core on a phone, so a fruitless one
is remembered with the number of recordings it could choose from, and repeats
after five more. It is not remembered when enough recordings were unavailable that
hearing them could have made the voice trusted. The host can therefore call as
often as it likes until the profile is trusted.
Cancellation, a retired store and a forget date that arrives meanwhile discard
what was heard.

Alternatives rejected: running once per profile, which leaves the user
unrecognized for good when the library had not arrived yet; and spreading the
samples across devices, since every device reports the same source.

**Reference for another process.** `VoiceProfile.reference` is the trusted mean
and its model's version, 192 numbers. A keyboard extension receives it inside its
snapshot and reads no profile file. `OwnVoice` refuses a reference from another
model, so an update filters nothing until the app has relearned and published.

## Sharing the voice

`VoiceLibrary` depends on `SpeakerRecognition` and `DictationLibrary`, which stay
independent of each other. `VoiceSync` keeps one encrypted CloudKit record per
iCloud account, `DictationVoice/dictation-voice-v1`, in the dictation library's
zone. The record holds the latest Forget My Voice and, per model version, at most
24 samples with their recording's ID and start.

- **One record, conditionally saved.** Forgetting and learning change the same
  record, so a stale writer conflicts, reads the server's version and merges
  again. The record is never deleted: a device that was offline would otherwise
  bring a forgotten voice back. One record per device was rejected, because it
  needs a query index, orphan cleanup and a separate forget record.
- **Merging** takes the latest forget date, drops samples of recordings that
  started before it, counts each recording once and keeps the newest 24. Samples
  of other model versions pass through as plain numbers, so an app with an older
  model still applies a forget to them.
- **The shared voice is established.** Only a trusted profile shares, and only
  samples that form a trusted voice on their own, so every reader agrees. Once iCloud holds a trusted voice, a device
  adds only samples that match it, so a guest on one device cannot replace the
  user everywhere. Predominance is not proof of identity; Forget My Voice is the
  way out of a wrong voice.
- **Beside dictation, never in it.** Nothing in capture, publication or
  reclamation waits for a voice. A voice is saved only with a newer recording
  than the shared one has, so idle devices settle; a full one at most daily.
- **Its own field.** The samples are in `voice`, not `payload`, so archive readers
  that request `payload` and `contentHash` do not download them. Archives ignore
  the record type.

Voices are derived data. Exports and reseeding leave them out, and any active
device writes them again after a zone is recreated.

## Transport budget

The caller supplies the added wait after the ordinary transcript. A service
that already retains audio and a second device upload have different latency
costs. The calibration above recommends `min(6 s, 4 s + 5 ms per second of
audio)` for Mumla's retained-audio transport; the caller applies that policy.
A second device upload needs its own measured budget. A request triggered by
the transcript starts when the budget does, so the whole labelled reply must fit
inside it; the measured reply times above were taken from request start. The producer admission cap bounds a previously unbounded backlog.
Batch filtering now always preserves the caller's original text when no label
is dropped, including empty or unjudged labelled replies.

## Verification

Offline Swift Testing covers the synthetic model reference, segmentation,
filtering, trust and history. Package-level sequence
regressions verify bounded delivery with an uncooperative fetch, stable delivery
after late replies, cancellation, post-delivery learning, the transcript's
speaker-turn trigger and the transcripts that may teach. A reference
inference runs through the package bundle on macOS and an iOS simulator; model
loads, builds and device performance are separate evidence. App wire decoding
and session integration remain consumer tests.

## Release compatibility

A profile file keeps its format. An older version that shares the directory
sees another model's version, discards the file and learns again. The recording
library format is unchanged.
