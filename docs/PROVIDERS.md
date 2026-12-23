# Providers

Hyperglide can drive the Mac with any of the providers below. This page has the details: where to get a key, which endpoint and headers Hyperglide uses, how models are named, how to use custom and local servers, and how to add a new provider in code.

Choose **Settings → AI → Add provider** to configure a service. **Refresh models** requests its current model list. Ollama and LM Studio require a model in the current server list. For other APIs, if the list returns 404, enter a known ID in **Custom model** and click **Use**. If the service denies access, check your key and account permissions before trying again.

## How Hyperglide talks to models

There are six backends.

| Backend | Wire format | Endpoint Hyperglide calls | Used by |
| --- | --- | --- | --- |
| `codex` | JSON-RPC to the local Codex CLI | `codex app-server` over stdio | Codex (ChatGPT sign-in) |
| Claude Code | Claude Code CLI, `stream-json` over stdin/stdout | none (a local process) | Claude Code |
| `anthropicAPI` | Anthropic Messages API, streamed with server-sent events | `{base URL}/v1/messages` | MiniMax, DeepSeek, Kimi, OpenRouter, Anthropic API, custom Anthropic-compatible |
| `openAI` | OpenAI Chat Completions, streamed with server-sent events | `{base URL}/chat/completions` | OpenAI, Gemini, Groq, LM Studio, custom OpenAI-compatible |
| `ollama` | Ollama's native API, streamed as NDJSON | `{base URL}/api/chat` | Ollama |
| `openCode` | A local `opencode serve` process: REST to start a turn, server-sent events for the reply | `http://127.0.0.1:<random port>` | OpenCode |

For the Anthropic format, a base URL that already ends in `/v1` or `/v1/messages` is accepted as is. For the OpenAI format, the base URL is the part before `/chat/completions` and normally ends in `/v1`.

Every API model has an id of the form `<preset id>/<model>`: the preset id from the table below plus the model name shown in Settings. The debug modes (`--bench`, `--dry-run`, `--run-task`, `--model`) and saved settings use it; the command bar doesn't show it (its menu lists the model name under the provider, and the menu's label shows a short name, without a trailing `-free` or `:free`). The id is split at the first slash, so `openrouter/deepseek/deepseek-v4.1-flash` means preset `openrouter`, model `deepseek/deepseek-v4.1-flash`.

What every backend sends: a short system prompt that teaches the action language, one example exchange, and the conversation so far (each user turn holds a `<screen>` block, sometimes a screenshot, and your words). Hyperglide asks the model not to "think" where the API allows it, because thinking adds seconds before the first action: Anthropic-format requests send `thinking: {"type": "disabled"}` for most models (Claude Sonnet 5.5 gets `between_tools` instead, and Claude Opus 5.5, Claude Sonnet 5.6 and Claude Opus 5.6, which can't turn thinking off, get `output_config: {"effort": "low"}`), and OpenAI-format presets send the lowest `reasoning_effort` the provider accepts (`low` for OpenAI and Groq; for Gemini, the lowest level each model family takes, see below). If the server answers 400 to the thinking setting, Hyperglide retries the turn without it and remembers that for the model.

A rejected `reasoning_effort` steps down a ladder instead of being dropped at once: `none`, then `minimal`, then `low`, and only a rejected `low` (or a value not on the ladder) leaves the field out. A model that can only think then reasons at its lowest level rather than its slower default. When the error says the parameter itself is unknown ("Unrecognized request argument", "Unsupported parameter", "Unknown name", "Extra inputs are not permitted"), the field is dropped at once, since any value would be rejected. The level a model settles on is remembered in memory and in UserDefaults, keyed by the base URL (scheme, host, port and path only, never credentials or a query string) and the model name, so the next launch starts there; no key is stored with it.

**Retries.** A request that fails for a passing reason before any text has streamed is sent again: at once after a dropped pooled connection, and after about 400 ms and then 1200 ms for connection or TLS setup failures, HTTP 500, 502, 503, 504 and 529 (also when reported inside the stream, like Anthropic's `overloaded_error`) and a stream cut off before its end. A 429 is retried only when its `Retry-After` asks for 3 seconds or less. There are at most two retries, and none starts more than 6 seconds after the first attempt. Auth, billing and other 4xx errors, timeouts and being offline are never retried, a local server that refuses the connection isn't either (it isn't running), and nothing is resent once text has arrived or the reply has finished, because a command from it may already have run. **Test connection** in Settings never retries, so it shows the first error as it is.

Some models can't read images. A preset lists them as text-only (the DeepSeek models, OpenRouter's default DeepSeek model, Groq's gpt-oss models); for those, Hyperglide replaces screenshots with a short note and the model works from the element list alone. The per-provider **Image input** setting overrides this: Automatic follows the preset's list, On sends screenshots even to a model marked text-only, and Off never sends them.

## Presets

| Id | Title | Backend | Base URL | Auth header | Default model | Suggested models |
| --- | --- | --- | --- | --- | --- | --- |
| `codex` | Codex (ChatGPT sign-in) | `codex` | local CLI | **Sign in with ChatGPT** | `gpt-6.3-astra` | Refresh models queries `model/list` |
| `opencode` | OpenCode | `openCode` | a local server Hyperglide starts | Basic auth with a random password | `deepseek-v4.1-flash-free` | `deepseek-v4.1-flash-free`, `mimo-v2.6-flash-free`, `nemotron-3.5-super-vl-free`, `hy4-flash-free`, listed with `opencode models` |
| `minimax` | MiniMax | `anthropicAPI` | `https://api.minimax.io/anthropic` | `x-api-key` | `DeepSeek-Flash` | `DeepSeek-Flash`, `MiniMax-M3.1-Flash`, `MiniMax-M3` |
| `deepseek` | DeepSeek | `anthropicAPI` | `https://api.deepseek.com/anthropic` | `x-api-key` | `deepseek-flash` | `deepseek-flash`, `deepseek-v4-pro` |
| `kimi` | Kimi (Moonshot) | `anthropicAPI` | `https://api.moonshot.ai/anthropic` | `Authorization: Bearer` | `kimi-k2.7-code-highspeed` | `kimi-k2.7-code-highspeed`, `kimi-k3`, `kimi-k2.6` |
| `openrouter` | OpenRouter | `anthropicAPI` | `https://openrouter.ai/api` | `Authorization: Bearer` | `deepseek/deepseek-v4.1-flash` | `deepseek/deepseek-v4.1-flash`, `moonshotai/kimi-k3`, `openai/gpt-5.4-mini`, `anthropic/claude-haiku-5.5` |
| `anthropic` | Anthropic API | `anthropicAPI` | `https://api.anthropic.com` | `x-api-key` | `claude-haiku-5-5` | `claude-haiku-5-5`, `claude-sonnet-5-6`, `claude-opus-5-6` |
| `openai` | OpenAI | `openAI` | `https://api.openai.com/v1` | `Authorization: Bearer` | `gpt-5.4-mini` | `gpt-5.4-mini`, `gpt-5.4-nano`, `gpt-6.3-astra` |
| `gemini` | Google Gemini | `openAI` | `https://generativelanguage.googleapis.com/v1beta/openai` | `Authorization: Bearer` | `gemini-3.8-flash` | `gemini-3.8-flash`, `gemini-3.5-flash-lite`, `gemini-4-hydrogen` |
| `groq` | Groq | `openAI` | `https://api.groq.com/openai/v1` | `Authorization: Bearer` | `openai/gpt-oss-120b` | `openai/gpt-oss-120b`, `openai/gpt-oss-20b`, `meta-models/muse-spark-open` |
| `ollama` | Ollama (local) | `ollama` | `http://localhost:11434` | none | `qwen3.6:27b-q4_K_M` | listed from the server |
| `lmstudio` | LM Studio (local) | `openAI` | `http://localhost:1234/v1` | optional Bearer key | choose from the server list | listed from the server |
| `custom` | Other Anthropic-compatible API | `anthropicAPI` | you enter it | `x-api-key` and `Authorization: Bearer` | you enter it | |
| `custom-openai` | Other OpenAI-compatible API | `openAI` | you enter it | `Authorization: Bearer` (key optional on this Mac or the local network, required elsewhere) | you enter it | |

All Anthropic-format requests also carry `anthropic-version`. Anthropic's own API (`*.anthropic.com`) only ever receives `x-api-key`, whatever the preset says. OpenAI-format requests always use `Authorization: Bearer`. Keys are trimmed of whitespace before they are sent. A key goes only to its preset's own host, or, for custom and local presets, to the base URL saved in Settings; if you change that base URL, the saved key goes to the new server. The debug modes' `--base-url` flag also sends the provider's key to the URL you pass.

## Per provider

### Claude Code

Not an API preset: Hyperglide starts your local `claude` CLI and talks to it over stdin and stdout. It uses whatever the CLI is signed in with, normally a Claude Pro or Max subscription.

1. Install Claude Code and run `claude` in Terminal once to sign in.
2. In **Settings → AI**, open Claude Code. Leave the CLI path empty for automatic detection or enter the path of the executable you want to use.
3. If you entered a path, choose **Re-check** to run that executable. Only use a trusted installation. Check the result and choose a model. If the CLI reports no session, sign in through Claude Code outside Hyperglide and check again.

Hyperglide checks `~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin` and your `PATH`. It asks a login shell as a last resort. When you select an installation explicitly, Hyperglide checks that executable with `--version` before running `auth status`. For a new selection, the CLI must return a version number such as `2.1.337` or `2.1.337 (Claude Code)` and a successful JSON response with `loggedIn` set to `true`. If the CLI only prints a text status, update Claude Code and choose **Re-check**. The change takes effect when you save or use the configuration.

### OpenCode

Hyperglide starts a local [OpenCode](https://opencode.ai) server. OpenCode handles sign-ins and forwards requests to your model provider. Check the provider's current charges and limits. A model name ending in `-free` does not guarantee free access.

1. [Install OpenCode](https://opencode.ai/download) and sign in to the required provider in OpenCode.
2. In **Settings → AI**, open OpenCode and choose **Refresh models**. Select a model. **Test connection** sends a short prompt to that provider and may incur a charge. The test uses a separate conversation.

How it works:

- Hyperglide finds `opencode` in `~/.opencode/bin`, Homebrew, `/usr/local/bin`, `~/.local/bin`, npm and bun folders, the OpenCode desktop app, or through a login shell.
- Hyperglide starts `opencode serve --hostname 127.0.0.1 --port 0 --pure` with a random password and stops it when the app quits. If the app crashes, the next launch of the server checks the recorded process identity before stopping an orphan. Older records with just a process number are insufficient for this check.
- Hyperglide supplies an empty configuration folder, disables external plugins, project configuration and automatic updates, and requires approval for the `read` tool. Hyperglide rejects every such request and aborts the turn if it cannot deliver the rejection. All other OpenCode tools are disabled.
- Each turn is `POST /session/{id}/prompt_async`; the reply streams from `GET /event`, and Hyperglide runs each command as its line arrives, as with the other backends. `interrupt` calls `/session/{id}/abort`.
- **Refresh models** runs `opencode models`. Short names such as `deepseek-v4.1-flash-free` use OpenCode's own provider. Nested names keep the provider prefix, as in `opencode/team/model`. A name such as `github-copilot/gpt-5.4-mini` selects that provider in OpenCode.
- DeepSeek models sometimes write commands as DeepSeek's tool-call markup; Hyperglide reads the command out of that markup.

If OpenCode reports a limit or starts retrying, Hyperglide stops the turn and shows a message. Models marked as text only receive no screenshots.

### MiniMax

- Key: [platform.minimax.io](https://platform.minimax.io).
- MiniMax hosts its own models and DeepSeek Flash. `DeepSeek-Flash` on MiniMax is the fastest configuration we have measured, about 0.8 to 1.3 s from instruction to first action.
- Mainland China accounts: pick "Other Anthropic-compatible API" and enter `https://api.minimaxi.com/anthropic` as the base URL.

### DeepSeek

- Key: [platform.deepseek.com/api_keys](https://platform.deepseek.com/api_keys).
- Anthropic-compatible endpoint `https://api.deepseek.com/anthropic`. Hyperglide sends the key as `x-api-key`; DeepSeek also accepts `Authorization: Bearer`.
- Thinking can be turned off (`thinking: {"type": "disabled"}`), which Hyperglide does.
- Hyperglide treats `deepseek-flash` and `deepseek-v4-pro` as text only: they get the element list but no screenshots.
- Models list: `GET https://api.deepseek.com/models` with `Authorization: Bearer <key>` (OpenAI format).
- The same endpoint serves users in China.

### Kimi (Moonshot)

- Key: [platform.moonshot.ai/console/api-keys](https://platform.moonshot.ai/console/api-keys).
- Anthropic-compatible endpoint `https://api.moonshot.ai/anthropic`, authenticated with `Authorization: Bearer`.
- Some Kimi coding models reject "thinking disabled" with a 400. Hyperglide detects that, retries without the setting, and remembers it for the model.
- Models list: `GET https://api.moonshot.ai/v1/models` with `Authorization: Bearer <key>`.
- Mainland China: keys from platform.moonshot.cn work only with `https://api.moonshot.cn/anthropic`. Pick "Other Anthropic-compatible API" and enter that base URL.

### OpenRouter

- Key: [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys).
- Hyperglide uses OpenRouter's Anthropic-compatible Messages endpoint, `POST https://openrouter.ai/api/v1/messages`, with `Authorization: Bearer`. It also sends the optional attribution headers `HTTP-Referer: https://github.com/Szewowsky/hyperglide` and `X-Title: Hyperglide`.
- Model names include the vendor: `deepseek/deepseek-v4.1-flash`, `moonshotai/kimi-k3`, `openai/gpt-5.4-mini`, `anthropic/claude-haiku-5.5`. The full Hyperglide model id adds the preset in front, `openrouter/deepseek/deepseek-v4.1-flash`, for `--bench`, `--dry-run` and `--model`.
- Models list: `GET https://openrouter.ai/api/v1/models` (public, no key needed).
- OpenRouter routes your request to the model's vendor, so that vendor also receives the screen data.
- The default `deepseek/deepseek-v4.1-flash` is treated as text only (no screenshots). Pick a vision model, such as `moonshotai/kimi-k3`, if you need screenshots.

### Anthropic API

- Key: [platform.claude.com/settings/keys](https://platform.claude.com/settings/keys).
- Endpoint `https://api.anthropic.com/v1/messages`. Hyperglide sends the key only as `x-api-key` and never sends an `Authorization` header to anthropic.com.
- Prompt caching (`cache_control`) is turned on automatically for anthropic.com hosts; other hosts cache on their own or don't accept it.
- Thinking: most models get `thinking: {"type": "disabled"}`. Claude Sonnet 5.5 rejects that and gets `thinking: {"type": "between_tools"}`; Claude Opus 5.5, Claude Sonnet 5.6 and Claude Opus 5.6 can't turn thinking off, so they get no `thinking` field and `output_config: {"effort": "low"}` (which also raises the output limit to leave room for reasoning). These models are recognized by `sonnet-5-5`, `opus-5-5`, `sonnet-5-6` and `opus-5-6` in the id, with dots treated like hyphens (so OpenRouter's dotted ids match too).
- Claude 5.5 models reject non-default temperatures, so Hyperglide leaves temperature unset.
- Opus 5.6 requires 30-day data retention. If the built-in `anthropic` preset gets an HTTP 400 data-retention refusal for Opus 5.6 during use, Hyperglide shows the reason and permanently switches the saved selection to `claude-opus-5-5` (without being overwritten by the one-time 5.5 → 5.6 migration on restart). **Test connection** in Settings rejects Opus 5.6 with the same reason and points to Opus 5.5. OpenRouter and custom endpoints are unaffected.

### OpenAI

- Key: [platform.openai.com/api-keys](https://platform.openai.com/api-keys).
- Chat Completions at `https://api.openai.com/v1/chat/completions`, `Authorization: Bearer`.
- Hyperglide sends `max_completion_tokens`, not `max_tokens`, because OpenAI's reasoning models reject `max_tokens`, and `reasoning_effort: low`.

### Google Gemini

- Key: [aistudio.google.com/apikey](https://aistudio.google.com/apikey).
- Gemini's OpenAI-compatible endpoint, `https://generativelanguage.googleapis.com/v1beta/openai/chat/completions`, with `Authorization: Bearer <key>`.
- Hyperglide asks Gemini to answer with as little thinking as the model allows. Gemini 2.x Flash gets `reasoning_effort: none`; models that only work in thinking mode start at the lowest level they accept (`low` for Gemini 4 and Gemini 3.8 Flash and later, `minimal` for other Gemini 3 Flash models), so the first request isn't rejected. Other models start at `none` and step down the ladder above if Gemini rejects it.

### Groq

- Key: [console.groq.com/keys](https://console.groq.com/keys).
- `https://api.groq.com/openai/v1/chat/completions`, `Authorization: Bearer`.
- The `gpt-oss` models are text only. They work from the element list and can't use screenshots, so they struggle in apps with poor accessibility support.

### Ollama (local)

1. Install [Ollama](https://ollama.com) and start it (the menu-bar app, or `ollama serve`).
2. Pull a chat model, for example with `ollama pull qwen3.6:27b-q4_K_M`. Vision-capable models can use screenshots.
3. In **Settings → AI**, open Ollama and check the server address. Choose **Refresh models** to read `GET /api/tags`, then pick one of the returned models. A name without a tag matches `:latest`.

If a suggested model is missing, choose an installed model or pull the one you want in Ollama and refresh the list. You can switch between models in that list without refreshing. Changing the server address clears the list.

Hyperglide uses Ollama's native `/api/chat` endpoint, sets a larger context window (`num_ctx` 16384) than Ollama's default, keeps the model loaded for 30 minutes after a request, and compacts older screens in the history so long tasks fit. To use Ollama on another machine, change the base URL; remember that the screen data then leaves your Mac.

### LM Studio (local)

1. Install [LM Studio](https://lmstudio.ai), download a model and load it.
2. Start the local server (Developer tab). The default address is `http://localhost:1234`.
3. In **Settings → AI**, open LM Studio. Enter a key if the server requires one. Choose **Refresh models** to read `GET /v1/models`.

The list shows which models the server advertises. A listed model may still need loading in LM Studio. **Test connection** sends a short request to check that the model answers. This test is optional. If the list is empty, load a model in LM Studio and refresh. If the server is unreachable, check its address and start it.

## Custom endpoints

Use a custom preset for any other hosted service, a self-hosted gateway (LiteLLM, vLLM, a corporate proxy) or a regional endpoint.

**Anthropic-compatible** (`custom`): the server implements `POST /v1/messages` with Anthropic's request and streaming event format. Enter the base URL without `/v1/messages`, for example `https://api.example.com/anthropic`. Hyperglide sends the key both as `x-api-key` and as `Authorization: Bearer`, so either style of server accepts it. A key is required.

**OpenAI-compatible** (`custom-openai`): the server implements `POST /chat/completions` with OpenAI's streaming chunk format. Enter the base URL up to and including the version segment, for example `http://192.168.1.20:8000/v1`. The key is sent as `Authorization: Bearer`. It is optional for servers on this Mac or your local network (localhost, `*.local`, `*.lan`, 192.168.x.x, 10.x.x.x and so on) and required for any other host.

For either format, enter the URL of the server and its API path, such as `https://gateway.example/v1`. Omit usernames, passwords, query parameters and fragments. Use the protected key field for the API key. Type the model ID exactly as the server expects it or choose **Refresh models**.

### China endpoints

| Provider | Global | Mainland China |
| --- | --- | --- |
| Kimi (Moonshot) | `https://api.moonshot.ai/anthropic` | `https://api.moonshot.cn/anthropic` |
| MiniMax | `https://api.minimax.io/anthropic` | `https://api.minimaxi.com/anthropic` |
| DeepSeek | `https://api.deepseek.com/anthropic` | same |

The Kimi and MiniMax presets use the global endpoints. For a China endpoint, pick "Other Anthropic-compatible API" and enter the base URL from this table. Keys are tied to the platform that issued them: a key from the China platform only works on the China endpoint, and the other way round.

## Managing connections

Settings and the model menu share the list of visible connections. A saved configuration, a detected CLI and a confirmed sign-in tell you different things. If Hyperglide only remembers a model you used in an older version, it marks the connection as unchecked. If you saved only a server address, choose **Configure** under that service in the model menu to select a model.

You can hide an inactive connection without removing its key or changing its account. To restore it, choose **Restore** in **Add provider**. Saving or using the connection also brings it back. If another window saves a change while you are editing, Hyperglide keeps your draft and prevents it from overwriting the newer configuration.

### Switching models

In either command bar, open the model menu. **Add provider** shows the full catalog. **Manage connections** shows saved and detected services. If Codex was active when you quit, Hyperglide checks the saved session by itself when it starts. If there is no connection yet, it tries a few more times, then again when you open the bar or give a command. If you need to verify the account, choose **Check account** under Codex. The quick check never asks Codex to refresh its token. You can cancel it without changing your selection.

Choosing Ollama, LM Studio or OpenCode checks that the selected model still appears in the service’s list. The check runs on request and does not send a test prompt.

Finish or stop any running task, including a paused one, and wait for an Astra Clip to finish before switching models. Changing models leaves clip consent untouched. If a setup problem blocks a request, fix it in the provider details, check the text in the bar and send it yourself. A newer draft takes precedence. After changing accounts, start with a fresh request.

## Keys

Type or replace a key in the provider's details. **Save** keeps the current model active. **Use model** saves the draft and switches to the selected model. For the active provider, **Save & use** applies the changes. If you leave with unsaved edits, you can discard them or return to editing.

**Test connection** and **Refresh models** can send the draft key to the displayed server before you save. Check the destination first. The optional test sends a short prompt without screenshots or chat history. Your provider may charge for it. Codex CLI can add its own global instructions.

- Saved in the macOS login Keychain, service `app.hyperglide.mac`, one generic-password item per preset id (`minimax`, `deepseek`, `openrouter`, …). Never synced to iCloud.
- Each key belongs to one address: provider, scheme, host and port, stored in the same Keychain item and written in the same call. Every read names the address it is for. A key saved for another address is never sent, and neither is the request, until you enter a new key, remove the saved one or allow the new address in Settings. A key from 0.5.1 gets the address the provider had when 0.6.0 first started; if that isn't known, Settings asks you to confirm it.
- A key and its address can't be changed while a task is running on that connection.
- If the Keychain refuses access, Settings says so instead of reporting a missing key. **Try again** asks at once.
- Cached in memory after the first read, so turns never wait on the Keychain.
- Never logged, printed or written anywhere else. `HTTPModelConfig`'s description and reflection redact the key, and error messages are tested not to contain it.
- Debug builds only (`swift run`): if `GLIDE_<PRESET>_API_KEY` is set in the process environment, it overrides the Keychain key for that process, and Settings shows that it is in use instead of the key field. `<PRESET>` is the preset id in capitals with `-` replaced by `_`. It is only used for the address the provider had when the app started: after you enter another base URL, restart the app to use it there. Release builds ignore the variable. Hyperglide never writes the variable anywhere.

| Preset | Environment variable |
| --- | --- |
| `minimax` | `GLIDE_MINIMAX_API_KEY` |
| `deepseek` | `GLIDE_DEEPSEEK_API_KEY` |
| `kimi` | `GLIDE_KIMI_API_KEY` |
| `openrouter` | `GLIDE_OPENROUTER_API_KEY` |
| `anthropic` | `GLIDE_ANTHROPIC_API_KEY` |
| `openai` | `GLIDE_OPENAI_API_KEY` |
| `gemini` | `GLIDE_GEMINI_API_KEY` |
| `groq` | `GLIDE_GROQ_API_KEY` |
| `lmstudio` | `GLIDE_LMSTUDIO_API_KEY` (optional) |
| `custom` | `GLIDE_CUSTOM_API_KEY` |
| `custom-openai` | `GLIDE_CUSTOM_OPENAI_API_KEY` |

Ollama doesn't use a key.

Choose **Remove key** and confirm. You can still undo the removal until you save the configuration. Removing the active provider's key leaves the model selected. If that model needs a key, Hyperglide asks for one before sending another request. A debug override set through `GLIDE_<PRESET>_API_KEY` must be unset in the environment.

## Adding a provider

Most new providers need only a preset, because they speak the Anthropic or OpenAI format.

1. **Add a preset** in `Sources/GlideCore/HTTPModelConfig.swift`: a `static let` on `ModelPreset` with its id (lowercase, stable: it is the Keychain account and part of saved model ids), title, backend, base URL, default model, suggested models, whether it needs a key, the key page URL and a one-sentence `setupNote` for Settings. Add it to `ModelPreset.all` in the order it should appear in Settings.
2. **Set the auth and headers.** For Anthropic-format presets choose `apiKeyHeader` (`.xAPIKey`, `.bearer` or `.both`); OpenAI-format presets always use Bearer. Put fixed extra headers in `extraHeaders`. Make sure the key is never sent to any other host.
3. **Describe the quirks in the preset.** `reasoningEffort` for OpenAI-format providers, `textOnlyModels` for models that can't read images, `modelsURL` if the models list isn't at the usual place, `allowsCustomBaseURL` and `isLocal` for local servers. Prefer these fields over host checks scattered through the code. Also add the provider's host to `HTTPModelConfig.providerName`, so error messages name the provider ("Add your X API key") instead of showing the raw host name.
4. **Add tests** in `Tests/GlideCoreTests/HTTPModelSessionTests.swift` (Anthropic and Ollama format, `StubServer`) or `Tests/GlideCoreTests/HTTPModelOpenAITests.swift` (OpenAI format and preset tests, such as OpenRouter's headers). Use the stub server (`StubServer` / `StubURLProtocol`) to assert the request URL, headers and body, and to feed a recorded streaming response through the decoder. Tests must never make network calls or contain real keys.
5. **Document it**: a row in the README's "Choose your AI" table, the tables on this page (presets and environment variables), the provider list in `.github/ISSUE_TEMPLATE/bug_report.md`, and a line in `CHANGELOG.md`.

If the provider speaks neither format, it needs a new `ModelBackend` case, a request builder and a stream decoder in `HTTPModelWire.swift`, and error mapping in `HTTPModelErrors.swift`. Open an issue first to discuss it.
