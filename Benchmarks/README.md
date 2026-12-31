# Performance checks

Run from the project root with a release toolchain. The default replay and checks use fictional messages, a deterministic backend, a simulated editor and an in-memory drawing surface. They never read a real conversation or start Codex.

For a full offline run, first build `dist/Autospeak.app` with `./scripts/bundle-app.sh` and install the on-device model in Settings. In a logged-in desktop session, run `./scripts/benchmark.sh --full-offline --soak`. It compiles each benchmark once and runs the simulated workloads, local model, chat switching, process wait and offscreen panel checks. It excludes account usage and the idle sample of a live app. Omit `--soak` for a shorter run.

To test a specific packaged helper, put `--app /path/to/Autospeak.app` first. Use a trusted copy from the same source revision as the benchmark. The script checks the signature, app identifier, version and build number, then prints the helper’s SHA-256 to stderr. Two builds from different revisions can share a version and build number.

To run individual checks, use the commands below.

~~~sh
./scripts/benchmark.sh --check
./scripts/benchmark.sh --check --soak > /tmp/autospeak-replay.jsonl
./scripts/benchmark.sh --editor --check
./scripts/benchmark.sh --history --check
./scripts/benchmark.sh --redaction --check
./scripts/benchmark.sh --panel
./scripts/benchmark.sh --panel --local --check
./scripts/benchmark.sh --panel --preview --check
./scripts/benchmark.sh --panel --preview --interval --check
./scripts/benchmark.sh --panel-serial
./scripts/benchmark.sh --idle
./scripts/benchmark.sh --wait --check
./scripts/benchmark.sh --switching --check
./scripts/benchmark.sh --switching --changing --check
./scripts/benchmark.sh --switching --rejoin --check
./scripts/benchmark.sh --switching --rejoin --local --check
./scripts/benchmark.sh --switching --local --check
./scripts/benchmark.sh --switching --changing --local --check
./scripts/benchmark.sh --local --check
./scripts/benchmark.sh --local --quality --check
./scripts/benchmark.sh --local --growth --check
./scripts/benchmark.sh --local --pressure --check
~~~

The idle check needs one running copy of Autospeak. Leave an unrelated app in front for 90 seconds. It reads macOS process counters only. The other commands build a separate executable, run it and remove it. Each output line is a JSON object. Time values are milliseconds. CPU time is summed over the row's operations. Prompt bytes count UTF-8 payloads passed to the backend. They exclude TLS, session setup, responses and other network traffic.

## Workloads

- The default replay opens an invitation, polls the same chat, types a matching prefix, clears a draft, changes direction and verifies Tab insertion. After opening, each check must reread the 8-, 24- and 512-row pages exactly once. A 56-row page with a successful revision check must avoid rereading the transcript.
- `--editor` rebuilds the focused field for every check of an unchanged 56-row conversation in Discord, Messages and Instagram. Each of 2,000 passes per editor (20,000 with `--soak`) must check the live field twice and the page revision once, keep the same Tab choice, and avoid extra message reads, captures, provider traffic and UI notifications. It verifies one final insertion. `cpuUSPerCheck` is process CPU time in microseconds per pass. The fixture measures the coordinator and privacy checks with simulated Accessibility responses. It excludes actual cross-process calls.
  Each editor also measures 2,000 edits from an empty field and 2,000 from an existing draft (20,000 each with `--soak`). Only the third of three replies matches. The draft grows by one character at a time through accented text, Japanese and emoji. The clock stops after the first reply. Matching edits must bypass the normal typing delay. `cpuUSPerEdit` includes checking the exact UTF-8 bytes of the displayed ending and Tab choice. `ms95` measures the edit and poll. The check allows at most 15 UI notifications per edit on average, less than 2 ms of CPU per edit and less than 16 MiB of memory growth. Each edit must verify focus twice and check the page once, with no new history reads, captures or requests. Outside the timed loop, the test also rejects an old Tab choice, a change of focus and a changed page.
- `--burst` types a 55-character draft before the first suggestion. The check requires one initial page read and zero requests during continuous typing.
- `--history` checks the Messages timestamp parser, then replays two 512-message chats. The first uses mostly 8 KiB ASCII messages with tabs, repeated spaces and trailing controls. The second uses 1.5 KiB messages mixing English, Spanish, Chinese, Japanese and emoji. Each chat receives six edits to the latest message without changing its ID. The second also receives six new messages as older ones leave the page.
  The mock backend records each prompt in memory. After timing each phase, the replay checks that the 500-character context contains the current target and excludes sender names, the user's posts and private values, including a login code separated from its label. Unchanged reads must keep the reply without another request or image capture. Stale Tab tokens must fail and insertion must make no model requests. Each phase reports total CPU time, iteration count, physical footprint and latency. Divide `cpuMS` by `n` to compare CPU time per action. `--soak` raises unchanged reads from 20 to 1,000 per phase. This workload rejects `--codex` and runs in its own process under `--check`.
- `--mixed` exercises 30 questions, replies and draft changes in a growing chat. `--novel` checks that an open question still reaches the backend. After generation, an unchanged verified page needs no second history read. The other fixtures require a fresh read. The mix is fixed for regression testing. It does not estimate how often an individual will get a local suggestion.
- `--render` draws flat, translucent and typing variants and reports SHA-256 pixel digests. Compare on the same Mac, display scale, fonts and OS.
- `--check` runs the engine and rendering workloads above and enforces request routing, prompt volume, capture counts, UI notifications, bounded footprint growth, latency and insertion checks. `publications` counts changes announced to the menu and views. The panel replay counts rendering attempts, image replacements and frame repairs. It supplies fresh captures with a blinking caret, then changes a sampled background row to verify that the mask redraws. `--soak` repeats the polling, typing and revisit paths 50 times as often.
- `--panel` requires a graphical Mac session. It draws the native nonactivating AppKit panel beyond the rightmost display using a simulated 50 ms read. It checks focus, placement, local completions, one capture per editor, and Tab through a mock inserter. `--panel-serial` measures the same work with panel setup deferred until the read finishes. Neither command types into a real application.
- `--redaction --check` checks 512 fictional 8 KiB messages with scattered private values, 512 ordinary messages of the same size and 64 shorter Unicode cases. Four additional sets of 32 multilingual messages use 8 KiB each. They pair ordinary text with scattered private values, with and without invisible characters. Each timed sample finds the ranges, checks for a match and redacts the text. The check compares the original UTF-16 offsets, exact output bytes and presence of a match against the fixture. It also runs under `--check`.
- `--wait --check` runs the production process runner against a silent six-second local child. The check counts interrupt wakeups while the parent waits. It fails at 20 wakeups and never launches a model.
- `--local --pressure --check` sends a simulated memory warning to the local backend while the helper is starting. Two fictional requests must return usable replies. The check observes the first helper exiting after its reply and the next one exiting after a short typing grace period. It allows six seconds for either exit, checks the process ID every 10 ms and leaves system memory pressure unchanged.
- `--panel --preview --check` uses the installed on-device model and a simulated three-second CLI. The offscreen panel must show an interactive local reply, replace it once, reject its obsolete Tab token and insert the final choice once. Run with Low Power Mode off and normal thermal conditions. The check allows 2.8 seconds for the cold launch and 1.5 seconds per warm preview, including a simulated 50 ms read. It makes no real CLI requests.
- `--panel --preview --interval --check` adds a follow-up message immediately after a simulated first response. It times the second message from its arrival in an already drawn editor. With the typing pause disabled and a two-second minimum between provider calls, the local reply must appear before the second call. The check allows 5 ms between recording a request start and entering the mock backend. It also verifies that only the final reply can be inserted after replacement.
- `--panel --local --check` uses the real on-device model and a fresh focus token on every visit. After one warmup per editor, it measures four returns including a simulated 50 ms composer read and AppKit drawing. Each layout must render a complete reply, pass a simulated Tab to the mock editor and avoid any new inference on return. Median presentation time must stay under 100 ms including the read. The test never touches the real editor.
- `--switching` warms one unanswered conversation per app, with instant replies off and preparation on. It measures 300 returns across the three chats. Each visit clears the active conversation, changes the focus token and requires a fresh structured read and composer image. Each chat must restore its own previous reply, with zero new model calls or prompt bytes. The 95th percentile must stay below 10 ms and mean combined CPU time below 2 ms per visit. Supplying `--local` uses 12 returns with the real helper. Both versions exclude live host IPC, screen capture latency, drawing and the three warmup requests.
- `--switching --changing` rotates between new posts with the same wording but different IDs, unchanged chats, and answered chats. The check expects model requests for exactly one third of visits. It runs 270 visits with a deterministic backend or 18 with `--local`.
  - Both switching tests report `quietAfterSend` for the three final answered chats. These checks are outside the timed visits.
  - For a timing failure, the JSON row names the missed limit in `failedChecks`. Compare `ms95` (elapsed time) with `cpuMSPerVisit` (combined CPU time). With `--check`, the benchmark writes the row before exiting with a failure.
- `--switching --rejoin` holds a simulated provider response open while switching away and back four times per app. Each return must show the same temporary reply after a fresh page read. The three conversations must use three provider calls and three previews in total. The default simulation uses a 3 ms preview delay. Add `--local` for the actual on-device worker. `workerRejoinCPUms` excludes generating the three initial previews. Prompt bytes count simulated calls only. All three simulated switching workloads run under `--check`.
- The same command tests two ⌥R refreshes per app with background preparation off. The `cli-refresh` row measures time to an actionable preview while the simulated provider waits. Timing excludes host app delays and drawing.
  - The replay starts with three choices and must show two different alternatives without another local call. With `--local`, the model can repeat a reply or generate more choices.
  - Both modes require three initial previews, six refreshes with a fresh field check and three final replies. Each replacement must reject prior keyboard actions. The final reply must remain available after both refreshes finish.
  - A skipped editor, timeout or error fails `--check`. The output lists skipped attempts, missing previews and finals, and the app and stage of each observation timeout.

## Model checks

For the on-device check, build the app bundle with `./scripts/bundle-app.sh` and install the optional model in Settings. Run `./scripts/benchmark.sh --local --check` to exercise the signed helper through the coordinator. It uses fictional chats with 2, 8, 24, 64, 128, 256 and 512 loaded rows in each of the three apps. It also checks an unrelated draft after a send and a partial word in each editor. The run excludes the configured typing pause, live Accessibility calls and screen capture. It performs no Codex requests.

The first request includes worker startup, checksum verification and loading the model. The warm distribution covers the remaining 20 replies. `partialWordMedianMs` times the three mid-word completions separately from the other drafts. The check requires 21 displayed replies, 21 matching cache hits, 21 silent editors after sending, six draft completions and zero calls to the network backend. The warm median must stay below 1,000 ms and p95 below 1,500 ms. The helper's peak macOS physical footprint must stay below 512 MiB to catch a duplicate heap copy of the weights. The separately reported resident size includes file-backed pages from the mapped model.

`--local --quality --check` runs 11 fictional conversations per app. It checks the first displayed reply for invented personal details, reversed requests, generic responses and guesses about unseen media. Two requests for ideas check for relevant food and pottery terms. The output contains counts and timing only. These checks use patterns and word lists, so they catch specific regressions and cannot establish whether every reply makes sense.

The `local/quality/draft` rows measure nine continuations. In each app, the writer asks for a recipe after sending a reply about train tickets, types a partial word and changes a dinner invitation response from yes to no. Timing starts at the final edit. The check requires at least six completions, including one of each kind, without duplicated drafts, broken word joins or extra spaces. Topic and direction checks use word lists. Checks also fail if a stale reply survives an edit, an answered chat shows a suggestion, a token points to the wrong field, or the benchmark attempts an insertion or network request.

The `local/quality/correction` row covers a typo in “calendar”. When the model offers “dar” after “calen”, the test types “f”, waits for a new local request and replaces the “f” with “d”. It times the correction through the next poll. All three editors must restore the exact remaining text without another request. Tab with the old choice must do nothing. Requests for the mistyped draft are counted separately from the nine continuations.

The `local/quality/interruption` row makes the message list unavailable after the first model response in each simulated editor. The list stays unavailable for another poll. No reply may appear or accept Tab. The test advances the fixture clock by six seconds and restores the same page. It times only the poll that can read the page again. All three editors must display the original choices, with one model request per editor.

Both rows report `acceptedOnce`. After timing recovery, the test presses Tab. If the suggestion is clipped, Tab must open a full preview without inserting anything. The test then selects the numbered reply. Each row simulates clipping in one editor. Repeating the acceptance key must leave exactly one edit containing the displayed text in the original field. These edits stay in memory.

`--local --growth --check` grows full local history from one to 275 prior messages, then returns to 45 messages and finally to one. Each growth row reports cumulative helper CPU time as `workerCPUms`, including startup and any earlier cancelled work. It cancels a second 275-message read after 125 ms. `cancelToCallerMs` records when the caller gets control back. `cancelToNextReplyMs` measures from cancellation through the next answer, including any remaining cleanup. `nextReplyMs` times just the next request. The same worker must answer each completed request and identify the animal in the 45-message chat after cancellation. Both return visits must use less memory than the 275-message chat and stay within 32 MiB of their respective first visits. Failures identify the step, prior-message count and a fixed reason without logging text or file paths.

For the switching tests, `cpuMS` covers the coordinator process and `workerCPUms` covers the helper over the measured visits. `totalCPUms` sums both. GPU time is separate.

For a separate Codex check, `./scripts/benchmark.sh --codex` uses the signed-in Codex default on fictional text and ends with a forced refresh. `--codex --novel` tests one unfamiliar question. These commands consume account usage. They exclude the app's automatic delay, Accessibility calls and screen capture. The deployed app uses the model selected in Settings.

## Completing a partial word

The local helper builds a vocabulary index on the first eligible partial word. This step runs after model loading. Later lookups scan the bucket for the first letter, keeping case and a leading space distinct.

On an Apple M2 with macOS 27.0, a comparison against `57c9b6b` used the same loaded LFM2.5 vocabulary and `-Osize` for both implementations. Each run alternated the order for 24 pairs after a warm-up. Median thread CPU time for building the index went from 29.36 ms to 5.36 ms. A batch of 44 lookups went from 0.68 ms to 0.19 ms. These times exclude inference and editor access.

The token and byte arrays reserved 600,544 bytes, compared with 1,535,184 bytes for the previous word arrays. These counts use array capacity times element stride. They exclude container overhead, allocator overhead and the model itself.

All 80,924 prefixes of the 43,581 eligible tokens agreed on whether a longer completion existed. For the 53,401 prefixes with a longer completion, the comparison also checked candidate IDs in order and winners under tied and increasing scores. Run `swift test --package-path LocalModel --filter WordIndexTests` for the smaller regression set, which uses synthetic tokens and needs no model weights.

## Reading Messages timestamps

`history/messages/clocks` parses a day separator and 511 fictional Messages rows, including sent attachments, commas in the text and multiple messages in the same minute. Each pass checks text, author, visibility and time against the original fixture. The timer excludes fetching the rows from Accessibility, reading pixels and generating a reply.

On an Apple M2 running macOS 27.0, the previous parser (`b7a5e61`, with its row loop extracted for replay) used 17.4–21.6 ms of CPU per page. Parsing each clock once and reusing the start of an ordinary day took 0.79–0.96 ms per page. These ranges cover four runs per build in alternating pairs, with 40 passes per run (`--history --soak --check`). Divide `cpuMS` by `n` for CPU per page. The fixture uses an ordinary day. Separate tests cover skipped and repeated times, which still use calendar lookups.

## Editing long conversations

The history replay ran four times per build in alternating pairs on an Apple M2 with 24 GiB of RAM and macOS 27.0. Both builds used the same replay and release compiler settings. The baseline (`adbeec5`) scanned the entire page for private values after every edit. The second build reused matching ranges for unchanged sections where a private value cannot cross the boundary.

| 512-message page | Full scan | Reuse unchanged sections |
| --- | ---: | ---: |
| CPU per edit, mostly ASCII | 68–87 ms | 25–38 ms |
| CPU per edit, multilingual | 95–117 ms | 32–38 ms |
| CPU per new message, multilingual | 100–124 ms | 32–41 ms |
| Peak physical footprint of the replay process | 30.2–35.7 MiB | 22.7–23.1 MiB |

Each CPU range covers the four run averages, with six actions per run. The first read and unchanged checks showed no consistent speedup. The replay simulates editor reads and model responses, so these figures measure the work done inside Autospeak.

## Comparison with 0.6.0

These are release builds on an Apple M2 Mac with 24 GiB of RAM and macOS 27.0. The same benchmark source ran against each version of the coordinator and its bundled helper. The build that ran first alternated between pairs. The fixtures use fictional messages and simulated editor reads. They exclude live Accessibility and network latency.

| Operation | 0.6.0 | 0.7.0 |
| --- | ---: | ---: |
| Follow-up preview in Discord, starting the local model | 2,478 ms | 765 ms |
| Follow-up preview in Messages, model warm | 2,442 ms | 395 ms |
| Follow-up preview in Instagram, model warm | 2,412 ms | 343 ms |
| CPU per unchanged Discord check | 190.8 µs | 53.5 µs |
| CPU per unchanged Messages check | 82.6 µs | 51.1 µs |
| CPU per unchanged Instagram check | 168.9 µs | 52.0 µs |
| Warm local generation, median | 331 ms | 315 ms |
| Warm local generation, p95 | 432 ms | 408 ms |
| Matching local cache hit | 0.10 ms | 0.10 ms |

Preview and model figures are medians of four run summaries per build. Discord ran first in the preview test, so its result includes helper startup. The new build displayed all 12 follow-up previews before starting the queued provider call. The shortest observed gap between calls was 2,007 ms. The final simulated replies still took about 5.2 seconds, including the minimum interval and the simulated three-second response.

CPU figures are medians of eight runs per build, each with 2,000 checks per editor. Each check rebuilt the editor snapshot, verified simulated focus twice and checked a page revision. Both versions made zero additional provider requests and captured zero additional images.

In every local model run, each version produced 21 replies, 21 cache hits and six draft completions. All 21 editors stayed quiet after sending. Its median helper CPU time was 854 ms in 0.6.0 and 880 ms in 0.7.0. Peak physical footprint was 87.4 and 88.9 MB respectively. Resident memory including mapped weights was about 870 MB in both. Small differences vary with system load. The tests issued no network requests and do not measure provider bandwidth.

The Apple silicon app grew from 17.64 to 17.97 MB, excluding the optional model. Packaging the same universal build with the previous compression produced a 15.28 MB disk image. The LZMA image was 9.74 MB. Both contained identical app files and symbolic links.

## Comparison with 0.4.3

The switching workload models a pattern seen in app diagnostics. Focus can change several times while a single reply is being generated. Visits cover unchanged conversations, new turns that repeat earlier wording and conversations already answered. All chat data in the replay is fictional.

Measured on an Apple M2 Mac with 24 GiB RAM and macOS 27.0. Four pairs of release builds alternated order. Each value is the median of the four run summaries. The full-history test used two pairs. Each model run used the same optional 731 MB LiquidAI weights, with all three candidates enabled. The paid service was never contacted for this comparison.

| Operation | 0.4.3 | 0.5.0 |
| --- | ---: | ---: |
| Unchanged return, local engine median | 374.46 ms | 0.228 ms |
| Unchanged return, local engine p95 | 476.29 ms | 0.397 ms |
| CPU for 12 returns, engine and helper | 294.58 ms | 3.11 ms |
| Discord layout, return through native drawing | 395 ms | 55 ms |
| Messages layout, return through native drawing | 477 ms | 56 ms |
| Instagram layout, return through native drawing | 478 ms | 55 ms |
| 300 unchanged visits, mock requests | 300 | 0 |
| 300 unchanged visits, UTF-8 prompt bytes | 545,400 | 0 |
| 270 mixed visits, mock requests | 180 | 90 |
| 270 mixed visits, UTF-8 prompt bytes | 327,240 | 163,620 |
| 18 mixed visits, helper calls | 12 | 6 |
| 18 mixed visits, engine and helper CPU | 255.60 ms | 153.39 ms |
| 16,000 unchanged checks, UI change notifications | 32,000 | 0 |
| 5,000 typing updates, UI change notifications | 90,000 | 80,000 |
| First read of 512 rows, instant reply | 3.10 ms | 1.81 ms |
| New local replies, warm median | 530 ms | 497 ms |
| New local replies, warm p95 | 664 ms | 635 ms |
| Local draft completions, median | 395 ms | 373 ms |
| New local reply, cold start through first answer | 923 ms | 977 ms |
| Local helper CPU, 27 fresh generations including startup | 1,267 ms | 1,303 ms |
| Helper peak physical footprint, ordinary workload | 109.1 MB | 88.8 MB |
| Helper resident size, including mapped pages | 845.7 MB | 848.8 MB |
| Helper physical footprint after 275 rows then one | 180.9 MB | 82.7 MB |
| Signed app disk usage, excluding optional weights | 16,804 KiB | 15,880 KiB |

The local engine times include a fresh in-memory transcript and composer check. The native layout numbers also include a simulated 50 ms read and offscreen AppKit presentation. These fixtures exclude live host IPC. Prompt bytes describe the input that the mock backend would have sent. Actual network traffic and latency for new Codex replies were not measured. Each return still required a fresh read and each layout accepted exactly one Tab in the mock editor.

Cold replies and CPU for fresh generations varied with load and sampling. In eight extra pairs both helpers took about 541 ms from launch through checksum verification and the ready signal, before receiving a request. The memory reduction comes from sizing the helper for short messages and releasing a large context when returning to a short chat. The full context remains available for long histories. Rebuilding the smaller buffer has a cost. That first short reply after 275 rows took 596 ms, up from 539 ms.

Two 90-second samples of the installed app outside chat measured 81.08 and 0.00 ms CPU before, then 1.22 and 0.26 ms after. Interrupt wakeups were 34 and 0 before, then 5 and 2. All four samples wrote zero bytes. Physical footprint was 15.5 MB before and 11.8 MB after. With a silent six-second child, the median interrupt count over three trials dropped from 30 to 1. Idle scheduling varies, so the regression check targets avoidable periodic wakeups during a request.

To compare versions, build each release with `-Xswiftc -Osize` and link the same drivers against each version of AutospeakCore and its matching signed helper. For `f1e4a85`, omit the new `prepareRecentReplies` assignment and substitute `c.clearMemory()` for `c.leaveForAnotherApp()` in the switching and panel drivers. That reproduces the old app’s behavior on a switch. Apply the new acceptance limits to 0.5.0 only.

## Replaying 0.2.0

Run this block in Bash from the current checkout. It builds the original engine in a temporary directory with the replay used for the 0.3.0 comparison. The older engine predates the new regression checks.

~~~bash
(
  set -euo pipefail
  baseline="$(mktemp -d)"
  trap 'rm -rf "$baseline"' EXIT
  git archive fb70291 Package.swift Sources Tests | tar -x -C "$baseline"
  git show cdfaeaa:Benchmarks/Replay.swift > "$baseline/Replay.swift"
  swift build --package-path "$baseline" --jobs 3 -c release --target AutospeakCore >&2
  bin=$(swift build --package-path "$baseline" -c release --show-bin-path)
  swiftc -O -parse-as-library -I "$bin/Modules" "$bin"/AutospeakCore.build/*.swift.o \
    "$baseline/Replay.swift" -o "$baseline/replay"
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
