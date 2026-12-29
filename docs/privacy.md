# What Autospeak reads and shares

To stop Autospeak from reading the active chat, choose **Pause Autospeak** in the menu bar. To exclude a conversation, add a keyword from its window title or URL under **Settings → Apps & Privacy → Excluded titles and URLs**. Some browsers don’t identify private windows.

In builds after v0.7.1, exclusions match both the pasted URL and its decoded text. For example, `book%20club` and `book club` both match a URL containing `book%20club`. If the browser reports conflicting chat addresses, Autospeak waits for them to agree.

## Mac permissions

| Permission | Purpose |
| --- | --- |
| Screen & System Audio Recording | Read text from the active window and match suggestions to the message field. Autospeak doesn’t record audio. |
| Accessibility, called Device Control and Data Access on macOS 27 | Identify the active conversation, locate the message field, and insert accepted text. |

The drag guide uses the position of the System Settings window and its title when available. It doesn’t take a screenshot or read the list of apps. If a switch is on and setup still asks for access, see [Repairing permissions](guide.md#setup-still-asks-for-permission).

## Message history

Autospeak reads messages the active chat has already loaded, including messages above the visible part of the window. It doesn’t scroll, open other conversations, query private app databases, or fetch older messages from a server.

**Settings → History** defaults to 24 hours and 16,000 characters. Choose **Visible only** or set a window from one minute to seven days. Autospeak considers up to 512 loaded messages and prioritizes the newest text. The app may expose fewer messages than you requested.

Discord message IDs contain timestamps. Other apps may show one time for a group of messages or omit the date. By default, Autospeak counts undated visible messages from when it first saw them. Turn off **Include visible messages without timestamps** to skip them.

When Discord or Instagram identifies an attachment without a caption, an inline reply can use a label such as `[Shared an image]`. The model receives no image pixels for inline replies.

Autospeak excludes messages it identifies as yours from the reply transcript. **Match my writing style** uses up to 40 outgoing messages to summarize writing habits such as capitalization and punctuation. It can also prefer familiar wording among equivalent replies. Autospeak can misidentify senders, especially if people share a display name. Additional websites you enable may supply text without sender labels.

## What leaves the Mac

- **On this Mac** processes inline replies locally after a separate model download. The model file lives in `~/Library/Application Support/Autospeak/Models`.
- **Command-line tools** receive chat context, style instructions, and any draft or question needed for the request. A tool can send data to its provider, retain history, or run plugins. **More Details** and follow-ups use the tool even with local replies enabled. Check [manual refresh settings](guide.md#models) before pressing **Option–R**.
- **Images** are optional for Codex in More Details when history is set to **Visible only**. If you enable **Include an image of incoming messages**, Autospeak copies identified incoming message regions, blanks the rest, and checks for sensitive text. Detection and redaction can miss information. Automatic requests and other providers use text only.

## Switching chats

While you’re in an app, Autospeak can reuse up to eight replies for five minutes if the conversation still matches. Draft completions expire after 30 seconds and apply only to the same message field. Switching apps clears this cache, active history, draft text, style information, and screen captures.

In builds after v0.7.1, correcting a typo can bring back an earlier ending without another model request. Autospeak keeps the eligible endings and a fingerprint of the original draft. The field, conversation and original draft prefix must still match. Reuse does not restart the 30 seconds. Pressing Escape, sending a message or refreshing clears those draft endings.

If the chat stops responding just as an automatic reply arrives, builds after v0.7.1 can hold one set of suggestions in memory for up to 30 seconds. They stay hidden until Autospeak confirms the same field, draft and message history. Switching apps or pressing Escape discards them.

With **Temporary local replies** on, Autospeak can reuse an unseen local choice for up to 30 seconds when you press **Option–R** in the same field. It checks the messages and draft again. Editing the draft or dismissing the reply clears those choices.

**Prepare replies in the background** is off by default. When enabled, a request can finish after you leave. The local model can also start a reply using messages already read. Autospeak doesn’t start a new command-line request or inspect an inactive chat in the background.

Autospeak keeps prepared replies and message fingerprints for up to eight unanswered chats. They expire after five minutes or when the history window closes, whichever comes first. Autospeak checks the conversation again before showing a reply. A pending request may keep its input until it finishes or is cancelled.

To limit retries across app switches, builds after v0.7.1 keep fingerprints for up to eight failed inputs in memory. These records contain no chat text, draft text or provider output. Switching apps does not start another request for a stopped input.

When Autospeak receives a lock, sleep or session switch notification, it hides suggestions, clears chat history and prepared replies from memory, and stops tracking. It checks permissions and reads the focused field again on return. Screen lock detection requires a build newer than v0.7.1. macOS can [delay or drop these notifications](https://developer.apple.com/documentation/foundation/distributednotificationcenter).

**Clear Memory** removes cached replies and retry records. It can’t retract data already sent to a provider. Preferences such as custom style instructions and Discord nicknames remain on the Mac.

[Settings and shortcuts](guide.md) · [Install Autospeak](../README.md#setup)
