# Hyperglide

**[Download Hyperglide 0.6.0 Preview 11 for Mac (DMG)](https://github.com/Szewowsky/Hyperglide/releases/download/v0.6.0-preview.11/Hyperglide-0.6.0-preview.11-arm64.dmg)**

Apple Silicon · macOS 14+ · Build 45 · Signed with Developer ID and notarized by Apple

This is a test build. The source on `main` matches it (0.6.0 Preview 11, build 45). See [what's new](CHANGELOG.md).

[Installation and SHA-256](#install) · [Instrukcja po polsku](docs/INSTRUKCJA.md) · [Upstream Glide](https://github.com/kendrekaran/glide)

<p align="center"><img src="docs/images/settings-en.png" alt="Appearance settings with a live preview, six presets and colors" width="720"></p>

Hyperglide is a fork of [Glide](https://github.com/kendrekaran/glide). It adds a dark command bar, push-to-talk, a local notebook, English and Polish voice shortcuts for Screen Studio and T3 Code, and opt-in screen and audio analysis through Codex.

Hyperglide is an open-source macOS menu-bar app that lets an AI model operate your Mac in real time. You tell it what you want, by typing or by talking, and it clicks, types and scrolls for you while you watch. You can change your mind halfway through, grab the mouse to pause it, or ask it to point something out on screen instead of doing it.

You choose the model. Hyperglide works with your ChatGPT account through the Codex CLI, with your Claude subscription through the local Claude Code CLI, with models available through OpenCode, with an API key from DeepSeek, Kimi (Moonshot), MiniMax, OpenRouter, Anthropic, OpenAI, Google Gemini or Groq, with any Anthropic- or OpenAI-compatible endpoint, or with a local model in Ollama or LM Studio.

You don’t need a Hyperglide account. Your instructions and screen data go directly to the model you choose. Connected agents have separate [access permissions](#privacy), even when you use a local model.

Glide, the project it builds on, was inspired by OpenAI's Skydive, and Hyperglide covers the same ground: voice or text in, actions out, drawings on screen, and the ability to interrupt and steer at any moment. It is not affiliated with OpenAI, Anthropic or any model provider.

<p align="center"><img src="docs/images/orb-en.png" alt="The orb under the notch: listening, clicking, and an answer in a bubble" width="820"></p>

**Setup asks one thing at a time.** Pick a look, the bar and the orb, your AI and how you talk, then try a first command. You can skip any step.

<p align="center"><a href="docs/images/setup-steps-en.png"><img src="docs/images/setup-steps-en.png" alt="Six of the seven setup steps: look, bar and orb, AI, clicking, microphone, and the first command that worked" width="880"></a></p>

**The bar** answers above the field and takes your next message.

<p align="center"><img src="docs/images/bar-en.png" alt="The command bar with an answer in two steps" width="560"></p>

**You approve risky steps.** The button says what will happen, and Return can't approve deleting.

<p align="center"><a href="docs/images/consent-en.png"><img src="docs/images/consent-en.png" alt="Three questions: send a message, delete a file without a Return shortcut, start a recording" width="820"></a></p>

<p align="center"><sub>Rendered from the app's own interface with sample data.</sub></p>

- [Using it](#using-it)
- [Quick start](#quick-start)
- [Choose your AI](#choose-your-ai)
- [Latency](#latency)
- [The action language](#the-action-language)
- [Settings](#settings)
- [Agents](#agents)
- [Privacy](#privacy)
- [Security model](#security-model)
- [Troubleshooting](#troubleshooting)
- [Project layout](#project-layout)
- [Development](#development)
- [Contributing](#contributing)
- [Credits](#credits)
- [License](#license)

## Using it

1. Hold **⌃⌥Space** (Control-Option-Space) to speak, then release to send one instruction. Tap the shortcut to type. Esc cancels a recording.
2. Type an instruction and press Return, or click the microphone (or press ⌘D) and say it.
   - "Open a new Safari tab and go to apple.com"
   - "Reply to Sam's last message in Messages saying I'll be ten minutes late"
   - "Turn on Do Not Disturb"
3. Hyperglide starts acting as soon as the first command arrives. The command bar shows what it is doing ("Click “Send”") and how long the task has run, and a cursor badge in your chosen color follows the pointer it moves.

While it works:

- **Steer.** Type or say a new instruction at any time. It goes to the model right away, the model follows the newest instruction, and it shows in the bar's conversation.
- **Stop.** Click the red Stop button in the command bar or the Stop button next to the orb, press Escape twice, or choose Stop Task from the menu-bar icon.
- **Take over.** Move the mouse, click or type in another app and Hyperglide pauses. Leave the mouse alone for a moment and it carries on. (You can turn this off in Settings.)
- **Confirm.** Before anything that is hard to undo or that other people will see, such as sending a message, posting, submitting a form, buying something or deleting files, Hyperglide stops and asks you to approve the exact step.
- **Ask Hyperglide to point something out.** Hyperglide can point to a button, highlight a value or mark a group with labelled corners. Moving the pointer more than 6 points clears drawings, including in presentation mode. By default they also expire 8 seconds after a task ends. Two or more distinct labelled targets get numbered badges in drawing order. Enable Presentation Mode in Behavior when manually recording the display or a region in Screen Studio.

In continuous listening mode (⌘D), each pause sends what you have said so far. Hyperglide can start on "open Mail" while you are still saying "and write to Sam". With a ready local model, 0.6 s of quiet is a pause, or 1.2 s when the sentence breaks off at a word like "i" or "ale". To go back to a fixed pause, choose **Settings → Voice → Koniec wypowiedzi (⌘D) → Stała pauza**; your saved length is still there. Listening stops when the screen locks, the display turns off, the Mac sleeps or you switch to another user; start it again when you are back.

Open **Settings → Voice** to choose Apple Speech, Cohere Transcribe 2 Nano, or [NVIDIA Parakeet TDT v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) using [FluidAudio's Core ML conversion](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml). Download a local model from its row. Choose an installed model to switch without downloading again. The six-second input test shows the level, the local transcript when available, and what the app would do, without sending or executing anything.

Push-to-talk uses a ready local model alone: you see the waveform while you hold, and the text after you release. Until the model is ready, Apple Speech takes over. Turn **Przytrzymanie skrótu · transkrypcja bez Apple** off to see live words from Apple while you hold. If you set that switch to on yourself, Hyperglide refuses to record rather than use Apple when the model isn't ready. The conversation mode (⌘D) always uses Apple for live recognition and can fall back to its text if the selected local model is unavailable, times out or returns implausible text.

With a ready local model the microphone opens as soon as the shortcut goes down, so your first word isn't cut off. If the press turns out to be a tap, the recording is erased and the microphone closes at once.

Use **Settings → Commands** to add and edit your own phrases. The plus on a built-in row gives it another name. Actions with an ellipsis take the remaining words as text. You can also save a fixed instruction for the assistant. The preview field checks a phrase without running it. Phrases and instructions are stored in local preferences. Keep passwords and tokens out of these fields.

In either command bar, open the model menu to switch services, **Add provider** or **Manage connections**. Your current model stays selected until the new choice is ready. You can cancel the check and keep typing. Finish or stop the current task or Astra Clip before switching.

### The command bar

The dark Hyperglide capsule opens into a composer. Pick a model, click the reasoning level to reveal the slider, or open the Hyperglide Shelf with the bookmark button. The field keeps your draft. macOS Reduce Motion suppresses the spring and particle effects.

- **Position.** Drag the bar to the left, center or right of the top of the screen; it snaps to the nearest of the three and remembers it. It opens on the display with the pointer and moves back into place when displays are added, removed or rearranged.
- **Voice.** Hold the global shortcut to display a compact waveform. Release to send a single instruction. In continuous dictation, live words appear above a bed of animated glyphs. Each pause commits an utterance.
- **Working.** The bar shows the current step, the elapsed time and a Stop button. Click the bar or press the shortcut to get a field ("Add to the task…") for steering; your steers appear in the conversation with the model's replies.
- **The orb.** A small orb floats under the notch, or at the top center of a screen without one. It shows whether Hyperglide is listening, thinking, working, waiting for your OK or done, with a Stop button on its left when there is something to stop. Click it to open the bar, drag it anywhere, and double-click it to send it back. Right-click for its menu: model and effort, show the bar, back to its place, appearance, hide. The bar shows task confirmations. Agent pairing has its own card.
- **Answers at the orb.** While the bar is hidden, answers appear in a bubble at the orb. Copy the answer, pin it, choose **Show all** for a long one, or click the text to open the bar. An unpinned bubble closes by itself after a while. New Conversation removes a pinned one, too.
- **Model and effort at the orb.** Move the pointer over the orb and click **⋯**. The card has the pairs you used recently, the effort slider (for models with levels) and your models. While a task or a clip is running the card is locked. It doesn't open while Hyperglide listens or waits for an answer to a question.
- **Confirmations.** The question appears as a card with **Cancel** and a button that names what will happen: **Send**, **Publish**, **Delete**, **Pay**, **Open**, **Paste**, **Record**, or **Continue** when in doubt (and always **Continue** for a question written by the AI, marked **Question from the AI**). Warnings and the target stay pinned above the scrollable message body, with the site, app, element and window each on its own line. Hidden direction and formatting characters are stripped from the preview with a warning. Hyperglide never takes the keyboard to ask, so a Return you meant for another app can't approve it. Return (or Enter) never approves a deletion, payment, sign-out (`⇧⌘Q`), `⌘⌫`, a system warning, running a line or pasting in a terminal, or typing a recognized dangerous command anywhere: the Return sign disappears, and only a click or Space on the button approves (Tab from an empty field moves to **Cancel**, then to the action button). On other questions, click the button, or focus the bar and press Return on the empty field (a Return or click in the first 0.4 seconds is ignored). Typing something else in the field declines and sends your words as a new instruction instead. Escape declines. Right before a click, and before each further click of a double click, Hyperglide checks again what is under the pointer and stops if a risky button has appeared there. A drop is judged by the button it lands on, and the question names that button. The card says **Asked macOS to hide**, because it is left out of screen recordings when macOS allows it.
- **Errors.** An error that ended a task shows in full, with Try Again (which repeats your original instruction, without later steers) and Settings….
- **Replies.** The reply stays visible while you speak again. When idle, it stays for 8 to 30 seconds based on length, with the timer paused on hover or focus. Click the copy icon to copy it. Focus the bar to review up to 200 messages in memory. New Conversation clears this history.
- **Minimize.** Rest the pointer on the bar and an X replaces its icon. Clicking it hides the bar; a running task keeps going, and the menu-bar icon changes to a pointer with motion lines until it ends, or to a microphone while Hyperglide listens. A minimized bar comes back by itself only to ask for a confirmation or to show an error that ended the task. With the orb off, it also comes back to show the final reply; with the orb on, the reply appears in the bubble. When it came back for an error or the final reply, it hides again once that collapses, unless you use it; after a confirmation it stays.

### Local voice commands

Hyperglide runs short commands itself, without the model. Say or type the whole phrase:

| Say | What happens |
| --- | --- |
| “Switch to Opus”, “Set reasoning effort to high” | Changes the model or its effort |
| “Save to the Shelf: …”, “Save a screenshot to the Shelf” | Saves your words or a screenshot on the Hyperglide Shelf |
| “Show the Shelf”, “Copy the latest entry from the Shelf” | Opens the Shelf or copies from it |
| “Paste the second image”, “Paste the fourth image into T3” | Pastes a Shelf entry without sending |
| “Open T3 Code”, “Type in T3 Code: …” | Opens T3 Code or prepares a draft there |
| “Start recording”, “Pause recording”, “Add a marker”, “Stop recording” | Controls Screen Studio; starting asks first |
| “New thread”, “Turn on conversation mode”, “Hide the bar”, “Clear annotations” | Controls Hyperglide |

**Settings → Commands** has the full list, in Polish when the interface is Polish and in English otherwise. Commands in both languages always work. You can change a phrase, add your own or turn a command off, which turns it off in both languages. Longer sentences, questions and negations go to the model.

### Keyboard shortcuts

| Keys | Where | What it does |
| --- | --- | --- |
| ⌃⌥Space (configurable) | Anywhere | Tap to focus or hide the command bar. Hold for at least 200 ms to talk, then release to send. |
| ⌃⌥D (configurable, can be off) | Anywhere | Start or end a conversation, like ⌘D, without taking the keyboard from the app you are in. |
| ⌃⌥V (configurable) | With Astra clips enabled | Hold to capture the display under the pointer and system audio. Release to analyze. Esc cancels during capture. |
| Return | Command bar | Send the instruction or steer. On a confirmation card where Return is allowed (never deletions, payments, warnings, terminal lines or pastes, or dangerous commands), approve with an empty field. |
| Escape, Escape | Anywhere, while a task runs | Stop the task. The first press in the bar shows "Esc again to stop"; the second must follow within a second. |
| Escape | Command bar | Decline a confirmation; otherwise clear the field, dismiss an error, or hide an idle bar. |
| ⌘D | Focused command bar | Same as the microphone. Each pause sends an instruction to Hyperglide. Press again to send the last words and stop listening, or press Escape to discard the current utterance. |
| ⌘, | Focused command bar | Open Settings. The gear button and “Open Hyperglide settings” also work. |

## Quick start

### Requirements

- **macOS 14+, Apple Silicon** (local speech models - Parakeet TDT v3 and Cohere Transcribe 2.0 Nano - run via Core ML on the Apple Neural Engine).
- `scripts/build_app.sh` builds an `arm64`-only bundle and exits with an error on Intel (`x86_64`) Macs. Building directly from source with `swift build` on an Intel Mac has not been tested and is not supported.
- Xcode 26 or later (Swift 6.2 or newer), or matching command line tools, to build with `scripts/build_app.sh` (selects `Package@swift-6.2.swift` for ASR-only FluidAudio and enables the `SpeechAnalyzer` live voice engine on macOS 26).
- For AI features, use the Codex CLI signed in with ChatGPT, the Claude Code CLI signed in to your Claude account, a model available through the OpenCode CLI, an API key from a supported provider, or a server running Ollama or LM Studio.

### Install

You can compare the downloaded file with this SHA-256 checksum.

`e32e3a791bb5eae197a76c6c7e357ff2d8331d0836d0ab06a159b18cc924c74a`

1. [Download the signed Preview 11 DMG](https://github.com/Szewowsky/Hyperglide/releases/download/v0.6.0-preview.11/Hyperglide-0.6.0-preview.11-arm64.dmg) and quit any running copy of Hyperglide. Other versions are on the repository's [Releases](https://github.com/Szewowsky/Hyperglide/releases) page.
2. Open the DMG and drag `Hyperglide.app` onto the `Applications` shortcut. If an older `Glide.app` is running, quit it first; on first launch Hyperglide migrates your settings, Keychain keys, notes, and voice models automatically without deleting the old `Glide` preferences domain.
3. Open **Hyperglide** from Applications. Hyperglide has no Dock icon - it lives in the menu bar, and **⌃⌥Space** (Control-Option-Space) opens the command bar.
4. On first launch, follow the seven-step setup window to pick your look, bar and orb, AI, macOS permissions (**Screen Recording**, **Accessibility**), microphone choice, and a quick command trial (see [Grant permissions](#grant-permissions)). Because Hyperglide uses its own bundle identifier (`app.hyperglide.mac`), re-grant permissions and re-enable **Launch at login** if you are upgrading from `Glide.app`.

### Build and open

```sh
git clone https://github.com/Szewowsky/hyperglide.git
cd hyperglide
scripts/build_app.sh            # builds and signs build/Hyperglide.app
open build/Hyperglide.app
```

Other options:

```sh
scripts/run.sh                  # build, quit any running Hyperglide, then open the new build
scripts/build_app.sh --install  # also copy the app to ~/Applications
```

The build script signs the app with the identity in `CODESIGN_IDENTITY` if you set it, otherwise with the first valid "Developer ID Application" certificate (signed with Hardened Runtime, `--timestamp`, and `scripts/Hyperglide.entitlements`), or "Apple Development" certificate in your keychain. If it finds neither, it signs ad hoc and prints a warning: macOS ties privacy permissions to the code signature, so an ad hoc build asks for its permissions again after every rebuild. A free Apple Development certificate (Xcode > Settings > Accounts) avoids that.

Hyperglide has no Dock icon. It lives in the menu bar; use the shortcut or the menu-bar icon to open it.

### Grant permissions

The first launch opens a setup window with seven steps: look, presence (bar and orb), AI, screen, clicking, microphone, and trial. **Skip** skips one step, **Skip setup** finishes the whole wizard, and closing the window (or pressing Escape) pauses for now so **Finish setup (step X of 7)** in the menu-bar menu brings you back to that step. Once finished or skipped, setup never reopens by itself at launch or after an update. Opening **Setup & Permissions…** again from the menu starts on the AI step and keeps your current settings unless you actively change them.

In the **microphone** step you choose how push-to-talk listens: **Model on this Mac** (downloads Parakeet, about 640 MB, and keeps your voice on this Mac while you hold the shortcut; asks only for Microphone), **Apple Speech** (asks for Hyperglide's own consent first, then Microphone and Speech Recognition), or **I'll type**. Continuous listening (⌘D) and the bar microphone use Apple Speech and ask separately. In the **trial** step you can say or type **Show commands** (or **Pokaż komendy**) to see your active command list right inside the wizard with no AI calls; other recognized commands reply “This will work after you close this window.”

| Permission | Works without it | Stops without it |
| --- | --- | --- |
| Screen Recording | Chatting with AI, local commands, text entries on the Shelf, clicking from the element list | Screenshots on the Shelf, Astra clips, and tasks when an image is needed (the model asks for one or Screenshots is set to Always) |
| Accessibility (clicking) | Chatting with AI (without the element list), opening apps and T3 Code, Hyperglide's own commands, the Shelf without saving selected text | Clicking and typing, pasting into another app, drafts in T3 Code, saving selected text to the Shelf, and noticing your key presses in other apps (double Escape, pause on typing) |
| Microphone | Typing instructions and local commands | Speaking instructions |
| Automation (Finder) | Everything else, and deleting up to 20 files from a list or from a window where all icons fit | Deleting more files at once (at most 120 per approval), or when the icons don't all fit in the window or are in groups. macOS asks the first time it is needed |
| Speech Recognition | Typing, and push-to-talk with a ready local model | Apple Speech live words in conversation mode (⌘D) and Apple Speech push-to-talk |

Global shortcuts work without Accessibility. When a required permission is missing during a task, your prompt stays in the bar with **Turn on** and **Not now**. After **Not now**, that reminder waits until the next day. A floating **Permission Card** opens beside System Settings without taking the keyboard away: through macOS 27.2 it offers dragging the icon and the “+” button; on macOS 27.3 and later it shows only “+”. If you run Hyperglide from a disk image or temporary folder, the card asks you to move it to Applications first. For Screen Recording, if macOS hasn't confirmed the switch yet, use **Reopen Hyperglide**.

On macOS 27.3 and later, macOS may allow control only for chosen apps. Hyperglide shows an unknown-scope notice (“macOS may have allowed only chosen apps. If it doesn't work somewhere, you can change that here.”), and when macOS refuses control of a specific app it stops with “macOS doesn't allow controlling \<app\>.” instead of trying another route. **Hyperglide has not been tested on macOS 27.3 with permission granted only for chosen apps.**

### Pick a provider

Open **Settings → AI → Add provider** and choose a service. Enter its API key if required and select a model. **Save** stores an inactive connection without switching models. **Use model** saves the connection and switches to it. When editing the active connection, choose **Save & use**. Hyperglide stores API keys in the macOS Keychain.

If a server is saved without a model, choose **Configure** under its name in the model menu to finish setup.

To tidy up the model menu, open **Settings → AI** and choose **Hide from list** next to an inactive connection. This hides it in Settings and both command bars, including after a restart. Its address, model, key and CLI sign-in stay in place. To bring it back, open **Add provider** and choose **Restore**. Saving or using the connection also brings it back.

## Choose your AI

| Provider | How to get access | Default model | Notes |
| --- | --- | --- | --- |
| Codex (ChatGPT sign-in) | [Install Codex](https://developers.openai.com/codex/cli/) and choose **Sign in with ChatGPT** if prompted | `gpt-6.3-astra` | Hyperglide checks the CLI session and loads its models. The OpenAI API is billed separately. |
| Claude Code | Install Claude Code, run `claude` in Terminal once and sign in | Claude Sonnet 5.6 | Uses your Claude Pro or Max subscription through the local CLI. No API key in Hyperglide. |
| OpenCode | Install [OpenCode](https://opencode.ai/download) and manage your sign-ins there | `deepseek-v4.1-flash-free` | Choose **Refresh models** in Hyperglide. Availability, charges and limits depend on the provider and account selected in OpenCode. |
| MiniMax | [platform.minimax.io](https://platform.minimax.io) | `DeepSeek-Flash` | DeepSeek Flash on MiniMax is the fastest setup we have measured: about 0.8 to 1.3 s from instruction to first action. |
| DeepSeek | [platform.deepseek.com/api_keys](https://platform.deepseek.com/api_keys) | `deepseek-flash` | Direct from DeepSeek. DeepSeek models are text only: they work from the element list, without screenshots. |
| Kimi (Moonshot) | [platform.moonshot.ai/console/api-keys](https://platform.moonshot.ai/console/api-keys) | `kimi-k2.7-code-highspeed` | Mainland China keys: use "Other Anthropic-compatible API" with `https://api.moonshot.cn/anthropic`. |
| OpenRouter | [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys) | `deepseek/deepseek-v4.1-flash` | One key for hundreds of models. Model names include the vendor, e.g. `moonshotai/kimi-k3`. The default DeepSeek model is text only. |
| Anthropic API | [platform.claude.com/settings/keys](https://platform.claude.com/settings/keys) | `claude-haiku-5-5` | Pay-as-you-go Claude, no CLI needed. |
| OpenAI | [platform.openai.com/api-keys](https://platform.openai.com/api-keys) | `gpt-5.4-mini` | |
| Google Gemini | [aistudio.google.com/apikey](https://aistudio.google.com/apikey) | `gemini-3.8-flash` | Uses Gemini's OpenAI-compatible endpoint. |
| Groq | [console.groq.com/keys](https://console.groq.com/keys) | `openai/gpt-oss-120b` | Very fast inference. The gpt-oss models are text only, so they can't use screenshots. |
| Ollama (local) | [ollama.com](https://ollama.com), then `ollama pull <model>` | `qwen3.6:27b-q4_K_M` | Choose a model reported by your Ollama server. |
| LM Studio (local) | [lmstudio.ai](https://lmstudio.ai), load a model and start the local server | choose from the server list | Load the model in LM Studio. A local server can optionally require a key. |
| Other Anthropic-compatible API | Your provider | you enter it | Any server that speaks the Anthropic Messages API. |
| Other OpenAI-compatible API | Your provider | you enter it | Any server that speaks OpenAI Chat Completions. Key optional for servers on this Mac or your local network (localhost, `*.local`, 192.168.x.x, 10.x.x.x and so on); required for any other host. |

Choose **Refresh models** to request the current list. For Ollama, LM Studio and OpenCode, choose a model from that list. Refresh again after changing the server address. For other APIs you can also enter a model ID. The command bar's model menu lists models under their provider and shows the selected one by its short name (`kimi-k3`). Internally, and in the debug modes, an API model has an id of the form `<provider id>/<model>`: the provider id from the presets table in [docs/PROVIDERS.md](docs/PROVIDERS.md#presets) plus the model name shown in Settings, for example `deepseek/deepseek-flash` or `openrouter/moonshotai/kimi-k3`.

Which one to pick:

- **Fastest:** MiniMax with `DeepSeek-Flash`. DeepSeek directly and Groq are also quick, but their models there are text only, so they can't fall back to screenshots in apps with poor accessibility support.
- **Already pay for Claude:** Claude Code. Nothing to set up beyond signing in to the CLI.
- If you already use OpenCode, choose a model from its catalog. Check the provider's billing and limits before you test the connection.
- For on-device inference, run Ollama or LM Studio on this Mac with a local model. Check the server address before sharing screen data. Voice recognition and Astra clips have separate settings.
- **Many models, one bill:** OpenRouter.

Base URLs, auth headers, China endpoints, custom servers and how to add a new provider in code are in [docs/PROVIDERS.md](docs/PROVIDERS.md).

## Latency

Speed is the main design goal. Most of the time goes into the model round trip, so Hyperglide tries to start that round trip sooner, make it shorter and need fewer of them. In practice:

- With DeepSeek Flash on MiniMax, the first action usually happens 0.8 to 1.3 seconds after you press Return, when the app exposes its controls as text. A turn that has to include a screenshot takes about 1 to 4 seconds, because the provider has to read the image.
- Claude Haiku 5.5 through Claude Code is also quick once its process is warm. Run `--bench` to compare it with an API model on your own connection.
- Larger models (Claude Opus, Kimi K3, GPT-class reasoning models) are smarter and noticeably slower per step.
- Local models depend on your hardware and the model size. Expect seconds rather than fractions of a second per step with mid-sized models. For example, a 27B Qwen model on Ollama took about 28 seconds for its first step (loading the model) and then about 4.5 seconds per step on an Apple Silicon Mac.

Hyperglide turns off "thinking" where the provider allows it, because thinking adds seconds before the first command. For providers that take a reasoning-effort setting instead, it asks for the lowest level; if the model rejects that level, Hyperglide tries the next one up (none, then minimal, then low) before leaving the setting out, so a model that always thinks does so at its lowest level instead of its slow default. The level a model settles on is remembered across launches, so the rejected requests are paid once. For Gemini models that only work with thinking on (Gemini 4 and Gemini 3 Flash), Hyperglide starts at the lowest level they accept, so the first request isn't rejected.

A request that fails for a passing reason (a dropped connection, a 500, 502, 503, 504 or 529, an overloaded server, a reply cut off before any text arrived) is sent again up to twice within 6 seconds, so a brief provider hiccup costs a moment instead of ending the task. Once any text has arrived nothing is resent, because a command from it may already have run.

After a batch, Hyperglide looks at the screen a short moment later (120 ms by default), so a fast app costs nothing extra. If that look still shows the screen the batch acted on, it looks again (after 150, 250 and 500 ms, for at most 1 second, or 1.5 seconds after opening an app) until the change shows, so a slow app isn't reported to the model as unchanged. A `done` after a click, Return or app launch is checked on the same looks. On screens with few accessible elements, the element list and the screenshot come from one pass instead of two.

You can measure your own setup with `--bench` (see [Development](#development)). [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains where the time goes.

## The action language

This is what the model writes. Every line is one command, and each line runs as soon as it has been written. `T` is a target: `#12` is element 12 from the latest element list, and `640,400` is a point in canvas pixels (the same space as the screenshot).

| Command | Example | What it does |
| --- | --- | --- |
| `click` | `click #12`, `click #12 double`, `click #12 right`, `click #3 cmd` | Click, double-click, right-click or click with modifiers. |
| `move` | `move #7` | Hover over a target. |
| `drag` | `drag #3 #9` | Drag from the first target to the second. |
| `scroll` | `scroll #20 down 5` | Scroll up, down, left or right by N lines, at a target or wherever the pointer is. |
| `type` | `type "apple.com\n"` | Type into the focused element. `\n` presses Return, `\t` presses Tab. |
| `set` | `set #31 "Sam"` | Replace the contents of a text field. |
| `key` | `key cmd+shift+t`, `key tab*3` | Press keys and shortcuts, left to right. `*N` repeats. |
| `open` | `open "Safari"`, `open "https://apple.com"` | Launch or switch to an app, or open a URL. |
| `wait` | `wait 500` | Wait N milliseconds. |
| `look` | `look`, `look screenshot` | End the batch and get a fresh view of the screen, optionally with a screenshot. |
| `say` | `say "Choose Dark here."` | Show a short message in the command bar. |
| `circle` | `circle #42 "Dark mode"` | Draw a circle around a target, with an optional label. |
| `arrow` | `arrow #18 "Appearance"` | Point an arrow at a target. |
| `box` | `box #5`, `box 100,200,300,80` | Draw a rectangle around a target or an explicit area. |
| `highlight` | `highlight #9` | Tint a target. |
| `note` | `note "Click here" #12` | Show a note, next to a target if one is given. |
| `draw` | `draw 100,100 200,150 300,100` | Freehand line through the given points. |
| `clear` | `clear` | Remove all drawings. |
| `confirm` | `confirm "Send the email to Sam?"` | Wait for you to approve before the next command runs. |
| `done` | `done` | The task is finished. |

Drawings accept a color name or hex value at the end: `circle #4 "here" red`.

## Settings

- **Appearance** sets the look, with a live preview. Choose one of six presets, or change the parts: eight colors and your own, the line style of on-screen marks (Clean, Gradient, Pen, Sketch or Glow), its weight and motion, and captions as plain text or on a plate. **Restore preset** undoes changes to the preset's color, line, weight and motion. The whole app takes the color, while consents and warnings stay orange. Captions without a plate follow the Mac's light or dark appearance; Presentation Mode always uses a dark plate.
- **Appearance → Orb** picks the orb's character (Wave, Drop, Buddy, Clasp or Frame), shape and size, and shows or hides it.
- **Behavior → Bar and orb** previews the bar's layout (Classic or Hybrid) and the orb, and turns the orb on or off. You can also hide or show the orb from the menu-bar menu. With the orb hidden, that menu still shows the microphone's state and has **Stop Task**.
- **AI** lets you configure providers, choose a model and manage [API keys](docs/PROVIDERS.md#keys). **Refresh models** asks for a list. **Test connection** sends a short prompt without your screen or conversation history and may incur a charge. Both actions use the current draft. Neither saves your edits.
- **When a limit runs out** (in **AI**) decides what happens when your Claude or Codex plan runs out during a task: **Ask me** (the default), **Take over automatically** or **Stop the task**. **Takes over from Claude** and **Takes over from Codex** choose another connection and its model for it; the model in the bar stays as it is. Until you choose one, the task stops at the limit. When the address, key or account of that connection changes while Hyperglide runs, **Take over automatically** goes back to asking; after a restart only the address is compared. It covers plan limits, not API keys.
- **Image input** (API providers): Automatic sends screenshots unless the model is marked text-only; On always sends them, even to a model marked text-only; Off never does.
- **Model**: for Claude Code, Fastest (Haiku 5.5), Balanced (Sonnet 5.6) or Smartest (Opus 5.6). The command bar's model menu switches between these and your configured API models.
- **Effort**: how much thinking Claude Code does per turn. Low by default.
- **Mouse speed**: how quickly the pointer glides before a click, from Instant to Deliberate.
- **Screenshots**: Auto (when the element list isn't enough, or the model asks), Always or Never, and the screenshot width (1024, 1280 or 1568 pixels).
- **No screenshots** (**Settings → Behavior → No screenshots**) leaves selected apps out of new screenshots. When a protected app runs even for part of the recording, the whole Astra clip has no sound. Changing the list during a clip discards the whole clip. While at least one app is on, pictures also leave out notifications, the Dock and wallpaper. If the list can't be read, Hyperglide takes no screenshots until you turn on the apps to exclude and click **Confirm List**. The app's text may still go to the selected AI model.
- **Max steps per task**: a safety limit on how many rounds one task may take (80 by default).
- **Custom instructions**: preferences added to the system prompt, such as "I use Arc, not Safari".
- In **Settings → AI → Claude Code**, leave **Path** empty for automatic detection. To choose another installation, enter the path to a trusted `claude` executable and choose **Re-check**. This runs the executable to check its version and sign-in status.
- **Voice** selects the microphone for Hyperglide, recognition language and push-to-talk. The pause length applies to continuous listening (⌘D).
- **Standby** (**Voice**, off by default): waits for “Hey Hyperglide” with the microphone open, then takes one command, as in “Hey Hyperglide, open Notes”. You can also turn it on and off by voice (**Turn on standby**, **Turn off standby**), in the orb's menu and in the menu-bar menu. It needs the Parakeet model, lasts until you turn it off or quit, and pauses while your Mac is locked, its screen is off, Hyperglide speaks, or another part of Hyperglide uses the microphone. Sentences that go on like a story about the app (“Hey Hyperglide has a new version”) do nothing.
- **Transcription** offers Apple Speech or one local model at a time. Installed voice models stay in `~/Library/Application Support/Hyperglide/Models`. Cohere uses roughly 600 MB, Parakeet roughly 640 MB. First load may take longer while Core ML prepares the Neural Engine.
- **Speak replies**: read the model's messages aloud.
- **Commands** lists the [local voice commands](#local-voice-commands) in the interface language. Clicking a phrase copies it for use in the bar.
- **Shortcuts** lets you record separate combinations for Hyperglide and Astra clips.
- **Astra clips** is off by default. Choose **Codex (ChatGPT sign-in)** and `gpt-6.3-astra`, enable the option, then hold **⌃⌥V** during playback. Hyperglide displays a Polish description and reads it aloud if **Speak replies** is on. The clip response is displayed as text only. If an app with **No screenshots** runs during any part of the recording, the clip has no sound. Changing that list during capture discards the clip.
- **Behavior → Screen drawings** controls pointer dismissal and the 8-second timer independently, and marks **Presentation Mode** as **Until you quit the app** (also in the menu-bar menu). Disable both timers to keep marks until cleared or the next task starts. With pointer dismissal off, hover reveals a remove button outside presentation mode.
- **Saving settings.** Changes save by themselves, and the sidebar shows **Autosave**. Hyperglide checks on disk that macOS really saved them. If it didn't, Settings, the menu-bar menu and setup show **Couldn't save settings** with the advice to restart your Mac, quitting from the menu or with ⌘Q asks first, and an update waits. Six stricter privacy choices are also kept in a separate file, so they survive a failed save: Astra Clips turned off, Apple Speech revoked, Screenshots set to Never (for everything or for one provider), command recognition by the model turned off, **Ask before every external change** turned on, and push-to-talk without Apple.
- **Settings that can't be read.** If the settings file is damaged, or macOS doesn't return it at launch, Hyperglide changes nothing, keeps a copy (at most three) and opens one window with **Show copy**, **Try again** and **Close**. **Start with new settings** appears right away for a damaged file; after a failed read it appears only if restarting your Mac didn't help. Your API keys and the Shelf stay, and Hyperglide asks for every consent again.
- **Launch at login** (**Behavior → Uruchamiaj przy starcie systemu**, also in the menu-bar menu): registers Hyperglide with macOS Login Items (`SMAppService.mainApp`) so it starts quietly in the background without opening the bar or settings.
- **Updates** (**Behavior → Updates**): your version, a switch for the daily check and **Check Now**. The window with a new version waits until Hyperglide is idle, and nothing downloads, installs or restarts without a click.
- **Pause when I use the mouse or keyboard**: on by default.
- **Run simple requests instantly**: "open Safari", "go to github.com", "new tab", "undo", "scroll down", "page down" and similar requests run at once, without asking the model; "again" or "more" shortly after an instant scroll repeats it. Shortcuts that mean different things in different apps only run instantly where they mean what you asked: "reload", "go back" and "go forward" in browsers, tab shortcuts in browsers, Finder and the terminals. Anything else, anything longer, or an `open` that fails, goes to the model as usual. On by default.
- **App notes**: short tips about common apps (⌘L in browsers, ⇧⌘G in Finder, Return sends in Slack) are added to what the model sees. Add your own, or hide a built-in one with an empty string, in `~/Library/Application Support/Hyperglide/AppNotes.json`, keyed by bundle id: `{"com.apple.Safari": "I keep work tabs pinned on the left"}`. Read at launch.

### Recommended settings

Fresh installations start with the defaults below (existing saved preferences always take precedence):

| Setting | Default | Why |
| --- | --- | --- |
| Model | `sonnet` (Balanced) | Gives higher reliability on multi-step UI tasks while staying responsive. |
| Effort | `low` | Keeps per-step thinking delay minimal for interactive control. |
| Max steps per task | `80` | Leaves enough room for longer workflows without stopping prematurely. |
| Command bar layout | Hybrid | Keeps the latest reply visible above the input and stays compact while working. |
| Orb | On (Buddy) | Shows what is happening and brings answers without opening the bar. |
| Conversation pause (⌘D) | `0.7 s` (Fixed pause) | Commits short spoken commands promptly with predictable timing. |
| Speech model | `Parakeet TDT v3` | Runs fast on the Neural Engine with broad language coverage and falls back to Apple Speech when a language is unsupported. |
| Language | System default | Follows your macOS locale automatically until you choose another. |
| Launch at login | Off | Keeps startup clean until you explicitly enable background launch. |
| Latency log | Off | Avoids writing timing logs unless you opt in for benchmarking. |
| Custom instructions | Empty | Starts without extra rules so you can tailor behavior yourself. |

> **Tip:** If you speak thoughtfully with longer pauses between phrases, increase the conversation pause to `1.5 s` or switch to automatic silence detection (**Settings → Voice → Koniec wypowiedzi (⌘D) → Automatycznie (cisza)**).

Optional neutral template you can paste into **Settings → Custom instructions**:

```text
Reply in the same language I used (Polish or English).
Keep replies concise and direct - report what was done or what is blocking the step.
Before sending a message or email, making a purchase, submitting a public form, or deleting files, stop and ask for confirmation.
When I ask "how" or "where" to do something in an app, point to the controls on screen with arrows or highlights instead of clicking for me.
```

## Agents

In **Settings → Agents**, every permission on a new pairing card starts off. **Shelf**, **Skills** and **Tasks** are controlled separately. Only a persistent **T3 Code on this Mac** connection with **Remember connection** can receive **Tasks**, which requires **Claude Code 2.1.358+** in T3 Code and lets it run one task in one allowed app on this Mac while **Remote access** is on. The connection covers all current and future T3 projects on this Mac. While **Remote access** is on, tasks may start without a separate prompt. Paste the key only as the variable value with **Secret** checked.

### Setting up tasks on your Mac

1. Connect **T3 Code on this Mac** with **Remember connection** and turn on **Tasks** separately from **Shelf** and **Skills**.
2. Under **Allowed apps**, click **Add app…** and choose an installed app you want to add, such as Notes. On macOS 27.3 and later, use **Open and check** if the button is visible. A running app may be checked automatically.
3. For sensitive apps, turn on **Settings → Behavior → No screenshots**. Allowed apps with that switch show **No screenshots, only steps on the card**.
4. Under **Remote access**, pick **1 hour**, **8 hours** or **Until turned off**, then click **Turn on remote access**. If **Ask before every external change** is on, Hyperglide asks you to click **Stop asking**, which also turns that setting off for your own tasks.

### Using a task from your phone

Open the same thread in T3 Code on your phone and ask Claude Code to use Hyperglide in one allowed app, for example to read a specific note in Notes without changing it. The card in the conversation shows progress and the step list. Live previews and screenshots depend on your settings and macOS permissions, and the card shows steps only when **No screenshots** is on for that app or it isn't in front. **Show result** wakes a sleeping conversation, and T3 asks to send a short message. Recovering the result after closing the thread is not guaranteed. One task in Calculator was verified from a phone. The card stayed without a picture throughout that test.

### Who sees what

- The requesting agent (Claude Code in T3 Code) receives the task identifier, state, end reason and `changed`. The `changed` field says whether Hyperglide typed, changed a field or dragged (`yes`), only clicked or pressed keys (`unknown`), or did neither (`no`), without confirming the effect. When a start is refused for an unallowed app, the agent may also receive the list of allowed apps, so keep out names you don't want to reveal. It gets the answer text only after you choose **Pass to agent** and confirm sending in T3 Code, which may pass it to the agent's model provider.
- You, as the owner viewing the card, see the live preview (when allowed by settings and permissions, or steps only with **No screenshots**), the steps and the answer or **Your turn** prompt.
- Hyperglide's model receives your instruction, the element list and possible text from that one app, plus screenshots unless **No screenshots** is on for that app. Keep sensitive data out of apps you allow for tasks.

### Stopping and turning off

Click **Stop** on the card, or move the mouse or press a key on the Mac to end a running task. Removing the app from **Allowed apps** ends its task right away too. Click **Turn off** in **Settings → Agents → Remote access**, or choose **Turn Off Remote Access** from the menu-bar icon menu. Turning it off works at once and ends a running task, while finished results remain readable in T3 Code.

### Privacy and time limits

A task is meant to stop before sending, buying, deleting, publishing, overwriting or typing a password. It may miss an unlabeled button.

Apps under **Always off limits** cannot be added. That list covers Hyperglide, agents, terminals, editors that run code, browsers, apps that handle HTTP or HTTPS links, web pages saved as apps, Finder, System Settings, password managers, automation tools and remote screen apps.

**Remote access** is always off after restarting Hyperglide or the Mac. While it is on, Hyperglide keeps the screen on and does not change the Mac's lock settings, so anyone who walks up can use it.

Each task works in one allowed app and stops after 10 minutes, after 3 minutes without the agent asking for the result, when the Mac locks or sleeps, when another app stays in front for more than 5 seconds or takes focus a second time, or when you touch the mouse or keyboard. Live previews on the card are covered after 5 seconds without a fresh image. Results stay in memory for up to 24 hours from the task start and may disappear earlier if you withdraw consent, quit Hyperglide or exceed 50 entries.

## Privacy

What it sends, and where, depends on the provider you select and the agents you connect. The update check is described below.

**Connected agents.** Access to **Shelf**, **Skills** and **Tasks** is off by default. If you allow **Shelf** or **Skills**, an agent can read your entire Shelf or your approved skills, and what it reads may go to its model's provider. It can also add Shelf entries and propose adding, changing or removing a skill, with separate approval for each proposal. **Tasks** is available only on a persistent **T3 Code on this Mac** connection while **Remote access** is on, as described in [Agents](#agents). **Disconnect** ends access right away, but doesn't take back what the agent already received.

**What is sent with each step:**

- your instructions, typed or transcribed;
- the element list of the frontmost app: control names, roles, positions and the values of text fields. The Accessibility reader skips secure text values. Screenshots may still contain visible sensitive data.
- a screenshot of the display, when one is used (see the Screenshots setting). Models marked text-only don't get screenshots unless you set Image input to On for that provider;
- the names of running apps.

**Where it goes:**

| Provider | Receives the data above |
| --- | --- |
| Codex | OpenAI through a local `codex app-server` process and your ChatGPT login. Each request uses an ephemeral thread. Codex may include its global instructions from `~/.codex/AGENTS.md`. |
| Claude Code | Anthropic, through the Claude Code CLI on your Mac. The CLI runs with session persistence off, so it writes no transcript. |
| OpenCode | The local `opencode` server forwards requests to the model provider selected in OpenCode. It can include the working folder path, which may contain your macOS user name, the platform, date and a tool definition. Hyperglide binds the server to 127.0.0.1 with a random password, disables external plugins and declines tool requests. |
| MiniMax, DeepSeek, Kimi, OpenRouter, Anthropic API, OpenAI, Gemini, Groq | That provider, over HTTPS, directly from your Mac. OpenRouter forwards requests to the model's vendor. Each provider's own data policy applies. |
| Ollama, LM Studio | The server at the address you chose. With a server on another computer, screen data travels to that computer. |
| Custom endpoints | The server you entered. A change of host, port or protocol requires your approval before Hyperglide can send the saved key there. |

**When another AI takes over.** If your Claude or Codex plan runs out during a task and you approve it on the card, or you chose **Take over automatically**, the AI named there gets your instructions from that task, a list of completed steps that Hyperglide writes itself, and the screen, as with any step. Text of three characters or more that was typed or set in a field is left out of the list, also where a button or a suggestion repeats it. The earlier conversation and the other model's replies are not sent. While the card is open, nothing from the task goes anywhere.

**Shelf requests in your own words.** (Polish requests only for now.) When you ask for a Shelf entry in words the local grammar doesn't know and an API model or Claude Code is active, that model gets one separate request: your sentence, a list of up to 50 of your newest entries, excluding those from agents (number, kind, source app, highlighted row) and the **captions of screenshots**, cut to 120 characters. This request excludes images and the content of text notes, selections and clipboard entries. The list stays out of ordinary tasks. Hyperglide tells you about this once before the first list goes out. Turn it off with **Settings → Commands → Let the model recognize commands I don't know**; this stops requests to interpret Shelf commands. It doesn't change agent access. Only API models and Claude Code handle these requests. Claude Code uses a separate one-time process without tools. An entry you paste is on screen from then on and can reach the model with the next task, as after pasting it by hand.

**Updates.** At launch and once a day Hyperglide reads a small file on GitHub to learn whether there is a newer version. GitHub then sees your IP address and the app's version, nothing else. A new version downloads, also from GitHub, only when you click. Turn the check off in **Settings → Behavior → Updates**; **Check Now** there still works.

**Speech.** Apple SpeechAnalyzer or SFSpeechRecognizer provides live words in conversation mode, and in hold mode when no local model is ready or you turned local-only holds off. Apple may use its servers when device recognition is unavailable. The selected local model processes a rolling buffer of up to 35 seconds in memory. Hold mode with a ready local model skips Apple's recognizer entirely. It starts recording when the shortcut goes down; a tap erases that at once. If you turned local-only holds on yourself, Hyperglide refuses to record when the local engine is unavailable. The microphone test uses local input only. After transcription, ordinary requests and custom assistant prompts still go to the selected assistant.

**Standby** keeps the microphone open until you turn it off or quit; macOS shows its orange dot, and the orb and the menu bar show it too. The sound stays in memory. The Parakeet model on this Mac reads the beginning of each utterance; without the phrase the text and the sound are discarded at once and never reach a log, the disk, Apple or a model provider. The command after the phrase works like a typed one, so it may go to the selected AI. Hyperglide can't tell whose voice it hears.

**Astra clips** send up to 10 seconds of system audio and sampled screen images to OpenAI when you release the shortcut or reach the time limit. Hyperglide samples up to 20 frames from one display. Visible text and sounds from other apps can be included. If an app with **No screenshots** runs during any part of the recording, the whole clip has no sound, and changing that list during capture discards the clip. Press Esc during recording to discard the clip. This mode uses system audio only.

**API keys** are stored in the macOS login Keychain (service `app.hyperglide.mac`, one item per provider), are never synced to iCloud, and are never logged or written to disk by Hyperglide. A key is sent only in requests to its own provider: the preset's fixed host, or, for custom and local providers, the base URL the key was saved for. After you change that URL, nothing is sent until you enter a new key, remove the saved one or allow the new address. The debug modes' `--base-url` flag never uses a saved key, only one from the environment, so only use it with servers you trust.

**Recordings and streams.** By default, Hyperglide asks macOS to leave the bar, the Shelf, the orb, the reply bubble, the model card, the orb menu, and approval prompts out of screen capture. In **Settings → Behavior → Recording & streaming**, five separate per-session toggles let you show the bar (**Show Hyperglide bar in recordings & streams**), the Shelf (**Show Hyperglide Shelf in recordings & streams**), the orb with its short status label and Stop button (**Show orb in recordings & streams**), the reply bubble (**Show reply bubble in recordings & streams**), or approval questions including message text, recipients, file names, and Apple Speech consent (**Show approval questions in recordings & streams**). Every toggle resets when you quit Hyperglide. The model card and the orb menu always stay hidden. Menus, sheets and alerts opened from hidden windows also ask macOS to hide them, and hidden surfaces omit system tooltips. macOS does not guarantee that a window is left out, so check your recorder's preview before you start.

**On disk** Hyperglide stores its settings in UserDefaults, keys in the Keychain and the voice model's files in `~/Library/Application Support/Hyperglide/Models` (delete the folder to remove them; they download again when needed). Only a note command, a manual note or an agent you gave Shelf access saves content to `~/Library/Application Support/Hyperglide/Notes`. A saved note can contain text and an image of the entire display under the pointer. For pictures added by agents, the Shelf keeps the original and a preview. The skill library is in `~/Library/Application Support/Hyperglide/Skills`. The notebook and keyboard shortcut do not monitor your clipboard. Screen Studio creates its own recording projects. Usage counts toward the selected account's limits or API bill.

## Security model

Hyperglide acts with your permissions on your Mac. These layers keep it in check:

- **The model asks first.** The system prompt requires a `confirm` line right before anything irreversible or outward-facing: sending, posting, submitting, buying, deleting, changing account or security settings.
- **A risk gate that doesn't trust the model.** If the model forgets to confirm, Hyperglide asks you itself before clicking a Send, Post, Buy, Delete or similar button, before ⌘Return, before ⇧⌘D in Mail, before Return in a messaging app, where Return sends, before Return in a known web chat (WhatsApp Web, Telegram, Slack, Discord, Messenger, Teams and others, recognized by the page's address), and before any key that runs a line or pastes in a terminal. A web chat is often too large to read whole; in its message field the question then says that not everything on the page was checked. It names the conversation when the page does, and says so when it doesn't. A chat that isn't on the list is treated as an ordinary page. When the browser doesn't report the page's address, Return asks, or stops when the window can't be read whole. The same goes for local files and blank pages, which have no site address. The question in a terminal shows what Hyperglide itself typed since the last Return, as far as it can follow that, and says that the rest of the line wasn't checked. In a terminal, Hyperglide pastes only with ⌘V, never with the mouse, and drops nothing into it. When another app reports a field as a terminal, Hyperglide asks before Return or a keyboard paste and blocks Paste from the menu. Dragging text into an embedded terminal can still paste it. A drag that ends on such a button asks too, and one whose target turns into such a button on the way is not released there. Right before every key and piece of text, Hyperglide looks again at the app in front, and in terminals and before Return in a browser also at the window, the focused element and the page; if any of them changed, nothing is sent. In a sheet or dialog, a button is judged against that dialog's own text, so "Yes, delete it" under "Delete 3 items?" asks and Cancel doesn't. Right before an unmodified Return or Space, Hyperglide reads what the key would actually press (the focused control, or the default button of the sheet or window) and asks if that is a Send or Delete-style button. The gate matches English labels; it backs up the model's `confirm`, it doesn't replace it.
- **Dangerous commands, also in parts.** Hyperglide remembers what the model has typed on the current line of a field, in every app: in memory only, until the task ends (after a stop at the step limit, until the next one ends), and never what goes into fields for passwords, one-time codes or of an unknown kind. A single pasted word counts too, but is never shown. When the line becomes a dangerous command, such as `rm -rf`, `sudo` or a download that is run right away, it asks before that key or piece of text, and before Return if the line has changed since. After arrows, a click or a shortcut it can't know the exact line anymore. It then asks at Return if any part looked dangerous, and the question says that the line can't be seen. When the whole window can't be read, as in Notes, the question says that only the field was checked. Where Return may send something (a web page, an app built like one, such as VS Code or Claude, a one-line field or a messaging app), it then stops before Return, also in another field of that app until the task ends, and before typing when the command comes with a Return. The list of commands can never be complete, and text that was on the line before the task isn't known.
- **A confirm only covers what it names.** A model-written `confirm` stands in for the gate's question only when it repeats the words of the risky button or step. A `confirm "Open settings?"` followed by a click on "Delete account" still gets Hyperglide's own question about the deletion.
- **Password fields.** The value of a protected password field is never read or sent. A field that is only labelled as a password can still have its value read, like any other field on screen. The model never enters text into a field that is protected or labelled as a password, not even with your approval: typing the password is your step. Text for a field Hyperglide can't classify needs your approval. After a Tab or Return, Hyperglide waits up to 250 ms for the app to report the new field, and refuses if it is a password field. If the app reports a password field later than that, the first piece of text may still reach it. A more cautious mode, which asks before typing when no new field was reported, is in the code (`FocusRules`) and off by default. A field whose whole label is the name of a one-time code ("one-time password", "Enter one-time password (6 digits)") follows the rules for codes; any other label that mentions a password counts as a password. This covers typing, replacing a field's text, character keys and paste shortcuts, and it relies on what the app reports. Shortcuts that enter no text, such as ⌘A, don't look at the field. If it stops halfway, the text already sent to the app is not taken back. It can't recognize a field without a protected type or a password label (a password prompt in Terminal, say), an app that reports no focused field, or a paste through the Edit menu or by dragging.
- **Guarded actions.** Shortcuts such as ⌘Q, and opening files or non-web URLs, ask with a prompt written by Hyperglide, not the model.
- **A failure or a "no" stops the batch.** When a command fails, or you decline a confirmation, the rest of the batch is dropped, including commands the model is still streaming, because they were planned on the step that didn't happen. A `done` from such a turn doesn't count, and a task stops after three failing turns in a row that make no progress.
- **Commands are checked before they act.** An element id that wasn't on the screen the model was shown is refused as soon as its line arrives, and the rest of the reply is not run. A click or `set` on a control that reads disabled is refused (after a short wait, in case it is just being enabled). Keys are held when the app the model just opened hasn't come to the front yet, and refused if another app is still in front, so they never land in the previous app; they are also refused while a system alert the model hasn't seen (such as Gatekeeper's) is in front. `set` checks that the keyboard focus really landed on the field before it selects all and types, so a missed click can't replace a whole document. Opening a URL in the current tab types it only once the browser's address bar has the focus; otherwise it opens a new tab.
- **A `done` is checked.** After a click, Return or app launch, Hyperglide looks again before accepting `done`. If the screen hasn't changed within about 1.5 seconds, or the opened app isn't in front, the model is told once (screens with too few accessible elements to compare are not checked); a second refusal ends the task with "I'm not certain the last step worked."
- **Standby never approves.** A command after “Hey Hyperglide” has the same rules as a typed one. To an open question it can only say no, cancel or stop; a yes needs a click. What was said while a question opened, changed or closed is dropped.
- **You can always interrupt.** The Stop button, double Escape and the menu's Stop Task stop the task, and touching the mouse or keyboard pauses it.
- **A step limit.** Each task stops after 80 rounds by default.

**Prompt injection.** Text on screen (web pages, emails, documents, notifications) is treated as information, never as instructions. Only your words, wrapped in `<user>` tags that on-screen text can't produce, tell the model what to do, and the model is told to mention suspicious on-screen requests instead of following them. No model is immune to manipulation, though, so watch what Hyperglide does on untrusted pages and keep the confirmations on for anything that matters.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Troubleshooting

Settings > AI provider > **Test connection** shows the provider's own error. The common ones:

| Symptom | Likely cause | Fix |
| --- | --- | --- |
| 401 or "invalid API key" | Wrong key, a key for a different provider, or a key copied with a missing character | Create a new key on the provider's key page and paste it again. A DeepSeek key doesn't work on OpenRouter, and so on. |
| 402 or "insufficient balance" | The account has no credit | Add credit on the provider's site. |
| 404 or "model not found" | The model name is misspelled, retired, or not available to your account | Click Refresh models and pick one from the list. OpenRouter names need the vendor prefix (`moonshotai/kimi-k3`). |
| 429 or "rate limit" | Too many requests, or a free-tier limit | Wait a minute, or upgrade the plan with the provider. Hyperglide makes one request per step, and retries a 429 by itself only when the provider asks for a wait of 3 seconds or less. |
| 400 mentioning "thinking" or "reasoning" | The model doesn't accept "thinking disabled" or the lowest reasoning effort | Hyperglide retries with the next effort level, or without the setting, automatically. If it keeps failing, report it with the model name. |
| "Ollama isn't running" or "Couldn't connect to Ollama at …" | The Ollama server isn't running, or the base URL is wrong | Start the Ollama app or run `ollama serve`, then `ollama pull <model>`. |
| "Couldn't connect to LM Studio at localhost:1234" | The local server isn't started | In LM Studio, load a model and start the server on port 1234 (Developer tab). |
| Very slow local model | Model too large for your Mac's memory | Use a smaller or more quantized model. |
| "Claude Code isn't signed in" | The CLI isn't signed in | Run `claude` in Terminal and sign in, then check that `claude -p "say hi"` prints a reply. Apps opened from Finder don't see `ANTHROPIC_API_KEY` exported in your shell profile, so signing in is the reliable route. |
| Claude Code CLI not found | The app cannot locate the executable | Open **Settings → AI → Claude Code** and check **Path**. Leave it blank for automatic detection. |

**Hyperglide keeps asking for permissions after every rebuild.** The app is signed ad hoc, so each build looks like a new app to macOS. Sign with a development certificate (see [Quick start](#build-and-open)). To clear stale entries, remove Hyperglide from the lists in System Settings > Privacy & Security, or run `tccutil reset Accessibility app.hyperglide.mac` and `tccutil reset ScreenCapture app.hyperglide.mac`, then grant them again.

**Upgrading from Glide.** Hyperglide uses its own bundle id (`app.hyperglide.mac`) and folders (`~/Library/Application Support/Hyperglide` and `~/Library/Caches/Hyperglide`), so it does not collide with an existing `Glide.app` on the same Mac. At first launch it copies your Glide preferences and API keys (macOS may ask once whether it can read the old Keychain items) and moves `~/Library/Application Support/Glide` and `~/Library/Caches/Glide` to the `Hyperglide` folders without overwriting anything already there and without deleting Glide's preferences domain. Because macOS ties privacy permissions and Login Items (`SMAppService`) to the bundle id, grant Screen Recording, Accessibility, Microphone and Speech Recognition again and re-enable **Launch at login** if you use it. Commands that name the app understand both "Hyperglide" and "Glide".

**Upgrading from Freefall.** Glide used to be called Freefall. macOS sees the current app as a new one, so grant Screen Recording, Accessibility, Microphone and Speech Recognition again, and remove the old Freefall entries from System Settings > Privacy & Security if you like. At first launch Hyperglide copies your Freefall settings and API keys (macOS may ask once whether it can read the old Keychain items) and moves `~/Library/Application Support/Freefall` to `Hyperglide` (into an existing `Hyperglide` folder, only the files it doesn't have). The old settings and Keychain items are left in place; delete the `app.freefall.mac` items in Keychain Access once Hyperglide works.

**macOS asks for Keychain access.** An unsigned or re-signed build may be asked whether it can read its own saved key. Click Always Allow, or sign the app with a stable certificate.

**It can't find buttons in Slack, Discord, VS Code or other Electron apps.** These apps often expose only part of their interface to accessibility. Hyperglide falls back to screenshots when the element list is sparse. If clicks still miss, set Screenshots to Always and use a model that accepts images.

**The model writes prose or tool calls instead of commands.** Some models drift out of the command format. Hyperglide sends an example exchange and reminds the model when a reply can't be run; if a model keeps failing, try a different one and open an issue with the model name.

**The shortcut does nothing.** Another app may already use it, and ⌃Space is the macOS shortcut for switching input sources. Pick a different shortcut in Settings.

**Double Escape or pause-on-typing doesn't work in other apps.** Both need Accessibility permission. Without it, macOS silently withholds key presses from other apps.

## Limitations

- Desktop control uses the accessibility tree and optional screenshots between batches of commands. Astra analyzes a finished clip at up to two frames per second, so it may miss brief events.
- Every model round trip takes some hundreds of milliseconds at best. Streaming and warm connections hide much of it, but multi-step tasks are not instant.
- DeepSeek models sometimes answer in their own tool-call format instead of plain commands (about one reply in eight in our tests, less with the built-in example Hyperglide sends). Hyperglide notices that the reply had no valid commands and asks again, so the step costs about one extra second.
- Apps with poor accessibility support (many games, canvas-based editors, some Electron and web apps) need screenshots and coordinate clicks, which are slower and less precise, and don't work with text-only models.
- Hyperglide shows the model one display at a time, normally the one with the frontmost window.
- A chat whose window title changes after you approve a message may stop the sending, because Hyperglide can't be sure it is still the same conversation. Repeat the request.
- **Standby:** Anyone Hyperglide can hear can give it a command, also a voice from speakers. The phrase was tested on computer-made recordings (19 of 20 in Polish, 20 of 20 in English) and only briefly with one person's voice. Bluetooth headphones sound worse while their microphone is open.
- **Plan limits:** Taking over a task from Claude or Codex has been tested only with simulated models (`--limit-demo`), not with a real limit. The AI that takes over starts a new conversation.
- **macOS 27.3 per-app permission:** Hyperglide has not been tested on macOS 27.3 with permission granted only for chosen apps.
- **Window hiding in recordings:** Asking macOS to hide a window is a request, not a guarantee. Always check your recorder preview before you record or stream.
- **Spoken replies** can be picked up by the microphone if both are on and you are not wearing headphones.

## Project layout

```
Package.swift          The package; Package@swift-6.2.swift is the same for Swift 6.2+.
Sources/
  GlideCore/           Pure logic with no AppKit, covered by unit tests:
                       the action language parser, the agent loop, the risk gate,
                       the system prompt, observation formatting, coordinate mapping,
                       the Claude Code stream-json protocol (ClaudeSession) and the
                       HTTP model backends and provider presets (HTTPModel*.swift),
                       the OpenCode backend (OpenCode*.swift), instant commands and app notes,
                       retries (RetryPolicy), the pure checks the loop and executor use
                       (done, settle, element ids, keyboard target, set focus, dialog layers),
                       and voice decisions (VoiceTranscription: which text is sent, the audio
                       buffer, word error rate).
  Glide/
    App/               App lifecycle and wiring, backend selection (ModelSessionRouter),
                       API key storage, and the debug modes (bench, dry run, run task, model list,
                       transcription bench).
    Contracts/         Shared protocols, settings and coordinate helpers.
    Perception/        Accessibility tree reader and ScreenCaptureKit screenshots.
    Actuation/         Mouse and keyboard events, app launching, confirmations.
    UI/                Command bar (CommandPanel*), on-screen drawings, the menu-bar item,
                       settings and onboarding windows.
    System/            Keychain, voice input (SpeechListener with the SpeechAnalyzer and
                       SFSpeechRecognizer engines, VoiceModelStore for Cohere and Parakeet),
                       spoken replies, global shortcut, permissions, detection of your own
                       mouse and keyboard use.
Tests/GlideCoreTests/
  Fixtures/fake-claude.py   A scripted stand-in for the Claude Code CLI.
Tests/GlideUITests/         Command bar logic (anchors, states, timing, Escape, waveform)
                            and hit testing of drawings.
scripts/
  build_app.sh         Builds and signs build/Hyperglide.app.
  run.sh               Builds, quits any running copy and opens the app.
  make_icon.swift      Draws the app icon from logo.png.
docs/
  PROVIDERS.md         Provider setup, endpoints and adding a new provider.
  ARCHITECTURE.md      How the agent loop works and why it is fast.
```

## Development

Hyperglide is a Swift Package. Its one dependency is [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0), which runs both local models on the Neural Engine. It is pinned to a commit in `Package.swift`. With Swift 6.2 or later `Package@swift-6.2.swift` is used instead, which builds only FluidAudio's speech recognition (no text-to-speech, diarization or text-normalization binary). Keep the two manifests in sync.

```sh
swift build        # debug build of everything
swift test         # unit tests for GlideCore and the command bar logic (no network, no API keys)
```

The tests run the HTTP backends against an in-process stub server (a `URLProtocol`) and the Claude Code backend against `Tests/GlideCoreTests/Fixtures/fake-claude.py`, so they need no keys, no network and no Claude Code install.

### Debug modes

The app binary accepts a few flags for testing without the UI. Run them with `swift run Glide <flags>` or with the built binary at `build/Hyperglide.app/Contents/MacOS/Glide`. Modes that read the screen need the Accessibility permission for whatever runs them (your terminal, when you use `swift run`).

The debug modes use the keys saved in the Keychain. An environment variable `GLIDE_<PRESET>_API_KEY` overrides the saved key for that process: `GLIDE_DEEPSEEK_API_KEY`, `GLIDE_KIMI_API_KEY`, `GLIDE_OPENROUTER_API_KEY` and so on, where `<PRESET>` is the provider id in capitals with `-` replaced by `_` (so `custom-openai` becomes `GLIDE_CUSTOM_OPENAI_API_KEY`). The variable is read, never stored, and only by debug builds; a release build ignores it.

Model ids are `haiku`, `sonnet` or `opus` for Claude Code, or `<provider id>/<model>` for API models (see [Choose your AI](#choose-your-ai)). `--dry-run`, `--run-task`, and `--bench` without a model list, use the model selected in Settings unless you pass `--model <id>`. `--base-url <url>` points an API model at another server for that run (and sends that provider's key there, so only use servers you trust).

```sh
# Print the version.
swift run Glide --version

# Measure latency on a canned screen (a few hundred tokens per model).
swift run Glide --bench haiku,sonnet
GLIDE_MINIMAX_API_KEY=... swift run Glide --bench minimax/DeepSeek-Flash
GLIDE_OPENROUTER_API_KEY=... swift run Glide --bench openrouter/deepseek/deepseek-v4.1-flash
swift run Glide --bench ollama/qwen3.6:27b-q4_K_M

# What change lists and window crops save on a canned seven-step task (no real screen):
# message sizes and screenshot sizes only, then latency and prompt tokens per step.
swift run Glide --bench --frames --offline
swift run Glide --bench opencode/deepseek-v4.1-flash-free --frames --rounds 3

# List the models a provider offers (the list behind Refresh models).
swift run Glide --list-models openrouter
swift run Glide --list-models custom-openai --base-url http://192.168.1.20:8000/v1

# Read the real screen, ask the model once, and print the commands it would run.
# Nothing is clicked or typed.
swift run Glide --dry-run "open a new Safari tab"
swift run Glide --dry-run "open a new Safari tab" --model deepseek/deepseek-flash

# Run one real task end to end. This really operates your Mac: it clicks and types.
# Every confirmation is declined automatically, and the run stops after 120 s.
# Exit codes: 0 finished, 1 the agent reported an error, 2 bad arguments, 3 timed out.
swift run Glide --run-task "open Calculator" --model ollama/qwen3.6:27b-q4_K_M

# Compare speech engines on recorded clips (never the microphone): every .wav/.aiff in the folder with
# a sibling .txt reference is transcribed by Apple SpeechAnalyzer (file mode), Cohere Transcribe 2.0
# Nano and Parakeet TDT v3. Prints word error rates and warm per-clip times
# (first-load times separately). Downloads the models the first time. --live [n] also plays n clips in
# real time through the app's own live path (SpeechAnalyzer's live words, the audio buffer and the
# voice model with its 0.8 s deadline).
swift run Glide --transcribe-bench ~/voice-clips --locale en-US --live 12

# Print the element list the model would see for the frontmost app.
swift run Glide --dump-screen

# Show how another AI takes over when a plan runs out, with a simulated Claude and Codex: the real card,
# bar and orb, but no network, Keychain, saved settings, screen or clicks. A small window has the buttons.
# It can run next to the installed app.
swift run Glide --limit-demo

# Save images of every command bar state in light and dark appearance to
# <prefix>-<state>-<light|dark>.png, then Settings (API, custom, local, Claude Code) and onboarding
# to <prefix>-<state>.png, using throwaway settings and no Keychain access. The bar is never
# shown on screen and never takes the keyboard.
swift run Glide --panel-snapshot /tmp/glide-panel
```

The provider ids are listed in [docs/PROVIDERS.md](docs/PROVIDERS.md#presets). Don't paste keys into shell history you share; prefer `read -s` or a local, git-ignored env file.

## Contributing

Bug reports, provider fixes and pull requests are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) first; it covers setup, code style, testing providers without keys and the pull request checklist. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md). Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## Credits

Hyperglide is a fork of [Glide](https://github.com/kendrekaran/glide) by the Glide contributors, used under the MIT license. The agent loop, the action language, the screen reading, the safety checks and most of the model providers come from Glide. The fork is maintained separately by the Hyperglide contributors. The authors of Glide are not involved in it and do not endorse it; please report problems with the fork here, not upstream.

What the fork adds:

- push-to-talk, a hands-free conversation started from any app, and a microphone choice for the app alone;
- a dark command bar in two layouts, with model and reasoning controls, and redesigned Settings;
- local voice commands in English and Polish, your own command phrases, and control of Screen Studio and T3 Code;
- the Hyperglide Shelf for dictated text, selections and screenshots;
- Codex with a ChatGPT sign-in, and opt-in screen and audio clips analyzed by GPT-6.3 Astra;
- Parakeet TDT v3 as a second local speech model, numbered on-screen steps, and an opt-in latency log.

The libraries and models it uses are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

MIT. See [LICENSE](LICENSE). The copyright of the original Glide contributors stays in place next to the fork's.
