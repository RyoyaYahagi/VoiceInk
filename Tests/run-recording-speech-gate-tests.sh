#!/bin/bash
# Offline integration tests with bundled 16 kHz mono speech fixture; no API keys/network required.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FRAMEWORK="${WHISPER_FRAMEWORK_DIR:-$HOME/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework/macos-arm64_x86_64}"
# Headless/Seatbelt runs cannot rely on macOS `say` (it can emit a 0-frame WAV), so default to a deterministic repo fixture.
SPEECH_WAV="${SPEECH_WAV:-$ROOT/Tests/Fixtures/speech-gate-sample.wav}"
if [[ ! -s "$SPEECH_WAV" ]]; then
    echo "error: missing or empty speech fixture: $SPEECH_WAV" >&2
    exit 1
fi
TEMP="$(mktemp -d "${TMPDIR:-/tmp}/voiceink-speech-gate.XXXXXX")"
trap 'rm -rf "$TEMP"' EXIT
APP="$TEMP/VoiceInkGateTests.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/VoiceInk/Resources/models/ggml-silero-v5.1.2.bin" "$APP/Contents/Resources/"
swiftc -parse-as-library -O -F "$FRAMEWORK" -framework whisper \
    -Xlinker -rpath -Xlinker "$FRAMEWORK" \
    "$ROOT/VoiceInk/Features/Recording/Streaming/RecordingSpeechGate.swift" \
    "$ROOT/Tests/RecordingSpeechGateTests.swift" \
    -o "$APP/Contents/MacOS/gate-tests"
"$APP/Contents/MacOS/gate-tests" "$SPEECH_WAV"
