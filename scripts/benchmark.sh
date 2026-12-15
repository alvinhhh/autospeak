#!/usr/bin/env bash
# Replay fictional conversations. Only --codex enables real account usage.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$*" == "--idle" ]]; then
  exec swift Benchmarks/Idle.swift "$(pgrep -x AutospeakApp || true)"
fi
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
swift build -c release --jobs 3 --target AutospeakCore -Xswiftc -Osize >&2
bin=$(swift build -c release --show-bin-path)
swiftc -O -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/Replay.swift -o "$scratch/replay"
"$scratch/replay" "$@"
if [[ " $* " == *" --check "* && " $* " != *" --mixed "* && " $* " != *" --render "* && " $* " != *" --novel "* && " $* " != *" --burst "* ]]; then
  "$scratch/replay" --burst --check
  "$scratch/replay" --mixed --check
  "$scratch/replay" --novel --check
  "$scratch/replay" --render --check
fi
