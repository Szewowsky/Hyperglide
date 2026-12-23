# Contributing to Hyperglide

Thanks for helping. Bug reports, provider fixes, documentation and code are all welcome. By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md).

For security problems, don't open a public issue; see [SECURITY.md](SECURITY.md).

## Setup

You need macOS 14 or later and Xcode 16 or later, with Swift 6.0 or newer (or the matching command line tools, `xcode-select --install`); Xcode 26 (Swift 6.2) or later also builds the SpeechAnalyzer voice engine. The one third-party dependency is [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0), pinned to a commit in `Package.swift` and `Package@swift-6.2.swift` (keep the two manifests in sync), which runs the on-device voice model.

```sh
git clone <your fork> Hyperglide
cd Hyperglide
swift build
swift test
```

To run the app itself:

```sh
scripts/run.sh          # build, sign, quit any running copy, open build/Hyperglide.app
```

Sign the app with a development certificate (set `CODESIGN_IDENTITY`, or create a free Apple Development certificate in Xcode > Settings > Accounts). An ad hoc signature works, but macOS then asks for Accessibility and Screen Recording again after every rebuild.

## Where things live

- `Sources/GlideCore`: pure logic, no AppKit. The agent loop, the action language, the risk gate, the system prompt, observation formatting and the model backends (Claude Code CLI and HTTP). Everything here should be unit-testable.
- `Sources/Glide`: the macOS app. Perception (accessibility, screenshots), actuation (mouse, keyboard, apps), UI, voice, Keychain and wiring.
- `Tests/GlideCoreTests`: unit tests for GlideCore.
- `docs/ARCHITECTURE.md` explains how the pieces fit; `docs/PROVIDERS.md` covers providers and how to add one.

If logic can live in GlideCore behind a protocol, put it there so it can be tested.

## Code style

Match the code around you. In particular:

- Swift 6.0 (Xcode 16) or later in Swift 5 language mode, macOS 14 APIs (newer ones behind `#available`, and SDK-only ones behind `#if compiler(>=6.2)`), no third-party packages besides FluidAudio.
- Doc comments (`///`) on types and on anything non-obvious. Explain why, not what.
- Small, focused helpers over long functions.
- No force unwraps of runtime data (network responses, accessibility values, user input, settings). Force-unwrapping a literal URL in a preset is fine.
- UI-facing and agent-loop code runs on the main actor; slow work (accessibility IPC, encoding, network) runs off it.
- User-facing messages are short, plain English, and say what to do next.
- Never print, log or persist an API key, and never put one in an error message, a test or a fixture. `HTTPModelConfig` redacts its key in descriptions; keep it that way.

## Tests

```sh
swift test                                   # everything
swift test --filter HTTPModelSessionTests    # one test class
swift test --filter ActionParserTests/testClick
```

The test suite needs no network, no API keys and no Claude Code install:

- **HTTP providers** are tested against `StubServer` and `StubURLProtocol` in `Tests/GlideCoreTests/HTTPModelSessionTests.swift` (Anthropic and Ollama format). OpenAI-format requests and the preset tests (headers, auth, text-only models) are in `Tests/GlideCoreTests/HTTPModelOpenAITests.swift`. A test creates a stub, registers a response (a status, headers and a streamed body, split into chunks if you like), builds an `HTTPModelSession` with the stub's `URLSession`, and then asserts on the recorded requests (URL, headers, JSON body) and on the events the session delivered. Use this to cover a new provider's request format, auth header, streaming format and error bodies. Copy the shape of a real response from the provider's documentation and replace any identifiers; never record real keys.
- **Claude Code** is tested against `Tests/GlideCoreTests/Fixtures/fake-claude.py`, a scripted stand-in for the CLI (see the comment at the top of that file for its magic words).
- **The agent loop** is tested with the mocks in `AgentControllerMocks.swift`.

Add or update tests for every behavior change in GlideCore. App-side changes (perception, actuation, UI) are hard to unit-test; describe how you tested them by hand in the pull request.

## Testing with real providers

Tests must never call real APIs. To try a provider by hand, use the app or the debug modes. Keys come from the Keychain (save them in Settings) or from `GLIDE_<PRESET>_API_KEY` for one process (preset id in capitals, `-` replaced by `_`, for example `GLIDE_CUSTOM_OPENAI_API_KEY`). Model ids are `haiku`, `sonnet`, `opus` or `<provider id>/<model>`. `--dry-run`, `--run-task` and `--bench` without a list use the model selected in Settings unless you pass `--model <id>`; `--base-url <url>` points an API model at another server for that run and sends the provider's key there.

```sh
swift run Glide --version

# Latency on a canned screen, nothing on your Mac is touched.
GLIDE_DEEPSEEK_API_KEY=... swift run Glide --bench deepseek/deepseek-flash
swift run Glide --bench haiku          # Claude Code, uses your subscription

# The models a provider offers (the list behind Refresh models).
swift run Glide --list-models openrouter

# One real turn against your actual screen; commands are printed, not run.
swift run Glide --dry-run "open a new Safari tab" --model deepseek/deepseek-flash

# One real task end to end. This really clicks and types on your Mac. Confirmations are
# always declined and the run stops after 120 s (exit 0 finished, 1 error, 2 bad arguments, 3 timeout).
swift run Glide --run-task "open Calculator" --model ollama/qwen3.6:27b-q4_K_M

# What the model sees for the frontmost app.
swift run Glide --dump-screen

# Images of the command bar, Settings (API, custom, local, Claude Code) and onboarding,
# saved to <prefix>-<state>.png with throwaway settings and no Keychain access.
swift run Glide --panel-snapshot /tmp/glide-panel
```

`--dry-run`, `--run-task` and `--dump-screen` read the screen, so the process running them (your terminal, with `swift run`) needs the Accessibility permission; `--run-task` also needs it to click and type. Keep keys out of shared shell history and out of commits; `.env` and `*.key` files are git-ignored.

When you report latency, include the model id, the provider, your network and the `--bench` table.

## Pull requests

1. Open an issue first for large changes or new backends, so we can agree on the approach.
2. Keep pull requests focused: one fix or feature each.
3. Fill in the pull request template.

Checklist:

- [ ] `swift build` succeeds with no new warnings.
- [ ] `swift test` passes.
- [ ] New GlideCore behavior has tests; tests make no network calls and contain no real keys.
- [ ] No API key, token or personal data is printed, logged, committed or included in screenshots.
- [ ] Safety behavior (confirmations, risk gate, password fields) is unchanged, or the change is explained.
- [ ] README, `docs/` and `CHANGELOG.md` are updated if users or contributors would notice the change.
- [ ] App-side changes were tried in the running app; the PR says how.

## Releases

The version lives in `scripts/build_app.sh` (`VERSION` and `BUILD_NUMBER`, written into `Info.plist`) and `CHANGELOG.md` (`## X.Y.Z - YYYY-MM-DD`). Outside an app bundle, `--version` prints `dev`. Maintainers tag releases as `vX.Y.Z`.

### Building and notarizing a release DMG

Release packaging requires an Apple Silicon Mac (Xcode 26+ / Swift 6.2+), a valid **"Developer ID Application"** certificate in the login keychain, and an `xcrun notarytool` keychain profile (`NOTARY_PROFILE`, defaulting to `hyperglide-notary`, configured once via `xcrun notarytool store-credentials`). CI runs build and tests only - it holds no signing secrets and publishes no release artifacts.

1. Update `VERSION`, `BUILD_NUMBER`, and `CHANGELOG.md`, then verify `swift test` passes (`VersionConsistencyTests` and `BuildScriptsTests` check version consistency and script preconditions).
2. Run a local dry run first (builds `arm64`, signs with Hardened Runtime and `scripts/Hyperglide.entitlements`, assembles `Hyperglide-<version>-arm64.dmg` with `Hyperglide.app`, `Applications` symlink, `LICENSE`, and `THIRD_PARTY_NOTICES.md`, signs the DMG, and writes `.sha256` without contacting Apple):

   ```sh
   scripts/release_dmg.sh
   ```

   Artifacts are written outside the repository to `~/Library/Developer/Hyperglide/release` (override with `RELEASE_DIR`).
3. When ready to submit to Apple, run with `--notarize` (validates the keychain profile before building, notarizes and staples both the app and DMG, verifies Gatekeeper with `spctl`, and copies the final DMG to `~/Downloads`):

   ```sh
   scripts/release_dmg.sh --notarize
   ```

4. Tag the release commit (`git tag vX.Y.Z`) and upload the notarized `Hyperglide-<version>-arm64.dmg` and its SHA-256 checksum to the repository's **Releases** tab.
5. Tell installed copies about it: download the DMG from the release, compare its SHA-256, then write `updates/preview.json` and push it to `main` last. The script reads version and build from the DMG, refuses one that isn't notarized or whose build isn't greater than the current file's, and sends nothing (options at the top of the file):

   ```sh
   python3 scripts/update_manifest.py <the DMG> --name "0.6.0 Preview 8" --url <DMG address> --release-url <release page> \
       --pl "..." --pl "..." --en "..." --en "..."
   ```

The OpenRouter preset sends `HTTP-Referer: https://github.com/Szewowsky/hyperglide` and `X-Title: Hyperglide` (`Sources/GlideCore/HTTPModelConfig.swift`, asserted in `HTTPModelOpenAITests.swift`). If the repository lives at another URL, change the header and its tests to match before a release.
