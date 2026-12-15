<img src="assets/icon.svg" width="64" height="64" alt="">

# Autospeak

Autospeak is a macOS menu bar app for inline reply suggestions in Discord, Messages and Instagram Direct in a browser. Open a conversation and focus the textbox. A suggestion appears in the empty field. Typing dismisses it. You decide when to send the draft.

| Shortcut | Action |
| --- | --- |
| Tab | Insert the visible suggestion. If it is cut off, preview it in More Details. |
| Option–Tab | Cycle through suggestions. |
| Escape | Dismiss the suggestion for the current text. |
| Option–R | Request a fresh suggestion. |
| Option–D | Open or close More Details to see alternatives, explain a term or steer a reply. |
| 1–5 | With More Details open and the chat textbox focused, insert the corresponding reply. |

In Discord and Instagram Direct, click a reply in More Details to preview it in the textbox. Press Tab to insert it. For a reply too long to fit, use its number after reading the full text in More Details. In Messages, clicking inserts the reply directly.

## Settings

Open the text bubble in the menu bar and choose **Settings**.

- **Suggestions** lists models from the local Codex model cache. Select Codex default, choose a listed model or apply a custom model ID. Account and model availability depend on the signed-in Codex installation.
- **Continue While Typing** is off by default. Turn it on in Settings or the menu bar to complete a single-line draft at the end of the text. After a pause, the model can receive the draft and the active chat. If you type part of an existing suggestion, Autospeak can show the remainder locally. Tab adds only the ending. Moving the caret into the text or selecting text suspends completion.
- **Suggest automatically** controls background requests. Turn it off for manual requests. Adjust the typing pause and minimum request interval to limit automatic usage. Checking the active chat locally does not call the model. More Details and manual refresh can bypass the automatic interval. The request count includes attempts that are cancelled or fail.
- **History** defaults to 24 hours and 16,000 characters. Choose Visible only or a window from one minute to seven days, change the character budget, and set how often to check for changes. Newest messages take priority. The menu shows how much context was available.
- **Apps & Privacy** controls supported applications, additional browser hosts and excluded title or URL keywords. Use **Pause** to stop reading chat context and clear the active session.
- **System** shows permissions, Codex login status, the executable path and the optional Open at login setting.

## What Autospeak can read

Autospeak looks for the active conversation and can use up to 512 loaded message rows, including eligible rows outside the visible area. It does not open other chats, scroll the page, query private app databases or fetch unloaded history. An app can expose fewer messages than the requested interval. Images, reactions and unsupported message formats may have no usable text.

Messages uses the transcript beside the editor. Discord uses the current channel and [message ID timestamps](https://docs.discord.com/developers/reference#snowflakes). Instagram uses message groups and the time labels the page exposes. Group times and clock-only labels are estimates. Visible messages without usable times can be counted from when first seen. Turn off **Include visible messages without timestamps** for a stricter cutoff. This also excludes untimed text from on-device text recognition.

The active app window can be captured locally for textbox appearance and text recognition. Automatic requests use text. When history is set to **Visible only**, an optional More Details setting can include an image of the verified conversation area. Pattern-based redaction and private-window detection have limits. Exclude sensitive chats or pause the app before opening them.

Autospeak keeps recent context and suggestions in memory. It uses the local Codex CLI to send requests to the selected model. Request files are temporary. Clearing memory cannot retract a request already sent. Settings, including custom style text, persist on this Mac.

## Setup

Use macOS 14 or later, a Swift 6 toolchain and a signed-in Codex CLI. Build and install with the app closed.

~~~sh
swift test
./scripts/bundle-app.sh --install
open /Applications/Autospeak.app
~~~

The installer uses an available Apple Development signing identity. An ad hoc signature may require granting permissions again after a rebuild. In System Settings under Privacy & Security, allow the installed Autospeak app to use Device Control (Accessibility) and Screen Recording. Reopen Autospeak after changing permissions.

If no suggestion appears, check the status in the menu bar. Focus the message textbox, verify the app is enabled and check the history interval. Option–R makes a manual request. If the editor cannot confirm insertion, check the textbox before using **Copy** in More Details.

For a local visual check, run the following commands with an empty output directory.

~~~sh
swift build
.build/debug/AutospeakApp --simulate-render /tmp/AutospeakVisualCheck
~~~

The separate **--simulate-live** mode reads the active chat and uses canned replies without calling Codex. It can still insert drafts on Tab.
