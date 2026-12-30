# SpeechKit

Swift speech input for iOS, macOS and Linux servers. `SpeechKit` provides batch and realtime
transcription and crash-safe recording.
The optional `DictationLibrary` product adds an account-fenced CloudKit archive.
The optional `SpeakerRecognition` product adds device-local speaker recognition.
The optional `SpeechDetection` product tells speech from other sound, on device.
The optional `VoicePrints` product holds the voice prints it works with.
The optional `SpeakerSeparation` product tells the voices around one microphone apart, on macOS and Linux.
The `speechkit` command gives scripts and other languages the same transcription
and detection.

## Install

Requires Swift 6.4, iOS 26, macOS 26 or Linux. Add this Swift package, pinned to the
[latest release](https://github.com/emileberhard/SpeechKit/releases/latest):

```swift
.package(url: "https://github.com/emileberhard/SpeechKit.git", exact: "<version>")
```

Link `SpeechKit`, `DictationLibrary` for its archive, `SpeakerRecognition`
for its on-device model and voice filtering, `VoiceLibrary` to share the learned
voice between a user's devices and apps through iCloud, `SpeechDetection` for its
on-device speech detector, and `SpeakerSeparation` to follow who speaks with models
you install.
On Linux, `SpeechKit` transcribes in batch and in realtime but does not record,
and `SpeechDetection`, `VoicePrints` and `SpeakerSeparation` work as on a Mac. The other products need Apple
frameworks.

Apps for Apple platforms get no package dependencies. On Linux, where Foundation
has no working WebSocket client, `SpeechKit` uses SwiftNIO.

## Use

Create a provider with a caller-owned router or relay and pass it to
`TranscriptionEngine`. Provider keys stay on your server. Batch and realtime
adapters cover OpenAI, Azure Speech, AssemblyAI, ElevenLabs and Gemini.

```swift
import Foundation
import SpeechKit

let access = SpeechProviderAccess.relay(try SpeechRelay(
    baseURL: URL(string: "https://speech.example.com/openai")!,
    bearerToken: sessionToken
))
let provider = OpenAITranscriptionProvider(configuration: try .init(access: access, model: "gpt-4o-mini-transcribe"))
let result = try await TranscriptionEngine(provider: provider).transcribe(request)
```

From a script, use the `speechkit` command attached to each release. It needs
`ffmpeg` to read files:

```bash
speechkit transcribe talk.m4a --provider elevenlabs | jq -r .text
```

The [API guide](docs/api-guide.md) covers recording, provider options, realtime
finalization and archive recovery. Your app owns microphone permission,
audio capture, credentials, retention, and user consent before a network request.

`DictationLibraryStore` and `DictationArchive` require an explicit
`containerIdentifier`. Enable that CloudKit container in the containing app's
entitlements; the library has no default container or developer account.
Use a separate local directory for each container so cached records and account
leases never cross container boundaries.

## Develop

```bash
just
just build
just build-ios
just test
```

`just` and hosted CI both build with the Xcode in `.xcode-version`; set
`DEVELOPER_DIR` to that version if it is installed outside `/Applications`. CI
runs the offline tests on macOS and Linux and builds all products for iOS.
`just test-linux` runs them in Swift's Linux image.

An annotated `MAJOR.MINOR.PATCH` tag on `main`, higher than all previous
version tags, waits for push CI to pass on the same commit, then publishes the
release. Its tag message becomes the release notes. Publication runs in
a separate Ubuntu job with no package checkout or build, which attaches the
`speechkit` archives that unprivileged jobs built and tried. A release superseded
while waiting does not replace the newest release as GitHub's Latest.

Default tests run offline. Live transcription tests are opt-in,
configured through environment variables. No credentials are bundled. Speaker-model tests include synthetic reference audio.
See [integration setup](docs/api-guide.md#integration-tests) and
[fixture provenance](SpeechKit/Tests/Transcription/Fixtures/README.md).

[AGENTS.md](AGENTS.md) records ownership and invariants;
[docs/architecture.md](docs/architecture.md) explains the boundaries.

## License and security

[MIT](LICENSE). The optional speaker model retains its
[Apache 2.0 notice](SpeakerRecognition/Sources/Resources/NOTICE.md) and the
speech detector its [MIT notice](SpeechDetection/Sources/Resources/NOTICE.md). The SpeechKit name is descriptive; this license grants no right
to imply endorsement by its author. [PRIVACY.md](PRIVACY.md) describes data flows.
Report vulnerabilities privately through
[GitHub security advisories](https://github.com/emileberhard/SpeechKit/security/advisories/new).
