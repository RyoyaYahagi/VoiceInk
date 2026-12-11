#!/bin/bash
# Offline tests for recording state guards, AutoLearn dismiss rollback, and LocalCLIService process safety.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMP="$(mktemp -d /tmp/voiceink-state-process-safety.XXXXXX)"
trap 'rm -rf "$TEMP"' EXIT
swiftc -module-cache-path "$TEMP/module-cache" -parse-as-library -O \
    "$ROOT/VoiceInk/Core/Recording/RecordingState.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnTypes.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnDataRepair.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewEligibility.swift" \
    "$ROOT/VoiceInk/Infrastructure/Persistence/AppDirectories.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/AutoLearn/AutoLearnReviewProposalStore.swift" \
    "$ROOT/VoiceInk/Features/Dictionary/Workflows/WordReplacementVariants.swift" \
    "$ROOT/VoiceInk/Infrastructure/SystemIntegration/Processes/ShellCommandEnvironment.swift" \
    "$ROOT/VoiceInk/Infrastructure/Providers/Enhancement/LocalCLI/LocalCLIService.swift" \
    "$ROOT/Tests/StateAndProcessSafetyTests.swift" \
    -o "$TEMP/state-and-process-safety-tests"
"$TEMP/state-and-process-safety-tests"
