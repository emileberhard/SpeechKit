export DEVELOPER_DIR := shell('if [ -n "${DEVELOPER_DIR:-}" ]; then echo "$DEVELOPER_DIR"; else scripts/select-xcode; fi')

default:
    @just --list

build:
    swift build --jobs 4

test:
    scripts/check-speaker-model
    swift test --jobs 4

package-command archive:
    scripts/package-command {{ archive }}

test-linux:
    docker run --rm -v "$PWD":/speechkit -w /speechkit swift:6.4.4-trixie swift test --scratch-path .build/linux

build-ios:
    xcodebuild -quiet -scheme DictationLibrary -configuration Release -destination 'generic/platform=iOS' -derivedDataPath .local/DerivedData CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
    xcodebuild -quiet -scheme SpeakerRecognition -configuration Release -destination 'generic/platform=iOS' -derivedDataPath .local/DerivedData CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build
    xcodebuild -quiet -scheme SpeechDetection -configuration Release -destination 'generic/platform=iOS' -derivedDataPath .local/DerivedData CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO build

speaker-model:
    scripts/convert-speaker-model

speech-detector:
    scripts/convert-speech-detector
