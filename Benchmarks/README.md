# Performance checks

Run from the project root with a release toolchain. The default replay and checks use fictional messages, a deterministic backend, a simulated editor and an in-memory drawing surface. They never read a real conversation or start Codex.

~~~sh
./scripts/benchmark.sh --check
./scripts/benchmark.sh --check --soak > /tmp/autospeak-replay.jsonl
./scripts/benchmark.sh --panel
./scripts/benchmark.sh --panel-serial
./scripts/benchmark.sh --idle
~~~

The idle check needs one running copy of Autospeak. Leave an unrelated app in front for 90 seconds. It reads macOS process counters only. The other commands build a separate executable, run it and remove it. Each output line is a JSON object. Time values are milliseconds. CPU time is summed over the row's operations. Prompt bytes count UTF-8 payloads passed to the backend. They exclude TLS, session setup, responses and other network traffic.

## Workloads

- The default replay opens an invitation, polls the same chat, types a matching prefix, clears a draft, changes direction and verifies Tab insertion. It exercises 8, 24 and 512 rows plus a 56-row page with a successful revision check.
- `--burst` types a 55-character draft before the first suggestion. The check requires one initial page read and zero requests during continuous typing.
- `--mixed` exercises 30 questions, replies and draft changes in a growing chat. `--novel` checks that an open question still reaches the backend. After generation, an unchanged verified page needs no second history read. The other fixtures require a fresh read. The mix is fixed for regression testing. It does not estimate how often an individual will get a local suggestion.
- `--render` draws flat, translucent and typing variants and reports SHA-256 pixel digests. Compare on the same Mac, display scale, fonts and OS.
- `--check` runs the engine and rendering workloads above and enforces request routing, prompt volume, capture counts, UI notifications, bounded footprint growth, latency and insertion checks. `publications` counts changes announced to the menu and views. The panel replay separately counts actual image replacements. `--soak` repeats the polling, typing and revisit paths 50 times as often.
- `--panel` requires a graphical Mac session. It draws the native nonactivating AppKit panel beyond the rightmost display using a simulated 50 ms read. It checks focus, placement, local completions, one capture per editor, and Tab through a mock inserter. `--panel-serial` measures the same work with panel setup deferred until the read finishes. Neither command types into a real application.

**Optional model test** — `./scripts/benchmark.sh --codex` uses the signed-in Codex default on fictional text and ends with a forced refresh. `--codex --novel` tests one unfamiliar question. These commands consume account usage. They exclude the app's automatic delay, Accessibility calls and screen capture. The deployed app uses the model selected in Settings.

## Replaying 0.2.0

Run this block in Bash from the current checkout. It builds an archive of the original engine in a temporary directory and uses the current replay file. Keep the release flags from each app version. The older engine predates the new regression checks, so use the ordinary measurements for this comparison.

~~~bash
(
  set -euo pipefail
  baseline="$(mktemp -d)"
  trap 'rm -rf "$baseline"' EXIT
  git archive fb70291 Package.swift Sources Tests | tar -x -C "$baseline"
  swift build --package-path "$baseline" --jobs 3 -c release --target AutospeakCore >&2
  bin=$(swift build --package-path "$baseline" -c release --show-bin-path)
  swiftc -O -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    Benchmarks/Replay.swift -o "$baseline/replay"
  for mode in --burst --mixed --render --novel; do "$baseline/replay" "$mode"; done
  "$baseline/replay"
)
~~~

## Comparison with 0.2.0

Measured on an Apple M2 Mac with 24 GB RAM. Each column shows the median of seven runs alternating the original release engine at `fb70291` and the 0.3.0 release engine on the same replay. Both versions use the same fictional inputs and character budget. The mock backend returns immediately. Values below are per-operation medians within each run.

| Engine operation | 0.2.0 | 0.3.0 |
| --- | ---: | ---: |
| Continuous typing, 512 rows | 10.01 ms | 0.075 ms |
| Checking unchanged text, 512 rows | 7.30 ms | 0.143 ms |
| Following a matching prefix, 512 rows | 8.81 ms | 0.225 ms |
| Changing direction, 512 rows | 25.58 ms | 0.222 ms |
| Checking a verified page, 56 rows | 0.031 ms | 0.022 ms |
| Mixed replay | 2.15 ms | 0.589 ms |
| Drawing on a translucent field | 0.730 ms | 0.382 ms |

The mix used 30 versus 15 model calls and 74,024 versus 33,812 prompt bytes. The continuous draft required 55 versus one history read. Median peak physical footprint of the default replay process fell from 6.31 to 5.28 MB. All three pixel digests matched. A separate 48,666-operation check passed with the longer replay.

In seven paired offscreen trials, the first panel took a median 70.9 ms with serial setup and 58.6 ms with setup during the simulated read. The latter group's median edit times ranged from 0.54 to 0.85 ms across the three layouts. Only the first layout pays the full AppKit initialization cost. These timings exclude real host IPC and screen refresh.

In two original model runs the invitation took 4.93–5.48 seconds. A local result for the same invitation took about 5 ms in the candidate. One unfamiliar question took 4.79 seconds and a forced model refresh took 5.90 seconds. These are small samples. Visible latency also depends on the host editor, window capture and account service.

The signed app occupied 2,240 versus 1,352 KiB on disk. With other apps in front, the old process consumed 167–180 ms of CPU and 742–744 interrupt wakeups per 90 seconds. The final installed build used 0.31–1.67 ms and 2–7 wakeups. Both recorded zero idle disk writes. At the end of the later idle samples, physical footprint was 28.9 versus 11.7 MB and resident size was 25.5 versus 37.2 MB. The original process had been running longer. These measures depend on memory pressure and process age. They do not establish an across-the-board reduction in RAM or network bandwidth.
