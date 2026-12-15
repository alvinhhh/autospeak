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
if [[ "$*" == "--local" || "$*" == "--local --check" ]]; then
  bundle="$PWD/dist/Autospeak.app"
  codesign --verify --deep --strict "$bundle"
  swiftc -O -swift-version 6 -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/Local.swift -o "$scratch/local"
  "$scratch/local" "$bundle" "$@"
  exit 0
fi
if [[ "$*" == "--panel" || "$*" == "--panel-serial" ]]; then
  swiftc -Osize -whole-module-optimization -swift-version 6 -parse-as-library \
    -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Sources/AutospeakApp/Overlay/GhostTextOverlayPanel.swift \
    Sources/AutospeakApp/Simulation/VisualSimulationHarness.swift \
    Benchmarks/Panel.swift -o "$scratch/panel"
  "$scratch/panel" "$@"
  exit 0
fi
swiftc -O -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/Replay.swift -o "$scratch/replay"
"$scratch/replay" "$@"
if [[ " $* " == *" --check "* && " $* " != *" --mixed "* && " $* " != *" --render "* && " $* " != *" --novel "* && " $* " != *" --burst "* ]]; then
  "$scratch/replay" --burst --check
  "$scratch/replay" --mixed --check
  "$scratch/replay" --novel --check
  "$scratch/replay" --render --check
fi
