# Privacy

SpeechKit is a library, with no analytics, telemetry, hosted service or bundled
credentials. The containing app decides when to record, which service to use,
and which privacy disclosures and consent are required.

Provider requests may contain audio, transcripts, language hints and
vocabulary. A caller-configured router or relay receives those requests and
forwards them to the selected provider. Their operators and providers determine
server-side retention. SpeechKit does not hide or independently authorize that
transfer.

Recording stores retain local audio and metadata until the app's explicit
cleanup policy permits removal. Optional DictationLibrary stores account-scoped
captures, originals, result versions and preferences in the caller's private
CloudKit database, with the app's entitlements. It never selects a developer's
container automatically. Archive replicas and exports remain app-owned files.
Stores and replicas also keep a local delivery record of at most 500 dictations:
their IDs, when each was saved, sent and received, and the last error code. It
holds no text or audio and is never uploaded.
When an iOS app opts into recent sharing, the library also copies each recent
selected transcript and its sealed original into an App Group the host names,
so another app of the same developer on that device can show it at once. The
copy holds no plan, dictionary or account identifier, is partitioned by a hash
of the account and environment, excluded from backup, readable after first
unlock while the device is locked, expires seven days after capture, and is
purged when sharing is switched off or the account departs.

Optional SpeakerRecognition keeps its voice profile in the caller's isolated
local directory, excluded from backup. It retains voice embeddings from up to
24 recent qualifying recordings, including voices outside the majority, each with
its recording's ID and start. It has no upload path of its own. The optional
VoiceLibrary shares the voice through the host's private CloudKit container in an
encrypted field: at most 24 samples per speaker model, only from a trusted
profile and only those that match its predominant voice, which can be wrong.
Forget My Voice also empties that record. Voices are left out of exports. Apps supply the identity boundary, Forget My Voice and any
network operation that fetches speaker labels. Retiring the store and forgetting
a capture revoke late filtering and learning; normal teardown after delivery
preserves the completed capture's learning.

Default tests use synthetic offline data. Optional live tests incur provider
requests; credentials and provider diagnostics remain local. Committed speaker reference
audio is synthetic.
