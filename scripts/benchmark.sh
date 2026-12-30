#!/usr/bin/env bash
# Replay fictional conversations. Only --codex enables real account usage.
set -euo pipefail
bundle=
if [[ "${1:-}" == --app ]]; then
  if [[ $# -lt 3 || -z "$2" ]]; then
    printf 'Usage: %s --app /path/to/Autospeak.app <on-device benchmark>\n' "$0" >&2
    exit 2
  fi
  bundle="$2"
  [[ "$bundle" == /* ]] || bundle="$PWD/$bundle"
  shift 2
fi
cd "$(dirname "$0")/.."
if [[ " $* " == *" --redaction "* ]]; then
  case "$*" in
    "--redaction"|"--redaction --check") ;;
    *) printf 'Usage: %s --redaction [--check]\n' "$0" >&2; exit 2 ;;
  esac
fi
if [[ " $* " == *" --rejoin "* ]]; then
  case "$*" in
    "--switching --rejoin"|"--switching --rejoin --check"|"--switching --rejoin --local"|"--switching --rejoin --local --check") ;;
    *) printf 'Usage: %s --switching --rejoin [--local] [--check]\n' "$0" >&2; exit 2 ;;
  esac
fi
if [[ " $* " == *" --pressure "* && "$*" != "--local --pressure" && "$*" != "--local --pressure --check" ]]; then
  printf 'Usage: %s --local --pressure [--check]\n' "$0" >&2; exit 2
fi
if [[ " $* " == *" --quality "* ]]; then
  case "$*" in
    "--local --quality"|"--local --quality --check") ;;
    *) printf 'Usage: %s --local --quality [--check]\n' "$0" >&2; exit 2 ;;
  esac
fi
if [[ " $* " == *" --history "* ]]; then
  for arg in "$@"; do
    case "$arg" in
      --history|--check|--soak) ;;
      --codex) printf '%s\n' '--history supports offline replay only' >&2; exit 2 ;;
      *) printf 'Usage: %s --history [--check] [--soak]\n' "$0" >&2; exit 2 ;;
    esac
  done
fi
full=false
if [[ " $* " == *" --full-offline "* ]]; then
  case "$*" in
    "--full-offline") set -- --check ;;
    "--full-offline --soak") set -- --check --soak ;;
    *) printf 'Usage: %s --full-offline [--soak]\n' "$0" >&2; exit 2 ;;
  esac
  full=true
fi

if [[ "$full" == true || " $* " == *" --local "* || " $* " == *" --preview "* ]]; then
  source scripts/packaging/common.sh
  bundle="${bundle:-$dist/Autospeak.app}"
  verify_benchmark_app "$bundle"
  if [[ "$full" == true ]]; then "$bundle/Contents/MacOS/AutospeakInference" --check-runtime >&2; fi
elif [[ -n "$bundle" ]]; then
  printf '%s\n' '--app requires --full-offline, --local or --preview.' >&2
  exit 2
elif [[ "$*" == "--idle" ]]; then
  exec swift Benchmarks/Idle.swift "$(pgrep -x AutospeakApp || true)"
fi

scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
swift build -c release --jobs 3 --target AutospeakCore -Xswiftc -Osize >&2
bin=$(swift build -c release --show-bin-path)
core=(-parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o)
build_worker_test() {
  swiftc -O -swift-version 6 "${core[@]}" Benchmarks/WorkerUsage.swift "Benchmarks/$1.swift" -o "$scratch/$1"
}
build_panel() {
  swiftc -Osize -whole-module-optimization -swift-version 6 "${core[@]}" \
    Sources/AutospeakApp/Overlay/GhostTextOverlayPanel.swift \
    Sources/AutospeakApp/Simulation/VisualSimulationHarness.swift \
    Benchmarks/Panel.swift -o "$scratch/panel"
}
if [[ "${1:-}" == "--redaction" ]]; then
  shift
  build_worker_test Redaction
  "$scratch/Redaction" "$@"
  exit 0
fi
if [[ "$*" == "--wait" || "$*" == "--wait --check" ]]; then
  build_worker_test Waiting
  "$scratch/Waiting" "$@"
  exit 0
fi
if [[ "${1:-}" == "--switching" ]]; then
  build_worker_test Switching
  "$scratch/Switching" "$bundle" "$@"
  exit 0
fi
if [[ "$*" == "--local --pressure" || "$*" == "--local --pressure --check" ]]; then
  build_worker_test Pressure
  "$scratch/Pressure" "$bundle"
  exit 0
fi
if [[ "$*" == "--local" || "$*" == "--local --check" || "$*" == "--local --growth" || "$*" == "--local --growth --check" ||
      "$*" == "--local --quality" || "$*" == "--local --quality --check" ]]; then
  build_worker_test Local
  "$scratch/Local" "$bundle" "$@"
  exit 0
fi
if [[ "$*" == "--panel" || "$*" == "--panel-serial" || "$*" == "--panel --local" || "$*" == "--panel --local --check" ||
      "$*" == "--panel --preview --interval" || "$*" == "--panel --preview --interval --check" ||
      "$*" == "--panel --preview" || "$*" == "--panel --preview --check" ]]; then
  build_panel
  if [[ " $* " == *" --local "* || " $* " == *" --preview "* ]]; then
    "$scratch/panel" "$@" "$bundle"
  else
    "$scratch/panel" "$@"
  fi
  exit 0
fi
swiftc -O "${core[@]}" Sources/AutospeakApp/System/MessageTimestamps.swift Benchmarks/Replay.swift -o "$scratch/replay"
"$scratch/replay" "$@"
if [[ " $* " == *" --check "* && " $* " != *" --mixed "* && " $* " != *" --render "* && " $* " != *" --novel "* && " $* " != *" --burst "* &&
      " $* " != *" --editor "* && " $* " != *" --history "* ]]; then
  if [[ " $* " == *" --soak "* ]]; then
    "$scratch/replay" --editor --check --soak
    "$scratch/replay" --history --check --soak
  else
    "$scratch/replay" --editor --check
    "$scratch/replay" --history --check
  fi
  "$scratch/replay" --burst --check
  "$scratch/replay" --mixed --check
  "$scratch/replay" --novel --check
  "$scratch/replay" --render --check
  build_worker_test Switching
  "$scratch/Switching" --check
  "$scratch/Switching" --changing --check
  "$scratch/Switching" --rejoin --check
  build_worker_test Redaction
  "$scratch/Redaction" --check
fi

if [[ "$full" == true ]]; then
  build_worker_test Waiting
  build_worker_test Local
  build_panel
  "$scratch/Waiting" --check
  # Record the first model load, including any one-time Metal compilation,
  # before measuring how previews race a three-second provider.
  "$scratch/Local" "$bundle" --local --check
  "$scratch/panel" --panel
  "$scratch/panel" --panel-serial
  "$scratch/panel" --panel --preview --check "$bundle"
  "$scratch/panel" --panel --preview --interval --check "$bundle"
  "$scratch/panel" --panel --local --check "$bundle"
  "$scratch/Switching" "$bundle" --local --check
  "$scratch/Switching" "$bundle" --changing --local --check
  "$scratch/Switching" "$bundle" --rejoin --local --check
  "$scratch/Local" "$bundle" --local --growth --check
  build_worker_test Pressure
  "$scratch/Pressure" "$bundle"
  "$scratch/Local" "$bundle" --local --quality --check
fi
