#!/bin/zsh
# Turn a recorded dictation into an end-to-end test case.
# Usage: scripts/add-e2e-case.sh <case-name> "<what was actually said>" [trace-stem|latest]
# Traces live in ~/Library/Application Support/Sopro/traces (the last 30 dictations).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
traces="$HOME/Library/Application Support/Sopro/traces"
name="$1"; expected="$2"; stem="${3:-latest}"
if [[ "$stem" == latest ]]; then
  stem="$(basename "$(ls -t "$traces"/*.wav | head -1)" .wav)"
fi
cp "$traces/$stem.wav" "$root/SoproTests/E2E/cases/$name.wav"
python3 -I - "$root/SoproTests/E2E/cases.json" "$name" "$expected" "$traces/$stem.json" <<'PY'
import json, sys
path, name, expected, trace = sys.argv[1:]
cases = json.load(open(path))
if any(c["name"] == name for c in cases):
    sys.exit(f"case {name} already exists")
langs = json.load(open(trace)).get("languages", ["english", "portuguese"])
cases.append({
    "name": name,
    "source": f"real dictation, trace {trace.rsplit('/', 1)[-1][:-5]}",
    "languages": langs,
    "expected": expected,
    "mustContain": [],
    "maxWER": 0.1,
})
json.dump(cases, open(path, "w"), ensure_ascii=False, indent=2)
print(f"added {name} ({len(cases)} cases); add mustContain phrases for the words that must never be lost")
PY
