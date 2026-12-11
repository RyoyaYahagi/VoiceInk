#!/bin/bash
# Offline unit tests for shared cloud streaming error/event mapping and fallback transitions.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d /tmp/voiceink-streaming-error-mapping.XXXXXX)"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library -O \
    "$ROOT/VoiceInk/Infrastructure/Providers/Transcription/Contracts/StreamingTranscriptionProvider.swift" \
    "$ROOT/VoiceInk/Infrastructure/Providers/Transcription/Cloud/Streaming/CloudStreamingProviderSupport.swift" \
    "$ROOT/VoiceInk/Features/Recording/Streaming/StreamingTranscriptionService.swift" \
    "$ROOT/VoiceInk/Features/Recording/Workflows/TranscriptionSession.swift" \
    "$ROOT/Tests/StreamingErrorMappingTests.swift" \
    -o "$TEMP/streaming-error-mapping-tests"
"$TEMP/streaming-error-mapping-tests" "$ROOT"
