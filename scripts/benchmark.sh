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
build_switching() {
  swiftc -O -swift-version 6 -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/WorkerUsage.swift Benchmarks/Switching.swift -o "$scratch/switching"
}
if [[ "$*" == "--wait" || "$*" == "--wait --check" ]]; then
  swiftc -O -swift-version 6 -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/WorkerUsage.swift Benchmarks/Waiting.swift -o "$scratch/waiting"
  "$scratch/waiting" "$@"
  exit 0
fi
if [[ "${1:-}" == "--switching" ]]; then
  bundle="$PWD/dist/Autospeak.app"
  if [[ " $* " == *" --local "* ]]; then codesign --verify --deep --strict "$bundle"; fi
  build_switching
  "$scratch/switching" "$bundle" "$@"
  exit 0
fi
if [[ "$*" == "--local" || "$*" == "--local --check" || "$*" == "--local --growth" || "$*" == "--local --growth --check" ]]; then
  bundle="$PWD/dist/Autospeak.app"
  codesign --verify --deep --strict "$bundle"
  swiftc -O -swift-version 6 -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/WorkerUsage.swift Benchmarks/Local.swift -o "$scratch/local"
  "$scratch/local" "$bundle" "$@"
  exit 0
fi
if [[ "$*" == "--panel" || "$*" == "--panel-serial" || "$*" == "--panel --local" || "$*" == "--panel --local --check" ||
      "$*" == "--panel --preview" || "$*" == "--panel --preview --check" ]]; then
  swiftc -Osize -whole-module-optimization -swift-version 6 -parse-as-library \
    -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Sources/AutospeakApp/Overlay/GhostTextOverlayPanel.swift \
    Sources/AutospeakApp/Simulation/VisualSimulationHarness.swift \
    Benchmarks/Panel.swift -o "$scratch/panel"
  if [[ " $* " == *" --local "* || " $* " == *" --preview "* ]]; then
    bundle="$PWD/dist/Autospeak.app"
    codesign --verify --deep --strict "$bundle"
    "$scratch/panel" "$@" "$bundle"
  else
    "$scratch/panel" "$@"
  fi
  exit 0
fi
swiftc -O -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/Replay.swift -o "$scratch/replay"
"$scratch/replay" "$@"
if [[ " $* " == *" --check "* && " $* " != *" --mixed "* && " $* " != *" --render "* && " $* " != *" --novel "* && " $* " != *" --burst "* &&
      " $* " != *" --editor "* ]]; then
  if [[ " $* " == *" --soak "* ]]; then
    "$scratch/replay" --editor --check --soak
  else
    "$scratch/replay" --editor --check
  fi
  "$scratch/replay" --burst --check
  "$scratch/replay" --mixed --check
  "$scratch/replay" --novel --check
  "$scratch/replay" --render --check
  build_switching
  "$scratch/switching" --check
  "$scratch/switching" --changing --check
fi
