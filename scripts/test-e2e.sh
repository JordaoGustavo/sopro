#!/bin/zsh
# End-to-end transcription tests on recorded audio. Needs the Whisper model that the
# app downloads on first run. Usage: scripts/test-e2e.sh [case-name-filter]
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
pkg="$root/build/e2e"
mkdir -p "$pkg/Sources/RunE2E"
find "$pkg/Sources/RunE2E" -name "*.swift" -delete
for f in AudioCapture TranscriptCleaner DictionaryCorrector SpeechSegmenter VoiceActivity SileroVAD \
         WhisperService Theme DictationTrace DictationHistory; do
  ln -s "$root/Sopro/$f.swift" "$pkg/Sources/RunE2E/$f.swift"
done
for f in RunE2E E2EStubs; do
  ln -s "$root/SoproTests/E2E/$f.swift" "$pkg/Sources/RunE2E/$f.swift"
done
cat > "$pkg/Package.swift" <<PKG
// swift-tools-version:5.9
import PackageDescription
let package = Package(
  name: "RunE2E",
  platforms: [.macOS("26.0")],
  dependencies: [.package(path: "$root/build/SourcePackages/checkouts/argmax-oss-swift")],
  targets: [.executableTarget(
    name: "RunE2E",
    dependencies: [.product(name: "WhisperKit", package: "argmax-oss-swift")],
    swiftSettings: [.unsafeFlags(["-parse-as-library"])]
  )]
)
PKG
(cd "$pkg" && swift build -c release 2>&1 | grep -E "error:|Compiling|Build complete" | grep -v Compiling || true)
"$pkg/.build/release/RunE2E" "$root" "$@"
