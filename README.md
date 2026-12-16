<img src="assets/icon.svg" width="64" height="64" alt="">

# Autospeak

Autospeak is a macOS menu bar app for inline reply suggestions in Discord, Messages and Instagram Direct in a browser. Open a conversation and focus the textbox. Suggestions appear in place of the placeholder. Start typing to change direction, or press Tab to accept. Autospeak never presses Send.

An outlined **⇥ Tab** appears after a complete suggestion when the textbox has keyboard focus and shortcuts are available. In a narrow textbox the label shrinks to **⇥** or disappears to leave room for the reply. Clicks go through to the editor.

To include the suggestion in a screenshot, press Command–Shift–4 and drag around the textbox. Capturing a single app window can omit the separate overlay. Autospeak leaves the screenshot shortcuts alone. A change of chat, focus or draft still invalidates the old suggestion.

| Shortcut | Action |
| --- | --- |
| Tab | Insert the visible suggestion. If it is cut off, preview it in More Details. |
| Option–Tab | Cycle through suggestions. |
| Escape | Dismiss the suggestion for the current text. |
| Option–R | Request a fresh suggestion. On-device refresh puts new alternatives first when available. |
| Option–D | Open or close More Details to see alternatives, explain a term or steer a reply. |
| 1–5 | With More Details open and the chat textbox focused, insert the corresponding reply. |

In Discord and Instagram Direct, click a reply in More Details to preview it in the textbox. Press Tab to insert it. For a reply too long to fit, use its number after reading the full text in More Details. In Messages, clicking inserts the reply directly.

## Settings

Open the text bubble in the menu bar and choose **Settings**.

- **Inline replies** in Suggestions selects Codex or **On this Mac**. On an Apple silicon Mac, download the optional 731 MB model in Settings first. After installation, **On-Device Replies** in the menu bar also switches between them. The selected Codex model stays saved.
- **Local context** defaults to recent and relevant messages from the selected history. It keeps the latest incoming post separate and selects up to six earlier messages for context. **Full selected history** uses the available interval up to the app limits and the model’s 32,768-token window. The newest text takes priority when space runs out. Very long histories can take over a minute.
- **Use Codex for ⌥R** lets you ask Codex for a fresh reply while automatic replies and draft completions stay on the Mac. With **On this Mac** selected and the switch off, Option–R returns to the textbox and refreshes locally even when the Details panel is open. Opening **More Details** with Option–D, choosing **Refresh via Codex** or asking a follow-up uses Codex. Previewing a truncated reply with Tab makes no request.
- **Codex model** lists models from the local Codex model cache. Select Codex default, choose a listed model or apply a custom model ID. Account and model availability depend on the signed-in Codex installation.
- **Codex inline speed** is saved separately for each Codex model. Standard is the default. Fast and Ultrafast can use more of your plan allowance. Ultrafast appears only for models that advertise it. More Details and follow-up questions use Standard. Autospeak checks the completed Codex reply and the current chat before displaying it, while the CLI finishes shutting down.
- **Instant suggestions** is on by default. Common greetings, thanks, invitations and familiar endings can appear without running a model. For a Discord GIF in an English conversation, Autospeak can suggest asking where it came from. Other messages and custom styles use the selected model. The counters distinguish instant or cached results, on-device inference and Codex requests.
- **Match my messages** uses up to 40 recent outgoing messages within the active chat’s time and character limits. It adjusts phrasing, capitalization, length, punctuation and abbreviations. A repeated emoji can follow the same expression. Local completions use a restricted vocabulary for repeated endings. The model gets a short style summary. Recognized outgoing messages stay out of the reply transcript even when this setting is off.
- **Continue While Typing** is off by default. Turn it on in Settings or the menu bar to complete a single-line draft at the end of the text. After a pause, the model can receive the draft and the active chat. Matching prefixes and common phrases can complete locally, even partway through a new sentence. Tab adds only the ending. Moving the caret into the text or selecting text suspends completion.
- **Suggest automatically** controls background requests. For on-device inference, the empty textbox pause defaults to zero and the typing pause to 0.15 seconds. Codex keeps its own typing pause and minimum request interval. With Instant suggestions on, Codex waits 0.15 seconds by default on a directly identified empty textbox. More Details and manual refresh can bypass the automatic interval. Request counts include cancelled and failed attempts.
- **Prepare Recent Replies** in the menu bar or **Prepare recent replies** in Suggestions lets an automatic reply finish when you switch away. The on-device model can also start a delayed reply from messages already read in that chat. No new Codex request starts in the background. The setting is off by default. The **Prepared replies reused** counter shows how often you return to a prepared reply or resume a request.
- **History** defaults to 24 hours and 16,000 characters. Choose Visible only or a window from one minute to seven days, change the character budget, and set how often to check for changes. Newest messages take priority. The menu shows how much context was available.
- **Apps & Privacy** controls supported applications, additional browser hosts and excluded title or URL keywords. Use **Pause** to stop reading chat context and clear the active session.
- Under **Apps & Privacy → Discord**, add server nicknames in **Other display names** if they differ from the name near User Settings. Autospeak uses exact display names. Two people with the same name can be mistaken for each other. Instagram uses message alignment when available. Messages uses outgoing bubble labels. Screen text and unassigned senders are excluded from the local style profile.
- **System** shows permissions, Codex login status, the executable path and the optional Open at login setting.

## What Autospeak can read

In Discord, Messages and Instagram Direct, replies target the most recent identified incoming post in the selected history. After you send, the empty textbox stays quiet until someone else posts. You can still use Option–R or More Details, or start a draft with Continue While Typing on. Earlier incoming messages provide context. A GIF or image in Discord can appear as a media label when no caption is available. With no identified incoming message, Autospeak waits for one or completes a draft you start.

Autospeak looks for the active conversation and can use up to 512 loaded message rows, including eligible rows outside the visible area. It does not open other chats, scroll the page, query private app databases or fetch unloaded history. An app can expose fewer messages than the requested interval. Images, reactions and unsupported message formats may have no usable text.

Messages uses the transcript beside the editor. Discord uses the current channel and [message ID timestamps](https://docs.discord.com/developers/reference#snowflakes). Instagram uses message groups and the time labels the page exposes. Group times and clock-only labels are estimates. Visible messages without usable times can be counted from when first seen. Turn off **Include visible messages without timestamps** for a stricter cutoff. This also excludes untimed text from on-device text recognition.

The active app window can be captured locally for textbox appearance and text recognition. Additional browser hosts can use screen text without verified senders. Automatic requests use text. With **Visible only** history, More Details can optionally include an image. Autospeak copies pixels from identified incoming message areas, blanks the rest and checks the result for sensitive text. It omits the image if the list is incomplete, the layout changes during capture or no eligible areas are available. Sender detection, text recognition, pattern-based redaction and private-window detection have limits. Exclude sensitive chats or pause the app before opening them.

Autospeak keeps the active history and style profile in memory. It can reuse up to eight responses for an exact chat and transcript match, for up to five minutes. Draft endings are limited to the same field for 30 seconds. Switching apps clears the active history, draft, style profile and screen images. Tab checks the target and conversation again before inserting.

With **Prepare Recent Replies** enabled, Autospeak keeps inline replies and message fingerprints for up to eight recently used, unanswered chats. Entries expire after five minutes or sooner if the selected history expires. Revisiting a chat does not extend that deadline. A single in-flight request can keep its input until it finishes or is cancelled. Autospeak never opens another conversation or reads inactive windows to prepare a reply.

When you return, Autospeak verifies the editor and reads the conversation again before showing a suggestion. A new message, even one that repeats the last question, gets a fresh evaluation. Sent replies suppress repeat suggestions. Autospeak can complete an exact prefix you already typed when **Continue While Typing** is on. Unverified screen text, drafts and screenshots are excluded from preparation. **Clear Memory**, **Pause**, settings changes and sleep clear prepared replies. Memory pressure releases inactive replies and the idle local model.

On-device inference uses [LiquidAI LFM2.5 1.2B Instruct](https://huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct-GGUF) with a bundled llama.cpp helper. The model file lives in `~/Library/Application Support/Autospeak/Models`. Autospeak verifies its SHA-256 digest, sends requests to the helper over private pipes and clears its conversation state after each request. The helper exits after 90 seconds of inactivity. The first response after a cold start can take longer. A failed on-device request never switches to Codex automatically. Review suggestions before accepting them. Small models can misread the conversation or guess facts.

Codex requests use the signed-in Codex CLI. Request files are temporary. Clearing memory cannot retract a request already sent. Settings, including custom style text and Discord nicknames, persist on this Mac.

## Performance checks

Run `./scripts/benchmark.sh --check --soak` to exercise the suggestion engine and renderer offline. Run `./scripts/benchmark.sh --idle` with the installed app running and a non-chat app in front to collect 90 seconds of macOS process counters. See [Benchmark results and methodology](Benchmarks/README.md) for workloads, measurements and the optional model test.

Run `./scripts/benchmark.sh --panel` to check the nonactivating panel outside the desktop. It verifies that alternating caret captures keep the same image and reply, then checks typing and insertion in fictional editors for all three apps.

## Setup

Use macOS 14 or later and a Swift 6 toolchain. Codex features require a signed-in Codex CLI. The Apple silicon app build downloads a checksum-pinned llama.cpp framework. The model is a separate optional download. See the bundled [runtime license](LocalModel/Licenses/llama.cpp.txt) and [model license](LocalModel/Licenses/LiquidAI.txt). Build and install with the app closed.

~~~sh
swift test
./scripts/bundle-app.sh --install
open /Applications/Autospeak.app
~~~

The installer uses an available Apple Development signing identity. An ad hoc signature may require granting permissions again after a rebuild. In System Settings under Privacy & Security, allow the installed Autospeak app to use Device Control (Accessibility) and Screen Recording. Reopen Autospeak after changing permissions.

If no suggestion appears, check the status in the menu bar. Focus the message textbox, verify the app is enabled and check the history interval. Option–R makes a manual request.

Discord can turn emoji into images, so the draft may look right even when its text no longer matches exactly. After a Tab edit changes that textbox, Autospeak leaves the draft visible. If needed, choose **Copy Last Suggestion** in the menu bar before editing or switching chats. If the textbox stays empty, Autospeak checks again before offering **Copy Reply** in More Details. It never repeats the keystroke.

For a local visual check, run the following commands with an empty output directory.

~~~sh
swift build
.build/debug/AutospeakApp --simulate-render /tmp/AutospeakVisualCheck
~~~

The separate **--simulate-live** mode reads the active chat and uses canned replies without calling Codex. It can still insert drafts on Tab. In an empty Discord textbox with a suggestion, press Option–R and then Option–Tab once to select the emoji example. Tab should insert one copy and leave More Details closed.
