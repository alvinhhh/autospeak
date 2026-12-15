# Performance checks

Run from the project root with a release toolchain. The default replay and checks use fictional messages, a deterministic backend, a simulated editor and an in-memory drawing surface. They never read a real conversation or start Codex.

~~~sh
./scripts/benchmark.sh --check
./scripts/benchmark.sh --check --soak > /tmp/autospeak-replay.jsonl
./scripts/benchmark.sh --idle
~~~

The idle check needs one running copy of Autospeak. Leave an unrelated app in front for 90 seconds. It reads macOS process counters only. The other commands build a separate executable, run it and remove it. Each output line is a JSON object. Time values are milliseconds. CPU time is summed over the row's operations. Prompt bytes count UTF-8 payloads passed to the backend. They exclude TLS, session setup, responses and other network traffic.

## Workloads

- The default replay opens an invitation, polls the same chat, types a matching prefix, clears a draft, changes direction and verifies Tab insertion. It exercises 8, 24 and 512 rows plus a 56-row page with a successful revision check.
- `--burst` types a 55-character draft before the first suggestion. The check requires one initial page read and zero requests during continuous typing.
- `--mixed` exercises 30 questions, replies and draft changes in a growing chat. `--novel` checks that an open question still reaches the backend. The mix is fixed for regression testing. It does not estimate how often an individual will get a local suggestion.
- `--render` draws flat, translucent and typing variants and reports SHA-256 pixel digests. Compare on the same Mac, display scale, fonts and OS.
- `--check` runs all the above and enforces request routing, prompt volume, capture counts, bounded footprint growth, latency and insertion checks. `--soak` repeats the polling, typing and revisit paths 50 times as often.

**Optional model test** — `./scripts/benchmark.sh --codex` uses the signed-in Codex default on fictional text and ends with a forced refresh. `--codex --novel` tests one unfamiliar question. These commands consume account usage. They exclude the app's automatic delay, Accessibility calls and screen capture. The deployed app uses the model selected in Settings.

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

In two original model runs the invitation took 4.93–5.48 seconds. A local result for the same invitation took about 5 ms in the candidate. One unfamiliar question took 4.79 seconds and a forced model refresh took 5.90 seconds. These are small samples. Visible latency also depends on the host editor, window capture and account service.

The signed app occupied 2,240 versus 1,352 KiB on disk. With other apps in front, the old process consumed 167–180 ms of CPU and 742–744 interrupt wakeups per 90 seconds. The updated app used 0.35–1.77 ms and 2–8 wakeups. Both recorded zero idle disk writes. At the end of the later idle samples, physical footprint was 28.9 versus 12.0 MB and resident size was 25.5 versus 27.5 MB. The original process had been running longer. These measures depend on memory pressure and process age. They do not establish an across-the-board reduction in RAM or network bandwidth.
