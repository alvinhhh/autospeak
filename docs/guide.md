# Using Autospeak

Click the speech bubble in the menu bar to open **Settings**, pause suggestions, or resume setup.

## Shortcuts

Click the message field. Autospeak suggests a reply to the last message it can identify from someone else. After you send a reply, Autospeak waits for the next incoming message.

| Key | Action |
| --- | --- |
| <kbd>Tab</kbd> | Insert the suggestion as a draft. If it doesn’t fit, preview the full text first. |
| <kbd>⌥ Tab</kbd> | Show the next suggestion. |
| <kbd>Esc</kbd> | Dismiss a suggestion or cancel a pending one. |
| <kbd>⌥ R</kbd> | Request a new reply. This also works after you’ve sent a message. |
| <kbd>⌥ D</kbd> | Open or close More Details. |
| <kbd>1</kbd>–<kbd>5</kbd> | Insert a numbered reply while More Details is open and the message field has focus. |

**⌥** is the Option key. Try **Option–Tab** and **Tab** in the sample conversation during setup.

## More Details

Press **Option–D** for more replies. Use the question field to ask what a term means or suggest a different day for coffee. The selected [command-line tool](#command-line-tools) handles these requests, even when inline replies run locally.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/details-dark.png">
  <img src="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/details-light.png" width="402" alt="More Details shows five replies to “Coffee tomorrow?” and a field for a follow-up question.">
</picture>

Clicking a reply previews it in Discord and Instagram and inserts it in Messages. To insert a long reply, read it in the panel and press its number in the message field. Previewing a clipped suggestion with **Tab** makes no new request.

## Writing and timing

Open **Settings → Suggestions**.

- **Continue while typing** is off by default. Turn it on to get suggestions at the end of a single-line draft. The model can receive the draft. **Tab** appends the ending. Selecting text or moving the cursor back stops completion.
- **Match my writing style** uses recent messages you wrote in the current chat to match length, capitalization, punctuation, and phrasing. Choose **Reply style** to set a tone or add custom instructions.
- **Instant suggestions** can handle common greetings, thanks, and short endings without running a model. Custom styles require a model.
- Turn off **Suggest automatically** to request replies with **Option–R**. Under **Timing**, change the typing delay or the minimum interval between automatic requests. Manual requests can bypass that interval.

[Prepare replies in the background](privacy.md#switching-chats) is off by default.

## Models

In builds after v0.7.1, open **Settings → Models** to choose **Inline replies** and **Refresh (⌥R)** separately. Changing one here leaves the other alone. **More Details (⌥D)** uses the selected command-line tool.

**On this Mac** uses [LiquidAI LFM2.5 1.2B Instruct](https://huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct-GGUF) (731 MB). The first reply can take several seconds while the model loads. It normally unloads after 90 seconds of inactivity. Autospeak won’t forward a failed local request to a cloud service.

In builds after v0.7.1, when macOS reports low memory, Autospeak finishes pending replies, unloads the model sooner and pauses new previews and background preparation. You can still request a reply.

Under **Local context**, **Recent messages** includes up to six earlier messages alongside the latest incoming one. **Selected history** uses more of the [history window](privacy.md#message-history) and can take over a minute for long chats.

For local **Option–R** replies, select **On this Mac** for **Refresh**. The menu bar shows **Refresh Locally**. If automatic replies use a tool, it can still receive new messages and draft edits. A failed local refresh waits for you to retry on the same input.

In **v0.7.1**, choose local inline replies and turn off **Use Codex for ⌥R** or the equivalent switch for your tool.

### When a request fails

In builds after v0.7.1, Autospeak retries a temporary failure at most once for the same message and draft. A new message or an edit can trigger a new request. If you already see a local reply when the command-line tool fails, you can still use it.

Open **Settings → Models**. After installing a tool, click **Check Again**. After signing in to Codex or Claude Code, click **Check Sign-In**. For the on-device model, click **Verify** and use **Repair** if verification fails. **Option–R** uses the model selected for **Refresh**.

### Command-line tools

Install the tool and sign in if required. In **Settings → Models**, select **Command-line tool**, choose a model, and click **Apply**. Autospeak remembers each tool’s model and executable separately.

In 1.0 setup, leave **Model ID (optional)** blank to use the tool’s default. For Codex, type a model ID or use the arrow next to the field to choose from locally cached models.

| Tool | Executable | Model |
| --- | --- | --- |
| Codex | `codex` | Default, a listed model, or a custom ID |
| [Claude Code](https://code.claude.com/docs/en/cli-reference) | `claude` | Default, an alias such as `sonnet`, or a model ID |
| [Gemini CLI](https://geminicli.com/docs/cli/headless/) | `gemini` | Default or a model ID |
| [GitHub Copilot](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-command-reference) | `copilot` | Default, `auto`, or a model ID |
| [Ollama](https://docs.ollama.com/cli) | `ollama` | A name from `ollama list` |
| [LM Studio](https://lmstudio.ai/docs/cli/local-models/chat) | `lms` | An identifier from `lms ls` |
| [LLM](https://llm.datasette.io/en/stable/usage.html) | `llm` | An ID from `llm models`, including [plugins](https://llm.datasette.io/en/stable/plugins/directory.html) |

If a tool is missing, expand **Executable** and choose the program itself. Autospeak checks ownership and permissions and skips shell aliases and startup scripts. Use the tool’s own sign-in or key store for credentials. **Check Sign-In** is available for Codex and Claude Code.

Autospeak saves the reply speed for each Codex model. If you use Codex only for **Refresh (⌥R)** and **More Details**, the speed setting applies only to Refresh. If both inline replies and Refresh run on this Mac, the speed setting is hidden. More Details always uses Standard.

Fast and Ultrafast can use more of your plan allowance. If a saved speed is unavailable, choose a supported speed before clicking **Apply**.

Turn on **Temporary local replies** for a suggestion while the tool runs. When **Option–R** uses a tool, Autospeak can show an unused local choice as soon as it rechecks the chat and draft. The tool still receives the refresh request. Its reply replaces the preview only if the chat and draft still match.

Accepting a preview cancels a queued request. Requests already sent can still count toward your plan. Low Power Mode or high system temperature can disable previews.

## Troubleshooting

### Finder stopped copying Autospeak

Wait for the copy to finish before opening Autospeak. If Finder stopped, quit Autospeak, reopen the [latest disk image](https://github.com/alvinhhh/autospeak/releases/latest), then drag Autospeak into Applications and choose **Replace**. If Applications contains a newer version, keep the newer copy.

### Setup still asks for permission

Open Autospeak from **Applications**. Choose **Open System Settings** in setup and turn on **Autospeak**. For screen access, use the top list in **Screen & System Audio Recording**. For typing, open **Device Control and Data Access** (called **Accessibility** on older versions of macOS).

If Autospeak is missing, drag the app icon along the arrow into the list. If the arrow disappears, choose **Open System Settings** again or use **+** to select Autospeak in Applications.

If the switch is already on, click **Check Again**, then **Quit & Reopen**. If setup still stops at the same step, macOS may have an entry for an older build with a different signature.

- **v0.7.1 or later** — Choose **Check Again → Reset Access… → Reset & Reopen**. This clears only the current permission for Autospeak. Allow it again when setup reopens.
- **v0.7.0** — Select Autospeak in the permission list, click **−**, then add the copy in Applications with **+**. If **−** is disabled, quit Autospeak. In Terminal, run only the [reset command](https://developer.apple.com/documentation/xcode/resetting-access-to-protected-resources-in-macos) for the blocked step, then reopen Autospeak.

| Blocked step | Command |
| --- | --- |
| Screen access | `tccutil reset ScreenCapture com.alvin.autospeak` |
| Accessibility or Device Control | `tccutil reset Accessibility com.alvin.autospeak` |

### No suggestion appears

Click the speech bubble in the menu bar and check the status.

- **Waiting for a new message** or **Suggestion dismissed** — Press **Option–R** for another reply.
- **Waiting for chat to load** — Leave the message field focused. Autospeak checks that the chat and draft still match before showing the reply.
- **Waiting for an empty field** — To finish a single-line draft, turn on **Continue While Typing** and move the cursor to the end.
- **Paused after screen lock** — If you’ve already unlocked your Mac, choose **Resume After Unlock**.

If the field is empty, check that the app is enabled in **Apps & Privacy** and that the last incoming message falls within the [history window](privacy.md#message-history).

### Autospeak replies to your own Discord messages

In **Apps & Privacy → Discord nicknames**, enter your nickname. To match only one server, paste a channel link from that server or enter its ID, then click **Add**. Autospeak saves the server ID and nickname. Leaving the second field blank matches the name across Discord, including direct messages.

Existing names still match across Discord. To limit one to a server, remove it and add it again with a channel link. Autospeak matches names exactly and can confuse two people with the same name in the same server.

In v0.7.1, separate names with commas in **Other display names**. In builds with an **Add** button, enter one full name at a time, including any commas, and press Return.

### The local model won’t load

In **Settings → Models**, click **Verify**, then **Repair** if offered.

You can close setup while the model downloads. Leave Autospeak running. If the connection drops partway through, Autospeak tries once to resume. A server that doesn't support resuming will send the whole file again. If the connection drops at 100%, Autospeak checks the completed file before installing it.

If you cancel or quit Autospeak, the next download starts from the beginning.

### A suggestion disappears

Switching chats, editing, or losing focus can hide a reply. To capture it in a screenshot, press **Command–Shift–4** and drag around the message field.

### Autospeak couldn’t confirm insertion

Check the draft before pasting. Discord can reformat emoji. If the reply is missing, use **Copy Last Suggestion** in the menu bar or **Copy Reply** in More Details before changing chats.

## Updates

Download the latest disk image from [GitHub Releases](https://github.com/alvinhhh/autospeak/releases). If your version has a **Help** menu, choose **Help → Releases on GitHub** to open the same page.

Quit Autospeak from the menu bar, replace the copy in Applications, and reopen it. Settings and the local model stay in place.

[Installation](../README.md#setup) · [Privacy](privacy.md) · [Report an issue](https://github.com/alvinhhh/autospeak/issues)
