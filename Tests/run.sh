#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
build=$(mktemp -d "$PWD/build/player-tests.XXXXXX")
trap 'rm -f "$build/decoder" "$build/playback" "$build/lists"; rmdir "$build"' EXIT
xcrun swiftc -enable-bare-slash-regex HDrezkaTV/Models/Models.swift \
    HDrezkaTV/Parsing/StreamDecoder.swift Tests/StreamDecoderTests.swift -o "$build/decoder"
"$build/decoder"
xcrun swiftc -enable-bare-slash-regex HDrezkaTV/Models/Models.swift HDrezkaTV/Core/{PlaybackPreferences,WatchProgressStore}.swift \
    HDrezkaTV/Parsing/StreamDecoder.swift \
    HDrezkaTV/Features/Player/{PlaybackDiagnostics,PlaybackRecovery,BufferReserve,PlaybackInfo,StartupRace}.swift \
    Tests/main.swift -o "$build/playback"
"$build/playback"
xcrun swiftc -enable-bare-slash-regex HDrezkaTV/Models/Models.swift HDrezkaTV/Core/{PlaybackPreferences,WatchProgressStore}.swift \
    HDrezkaTV/UI/PagedLoader.swift Tests/Lists/main.swift -o "$build/lists"
"$build/lists"
