#!/bin/zsh
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
out="/tmp/sopro-write-flow-tests"
swiftc -parse-as-library -o "$out" \
  -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
  -framework AppKit -framework ApplicationServices -framework Carbon -framework AVFoundation -framework CoreML \
  "$root/Sopro/AudioCapture.swift" \
  "$root/Sopro/TranscriptCleaner.swift" \
  "$root/Sopro/DictionaryCorrector.swift" \
  "$root/Sopro/SpeechSegmenter.swift" \
  "$root/Sopro/VoiceActivity.swift" \
  "$root/Sopro/SileroVAD.swift" \
  "$root/Sopro/Snippets.swift" \
  "$root/Sopro/DictationHistory.swift" \
  "$root/Sopro/EditMonitor.swift" \
  "$root/Sopro/TextInserter.swift" \
  "$root/SoproTests/WriteFlowTests.swift"
say -v Luciana -o /tmp/sopro-vad-speech.wav --data-format=LEF32@16000 "Olá, vamos marcar a reunião para quinta-feira às três horas."
SOPRO_SILERO_MODEL="$root/Sopro/Resources/SileroVAD.mlmodelc" SOPRO_SPEECH_WAV=/tmp/sopro-vad-speech.wav "$out"
