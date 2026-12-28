# <img src="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/icon.png" width="36" height="36" align="top" alt=""> Autospeak

[**Download for Mac**](https://github.com/alvinhhh/autospeak/releases/download/v0.7.1/Autospeak-0.7.1-universal.dmg) · [v0.7.1](https://github.com/alvinhhh/autospeak/releases/tag/v0.7.1) · macOS 14+ · Apple silicon and Intel

Autospeak suggests replies and [completes drafts](docs/guide.md#writing-and-timing) in Discord, Messages, and Instagram Direct (web).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/reply-dark.png">
  <img src="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/reply-light.png" width="448" alt="Autospeak suggests “yeah, what time?” in response to “Coffee tomorrow?”">
</picture>

<kbd>Tab</kbd> inserts the suggestion as a draft. <kbd>⌥ Tab</kbd> shows another reply. <kbd>Esc</kbd> dismisses it.

## Setup

1. Drag **Autospeak** from the disk image to **Applications**. Eject the disk image and open Autospeak from Applications.
2. Grant [macOS permissions](docs/privacy.md#mac-permissions) to read the chat window and insert text. If a switch is on and setup still asks, [repair access](docs/guide.md#setup-still-asks-for-permission).
3. Choose a model, select your chat apps, and click **Enable Autospeak**.

To update, quit Autospeak, replace the copy in Applications, and reopen it. Your settings and downloaded models stay in place.

## Models

Choose **On this Mac** for local replies (731 MB download) or connect a [command-line tool](docs/guide.md#command-line-tools) such as Codex, Claude Code, or Ollama.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/models-dark.png">
  <img src="https://cdn.jsdelivr.net/gh/alvinhhh/autospeak@c9fcd6feebd410a01e9e338f7ede137a53b55fd9/assets/screenshots/models-light.png" width="448" alt="Model picker with On this Mac selected and Codex and Claude Code available.">
</picture>

<kbd>⌥ D</kbd> opens [More Details](docs/guide.md#more-details) for alternatives and follow-up questions. This requires a command-line tool even when inline replies run locally.

If you use a cloud model, the provider can receive messages and drafts. Requests may count toward your plan limits.

[Shortcuts and settings](docs/guide.md) · [Privacy](docs/privacy.md) · [Troubleshooting](docs/guide.md#troubleshooting) · [Build from source](DISTRIBUTION.md#build-from-source)
