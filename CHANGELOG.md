# Changelog

All notable changes to Hyperglide, and to Glide before the fork took its own name, are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/).

## 0.6.0 - Unreleased

This version is being delivered as a series of Preview builds for testing.

### Preview 11 - 2026-12-29 (build 45)

DMG with Developer ID signature and Apple notarization for Apple Silicon (macOS 14+). Update from Preview 8 or newer in **Settings → Behavior → Updates → Check Now**. If you use Preview 7.1 or earlier, download and install Preview 11 manually.

#### Added

- **Tasks from T3 Code.** Connect **T3 Code** in **Settings → Agents** and enable **Tasks**. Each task runs in one chosen non-browser app from **Allowed apps**.
- **Card, agent, and Hyperglide model.** The T3 card is for you (state, steps, optional preview depending on settings and permissions, or steps only with **No screenshots**). The agent gets task progress details without the screen or answer. It receives the answer only after you choose **Pass to agent** and confirm sending in T3 Code. Hyperglide's own AI model reads the target app's screen and text. **Stop** ends work, and **Show result** wakes a sleeping thread by asking T3 to send a short message (recovery after closing a thread is not guaranteed).
- **Remote access.** Enable it for one hour, eight hours, or until turned off once **Tasks**, a checked allowed app, a ready AI model, and macOS Accessibility access are met. While remote access is on, tasks can start without asking again.
- **Connections and separate consent.** **Shelf**, **Skills**, and **Tasks** start off. Persistent T3 setup uses **Remember connection**, a key pasted as a variable value with **Secret** enabled under **All projects**, and a code card. It covers all current and future T3 projects on this Mac. Standalone Claude Code and Codex use one-time connections. **Disconnect** ends access immediately.
- **Local Skills library.** Open **Skills** from the orb menu or **Settings → Commands → Skills library** to create, import, compare (**Side by side** or **Line by line**), export, and delete skill folders containing `SKILL.md` without running scripts. Skills can be shared with an agent to propose changes.
- **No screenshots.** **Settings → Behavior → No screenshots** omits chosen apps from new screenshots (tasks, Shelf, cards).

#### Changed

- **Task boundaries.** Tasks are meant to stop before sending, buying, deleting, publishing, overwriting, or entering a password, and may miss an unlabeled button. Mouse movement, key presses, or screen lock also end the task. **Always off limits** blocks browsers, terminals, Finder, System Settings, password managers, and agent apps.
- **Terminals and chats.** Hyperglide asks for approval before pasting and before pressing Return in terminals, including Rex and Herdr. T3 Code and Claude chats stop before Return.
- **Cues and voice.** Sketch and pen arrows look more hand-drawn, and voice transitions preserve quiet starts.

#### Fixed

- Improved handling of on-screen text and Shelf requests.
- Improved click recognition in Calculator.
- Folder import skips macOS metadata files, and Settings asks macOS to exclude its window from capture when **Agents** is present.

#### Known limits

- One phone task in Calculator was checked, and the card stayed without an image throughout. Other apps, image cards, and full live media protection are not yet verified.
- **Remote access** turns off on every Hyperglide or Mac restart, requires turning off **Ask before every external change** (also affects your own tasks), and keeps the screen awake without changing lock settings.
- If a protected app runs during any part of a recording, the entire Astra clip has no audio. Changing the list during recording discards the clip. The app's text can still reach the selected AI model.
- Tasks require **Claude Code 2.1.358+** in **T3 Code**. Hyperglide itself still cannot run skills.
- The first T3 thread after updating may once show an MCP start error (**Restart agent session** resolves it).

### Preview 10 - 2026-12-25 (build 39)

#### Added

- **Another AI can finish when your plan runs out:** Claude and Codex plans have usage limits. When one runs out in the middle of a task, Hyperglide asks whether another AI you have connected should finish it. The card names that AI and its model, says when your plan is back and what the other AI gets: your instructions from this task, the list of completed steps and the screen. **Finish this task** covers this task, **Use Codex until 2:00 PM** also the next ones until the limit resets, and **Stop** ends the task.
- **You choose who takes over:** **Settings → AI → When a limit runs out** has **Ask me** (the default), **Take over automatically** and **Stop the task**, and a choice of the AI, with its model, that takes over from Claude and from Codex. The model in the bar stays as it is. Until you choose someone, the task stops at the limit as before, now with a **Choose who takes over** button.
- **Back to your model by itself:** Your choice of model stays. The bar says who is standing in and until when, and after the reset new tasks go to your model again.
- **Nothing goes on by accident:** Return never approves the card about a limit, your voice can only say no, and without an answer the task stops after 60 seconds. If Hyperglide can't tell whether the last step went through, such as sending a message, it stops and asks you to check instead of handing the task over. If the address, key or account of the other AI changes while Hyperglide runs, it asks again.
- **Standby, “Hey Hyperglide, open Notes”:** Give a command without a shortcut. Turn standby on by voice (**Turn on standby**), in the orb's menu, in the menu-bar menu or in **Settings → Voice**. It is off by default and lasts until you turn it off or quit. The first time, a card says what it means, and the microphone opens only after you click **Turn on**. From then on the microphone stays open, and the orb says **On standby**. After the phrase alone you hear a short sound and have 8 seconds for the command.
- **What standby hears:** Only the Parakeet model on this Mac listens for the phrase, whichever model you use for dictation. Sentences without the phrase are discarded at once: they are not saved, logged or sent anywhere. Standby pauses while your Mac is locked, its screen is off, or Hyperglide speaks.
- **Standby can only say no:** To an open question, “Hey Hyperglide, no”, “cancel” or “stop” declines. Anything else, also “yes”, leaves the question open and says **Approve with a click**.

#### Changed

- **Dangerous commands in parts:** Hyperglide now remembers what the AI has typed on a line, in every app. A command such as `rm -rf` that comes in parts, from the clipboard or after a correction is recognized as a whole: Hyperglide asks before the line becomes dangerous, and again before Return if the line has changed since. Before, outside a terminal each part was judged on its own.
- **More dangerous commands are recognized:** `rm` with its options anywhere in the command, commands inside `sh -c` and `bash -c`, a download that is run right away, `find` with `-delete` or `-exec rm`, and `osascript` that runs shell commands.
- **Terminals inside other apps:** When an app such as a code editor reports that a field is a terminal, every Return and paste there asks, as in Terminal.
- **A few more questions:** When the AI writes text that mentions commands such as `rm` or `sudo`, expect a question more often. In our 25 ordinary tasks there were 19 questions instead of 13.

#### Fixed

- **Dangerous commands in Notes and other windows that can't be read whole:** Hyperglide stopped there with **Stopped before acting: could not verify target details** instead of asking whether to type a command such as `rm -rf`. Now it asks, and the question says that only the field was checked. Your yes covers only that command, in that app, window and field. Where Return may send something (a web page, an app built like one, such as VS Code or Claude, a one-line field or a messaging app), it still stops before the Return, or before typing when the command comes with one.

#### Known limits

- **Real plan limits:** Taking over a task has been tested only with a simulated Claude and Codex, not with a real limit.
- **Standby doesn't know your voice:** Anyone it can hear can give a command, also a voice from speakers. The phrase was tested on computer-made recordings (19 of 20 in Polish, 20 of 20 in English) and only briefly with one person's voice.
- **A new conversation:** The AI that takes over gets your instructions and the completed steps, not the earlier conversation.
- **macOS 27.3:** Not tested yet when you let Hyperglide control only chosen apps.
- **Recordings:** Hyperglide can only ask macOS to hide its windows. Check your recorder's preview before you record or stream.

### Preview 9 - 2026-12-24 (build 37)

If you finished or skipped setup before, it won't open again after this update.

#### Added

- **Setup, one decision at a time:** The first launch now has seven short steps: look, bar and orb, AI, screen, clicking, microphone and a first command. **Skip** passes one step and **Skip setup** ends it. If you close the window, **Finish setup** in the menu brings you back to the same step. Once finished or skipped, setup never opens by itself.
- **Choose how you talk:** The microphone step offers **Model on this Mac** (a download of about 640 MB; your voice stays on your Mac while you hold the shortcut), **Apple Speech** (asks for your consent first) or **I'll type**.
- **Try it before you start:** In the last step you can say or type **Show commands** and see the real list. It doesn't use AI.
- **Help with macOS permissions:** When you turn on Screen Recording or Accessibility, a small card next to System Settings shows what to do. It fits your macOS version, and tells you if Hyperglide has to be moved to Applications first.
- **Which permission is missing:** When a command needs a permission you haven't given, your words stay in the field and the bar says what is missing, with **Turn on** and **Not now**. After **Not now**, the reminder waits until the next day.
- **The orb in recordings:** Two new switches in **Settings → Behavior → Recording & streaming** show the orb, or its answer bubble, to your viewers. Both turn off when you quit Hyperglide.
- **Approval questions in recordings:** A separate switch in **Settings → Behavior → Recording & streaming** (**Show approval questions in recordings & streams**) lets you show action confirmation cards and the Apple Speech consent card independently of the bar toggle. The card appears to viewers after about a second. While the bar is hidden, an action question is hidden too as long as its field has text or you dictate. It is off by default and turns off when you quit Hyperglide.
- **A warning when settings aren't saved:** If macOS doesn't save a change, Settings, the menu and setup now say **Couldn't save settings**, and quitting asks first. Before, **Autosave** was shown even when nothing had been saved.
- **Settings that can't be read are left alone:** If your settings are damaged, or macOS doesn't return them at launch, Hyperglide changes nothing, keeps a copy and tells you what to do. Before, it could start from scratch.

#### Changed

- **The button says what will happen:** A confirmation now ends with **Send**, **Publish**, **Delete**, **Pay**, **Open**, **Paste** or **Record**. Where Hyperglide can't tell for sure, it stays **Continue**.
- **Return doesn't approve risky actions:** Deleting, paying, signing out, answering a system warning, and running or pasting something in a terminal now need a click, or Space on the button. Return still approves the rest.
- **Calmer confirmation cards:** Warnings and the target stay in view while you scroll a long message, and the app, the site and the window each have their own line. Every card has the same even spacing and one column of labels. When files are about to go to the Trash, the title says which one or how many, and the list shows their names, with the folder once above them.
- **Privacy choices stick:** When you choose something stricter, such as no screenshots or no Apple Speech, it stays that way after a restart, even if macOS didn't save your settings.
- **Easier to read:** Text on buttons has enough contrast in every built-in color, and with your own color Hyperglide picks black or white. A missing permission is now marked **No access** in the Settings sidebar instead of an orange dot.
- **Presentation Mode** now says that it lasts **Until you quit the app**.

#### Fixed

- **Deleting files in Finder:** With your OK, Hyperglide can now move the selected files to the Trash with ⌘⌫, and the question lists and counts them (at most 120 items per approval). When some of them are off screen, or there are more than 20, Hyperglide asks Finder for the full list, and macOS asks you once to allow that. In the Trash, and for ⌥⌘⌫, which skips the Trash, it still stops. Before, it stopped in almost every Finder window, because it tried to read the whole window first.
- **Ask before every external change:** With this setting on, Hyperglide stopped at almost every click and key in a big window, such as Finder or a browser, even after your OK. An ordinary step now needs only the window, its title and the thing it acts on to stay the same. Buttons recognized as sending, paying or deleting (except one labelled only “Trash” or “Kosz”), deleting in Finder, and dialogs are checked as strictly as before. Steps in the menu bar work too, and a question about dragging names what is dragged.
- **Hints and menus in recordings:** Hints, menus and dialogs of a hidden window could still show up in a recording. Hyperglide now asks macOS to leave them out too.
- **Asking the AI about the Shelf:** When you ask where the Shelf or the command list is, the AI tells you to say **Show the Shelf** or **Show commands**. Before, it could look for a button on the screen.
- **Hidden characters in a confirmation:** Invisible characters that make text look different from what it is are removed from the preview, and the card warns you about them.
- **What macOS says about your voice:** The microphone and speech questions from macOS no longer promise that your speech always stays on your Mac. Apple Speech may send it to Apple.
- **Voice trial in setup:** Speaking right as the microphone opened in the last setup step could pass for room noise and show **I didn't hear any speech**. The setup trial now uses the same starting noise limit as the bar.

#### Known limits

- **macOS 27.3:** Not tested yet when you let Hyperglide control only chosen apps.
- **Recordings:** Hyperglide can only ask macOS to hide its windows. Check your recorder's preview before you record or stream.

### Preview 8.1 - 2026-12-23 (build 34)

#### Fixed

- **Codex account after a restart:** If you use a Codex model, Hyperglide now checks your account by itself every time it starts, and tries again if the internet isn't there yet. You no longer have to confirm the account before the first command.
- **Esc turns the microphone off first:** If Hyperglide listens while a model or account is being checked, the first Esc now ends listening. Before, it only cancelled the check.

### Preview 8 - 2026-12-23 (build 33)

#### Added

- **Updates in the app:** Hyperglide checks GitHub for a new version when it starts and once a day, and says so in a small window and in its menu. **Download** gets it, **Restart** installs it. Before anything is replaced, the file's checksum, its signature, Apple's notarization and the version are checked; if something is wrong, you keep your current version. The window waits until a task, listening, a recording, a clip or a question is over, and a restart never drops an unsent draft or an unsaved key. **Settings → Behavior → Updates** has a switch for the automatic check and **Check Now**. Preview 7.1 and older have to be updated by hand once.
- **English voice commands:** Local commands now work in English as well as Polish. **Settings → Commands**, its phrase test, help and hints follow the interface language right away, and both languages are always recognized. Your own phrases, changed phrases and turned-off commands stay as they were. Turning a command off, or changing its phrase, applies to both languages.

#### Fixed

- **Commands heard in Cyrillic:** With the Parakeet speech model, short commands like “Pokaż półkę” or “Show the Shelf” could come out in Cyrillic and do nothing. Hyperglide now tells the model which language you chose in **Settings → Voice**.
- **Polish commands written the way they sound:** A command now also works when speech recognition spells its words by ear, such as “pokasz pułkę” for “Pokaż półkę”. Notes, dictated text and app names stay exactly as they were heard.
- **Keys in an open terminal menu:** While a menu is open in a terminal, Hyperglide presses neither Space nor Return, which could choose **Paste** there.
- **Terminals that say nothing about themselves:** A terminal in the background, or under the icon being dragged, is now recognized by its window. Where nobody can tell whose window it is, nothing is dropped and the middle button isn't pressed.
- **Questions before a field is replaced:** When the model asks for your OK, the question now comes before Hyperglide replaces a field's text, and the text goes only into the field you were asked about.

### Preview 7.1 - 2026-12-23 (build 30)

#### Fixed

- **Pasting with the mouse in a terminal:** Hyperglide no longer clicks **Paste** in a terminal's menu, pastes there with the middle mouse button, or drops text and files into it. A drag there may only select text. Only ⌘V pastes there, and it asks first and shows a short preview of the clipboard. Preview 7 asked for ⌘V but not for the mouse.
- **One question too few before a key sequence:** When the model asks for your OK and then sends several keys, its question is skipped only if the first of those keys brings up Hyperglide's own question. Before, a risky key later in the sequence was enough, so the keys before it went out unasked. If Hyperglide then has no question of its own, because something changed, it asks the model's question after all.
- **Drags on an open menu:** A drag can no longer start on a menu item, because letting go there chooses it.
- **The terminal line in the question:** After Hyperglide chooses a menu item in a terminal, the next question no longer shows the line as it was before.

### Preview 7 - 2026-12-23 (build 29)

#### Added

- **Appearance:** A new section in Settings with a live preview. Pick one of six presets, or set the parts yourself: eight colors and your own, five line styles, weight, motion, and captions as plain text or on a plate. **Restore preset** brings the last preset back. The whole app takes the color; consents and warnings stay orange.
- **The orb:** A small floating orb under the notch, or at the top center of a screen without one. It shows what Hyperglide is doing, has its own Stop button, and opens the bar with a click. Choose one of five characters, its shape and size, drag it anywhere, and double-click to send it back. A right-click opens its menu. It is on by default; hide or show it in **Behavior**, **Appearance** or the menu-bar menu, or hide it from its own menu.
- **Answers in a bubble:** While the bar is hidden, answers appear in a bubble at the orb. You can copy or pin an answer, show all of a long one, or click the text to open the bar. Hyperglide always asks macOS to leave the orb, its menu, the bubble and the model card out of screen capture. macOS doesn't guarantee that, so check your recorder's preview.
- **Model and effort at the orb:** The **⋯** button next to the orb opens a card with the pairs you used recently, the effort slider and your models. It is locked while a task runs.
- **Microphone in the menu bar:** The menu-bar icon turns into a microphone while Hyperglide listens, and the menu says whether the microphone is on. **Stop Task** there also ends listening.
- **Select and delete several Shelf entries:** ⌘-click, ⇧-click, ⌘A and **Select all** work as in Finder and take only the entries the filter and search show. One question names the count, and the entries go to the macOS Trash. Entries that couldn't be moved stay selected. While several are selected, a voice command without a number asks you to pick one instead of guessing.

#### Changed

- **New app icon:** The Hyperglide logo, a ribbon H on a dark tile, replaces the waveform.
- **New on-screen marks:** Arrows, corners, circles, the marker, freehand paths, steps and notes are redrawn as clean, thin lines in the look you choose. Captions without a plate are dark in the Mac's light appearance and white in the dark one. Presentation Mode always puts them on a dark plate.
- **The bar stays hidden when an answer comes:** With the orb on, a finished task no longer brings a hidden bar back; the answer goes to the bubble. The bar still returns by itself for a confirmation or an error that ended the task. With the orb off, nothing changes.
- **Setup in three pages:** First the look, then the bar and the orb, then AI and permissions. **Skip** goes straight to the last page, and so does opening setup again later.
- **Speed:** Hyperglide launches faster and does less while idle.

#### Fixed

- **Crash on a malformed command:** A model reply such as `wait inf` or `click nan,nan` no longer quits Hyperglide. An impossible coordinate is refused like any other invalid command. Thanks to Kamil Lelonek.
- **Microphone on a locked Mac:** Continuous listening and a held shortcut now stop when the screen locks, the display turns off or another user's session comes to the front. Before, only sleep stopped them. Thanks to Kamil Lelonek.
- **Confirmations in terminals and for drags:** Hyperglide asks before every line it runs in a terminal app, not only before commands on its list, and before a drag that ends on a Send, Pay or Delete-style button. Pasting into a terminal asks too and shows a short preview of the clipboard. Text with control characters is refused there. A drop is judged by the button it lands on, also when it ends on an icon inside that button, and the question names the button. A drag is not released on a target that changed on the way, and can't start on a menu. Thanks to Kamil Lelonek.
- **Pasting into apps without a process number:** macOS reports no valid process number for some running apps, such as Discord, so a Shelf paste there was always refused. Hyperglide now identifies such an app by its front window, and still refuses when that isn't certain or when the app doesn't say which text field is active.
- **Shelf requests after an account change (Claude Code):** When Hyperglide notices a changed Claude account or model just before a request goes out, none of your Shelf list reaches the process started for the old one. The account is also checked once more right before sending.
- **Confirmations in web chats:** Hyperglide asks before Return sends a message in WhatsApp Web, Telegram, Slack, Discord, Messenger, Teams and other known chats in a browser. The question names the conversation when the page does, and the yes counts only for that conversation and message. When the page is too large to check whole, or its address can't be read, the question says so.
  - Known limit: when nothing on the page confirms the conversation's name, the window title has to stay the same. If it changes after your yes, Hyperglide may stop the sending. Repeat the request.
- **A last look before every click:** Right before a click, and before each further click of a double click, Hyperglide checks again what is under the pointer. If a risky button has appeared there, or the one you approved is gone, it doesn't click.
- **Keys that arrive after a switch:** Right before every key and piece of text, Hyperglide checks again that the same app is in front, and in terminals and before Return in a browser also the window, field and page. If something changed, it sends nothing.

### Preview 6 - 2026-12-22 (build 27)

#### Added

- **Shelf requests in your own words (API models and Claude Code):** A request such as *"Weź, proszę, wklej screen jeden z półki"* that the local grammar doesn't know is now matched to a paste, copy or show command by the selected model in a separate one-time request (with Claude Code, a separate process without tools). Hyperglide checks the answer against your sentence (operation, destination, entry kind and number) and falls back to the previous local hint on any mismatch, error, Stop, model change or timeout. Without a number, and with several entries that fit, it asks before pasting or copying and names the entry the model picked. The request contains your sentence, a list of entries and the captions of screenshots; images and the content of text notes, selections and clipboard entries never leave the Mac. A one-time notice appears before the first list is sent, and `Settings` → `Commands` → **Let the model recognize commands I don't know** turns it off. Not available yet for Codex and OpenCode, which keep the local hint.

- **Paste a Shelf text into any app:** *"Wklej tekst 1"* without a destination now pastes into the field you are working in, not only into T3 Code. Hyperglide never presses Return, and it refuses when the field, window or app changed, when the field is a password field or has selected text, and when several lines would go to a terminal. Your clipboard is restored afterwards. With T3 Code in front, the previous guarded path is used.
- **Paste a Shelf image into any app:** *"Wklej screen 1"* does the same with an image. Outside T3 Code only the image is pasted and the message says the caption was skipped.
  - Known limits: an image paste always ends with *"Paste sent, I can't confirm it"*, and a text paste may end with a similar message in apps that don't report the length of a field, even when it worked.
  - Some apps don't tell other apps which text field is active. There, for example in Discord, Hyperglide refuses and says it doesn't know where to paste. Copy the entry and press ⌘V instead.

#### Changed

- **Anthropic API models:** Replaced Claude Sonnet 5.5 and Opus 5.5 with Claude Sonnet 5.6 (`claude-sonnet-5-6`) and Claude Opus 5.6 (`claude-opus-5-6`) in the built-in Anthropic list; Haiku remains 5.5 and the OpenRouter list is unchanged. Saved Anthropic 5.5 choices migrate to 5.6 once without overwriting a later manual switch back to 5.5. Requests to 5.6 models omit thinking-disable settings and use the lowest reasoning effort (with a higher default output limit), while manually entered 5.5 models keep their existing rules.
- **Claude Opus 5.6 data-retention fallback:** On the built-in Anthropic preset (not OpenRouter or custom URLs), if an account lacks the required 30-day data retention for Opus 5.6, Hyperglide displays a specific explanation and permanently switches the saved choice to Claude Opus 5.5 (`claude-opus-5-5`). Connection tests in Settings reject Opus 5.6 with the same explanation without changing the draft.
- **Claude Code CLI model labels:** Updated the Balanced and Smartest labels to **Claude Sonnet 5.6** and **Claude Opus 5.6** (Haiku stays 5.5). Labels are fixed and do not check your installed CLI version; Hyperglide still passes the `sonnet` and `opus` aliases, so older Claude Code CLI versions (prior to 2.1.354) continue to run 5.5 under the 5.6 label.
- **Password entry protection:** The model is blocked from entering passwords by any path (typing, setting a field's value, character keys, or `cmd+v` paste) in secure fields and fields identified as passwords by label. When it reaches one, it stops the task with *"Stopped: I never enter passwords. Type it yourself, that step is yours."* A standalone click to focus a password field remains allowed so you can type it yourself, and model instructions now require handing control back. Fields of unknown kind now also ask for approval before character keys and `cmd+v` pastes.
  - Known changes and limits: secure PIN or CVV fields now hit the same hard stop instead of asking for approval; one-time codes in ordinary fields continue to follow approval rules; `cmd+v` stops as unverifiable when an app exposes no focused element, and `set` by element ID stops when the element under the click point cannot be described; re-prompting after a Tab or Return that did not visibly move focus is off by default to avoid extra prompts in chat apps, so an app that delays reporting a password field by more than ~250 ms could still receive the first short chunk of text; your own local paste commands are unaffected.

#### Fixed

- **Misheard "T3 Code":** After a numbered Shelf entry, common mishearings such as *"dote trzy kołd"* are recognized locally as T3 Code instead of being sent to the model.

### Preview 5.2 - 2026-12-22 (build 25)

#### Added

- **Built-in command toggles:** `Settings` → `Commands` now provides a switch for each command group to turn the action and all of its variants on or off, persisted across restarts. Disabled commands stop locally with *"Command turned off"* without running or sending text to the model. Phrases from disabled commands can be reassigned to custom shortcuts, and re-enabling a conflicting command prompts **Delete and turn on** or **Keep it off**. A **Restore defaults** button re-enables all commands with their default phrases. Stopping commands (pause/finish recording and end conversation) show a lock and cannot be disabled or have their default phrase replaced, though extra shortcuts can still be added.

#### Changed

- **Command precedence and safety:** Saved custom phrases take precedence over mishearing corrections, and assistant shortcuts that contain a local or instant command are blocked both when saving and at execution time.

#### Fixed

- **Short Shelf text commands:** Common mishearings (such as *"wklei"*, *"w klej"*, *"text"*, *"okej, …"*, or *"… tutaj"*) and incomplete variants (such as *"Wklej pierwszy"*) are handled locally instead of being sent to the model.
- **Sourceless T3 text requests:** Phrases like *"wklej tekst do t3 code"* without a source now return a local hint naming the full Shelf command and ⌘V instead of guessing or invoking the model; a saved user shortcut still takes precedence.
- **Typed short Shelf commands:** Retries reading T3 Code's focused field for up to ~500 ms when focus is briefly unreadable after the command bar yields it; any window/document change, click, key press, or scroll during that wait cancels the paste.
- Duplicate shortcut IDs loaded from saved preferences now receive unique in-memory IDs, and assistant shortcut validation checks for local commands only from the start of the instruction text.

### Preview 5.1 - 2026-12-21 (build 24)

#### Added

- **Customizing built-in phrases:** `Settings` → `Commands` lets you replace a built-in phrase (pencil icon), add an extra shortcut (plus icon), or restore the default. Replacing a phrase stops the exact old phrase with a local hint pointing to the new one, while other variants continue to work.
- **Separate card hover highlights:** In `Settings` → `AI`, a connection card and its hide button now highlight independently.

#### Changed

- **Direct numbered Shelf commands:** Adding *"do T3 Code"* after a number without *"z półki"* (for example, *"Wklej screen 4 do T3 Code"*) is recognized locally and targets the active empty T3 draft without activating another window or sending the message. Both word orders are validated to avoid claiming unrelated phrases or overwriting draft/repeat shortcuts.
- **Single-action confirmation migration:** When migrating from **Show me**, Hyperglide enables **Ask before every external change** once so actions still require confirmation.

#### Removed

- Removed the **Show me** / **Do it for me** work-mode selector from both command bars, Settings, and voice commands. Stop, action confirmations, and speech-provider consent remain active.

### Preview 5 - 2026-12-21 (build 23)

#### Added

- **Conversation and account isolation:** Switching providers, accounts, or losing a CLI session isolates active and queued conversations so history and prompts never mix across accounts; failed Codex turns on unidentified accounts are not retried automatically.
- **Managed AI provider setup and connections:**
  - Single-save API key and provider configuration that separates **Save** from activating a model, guards drafts across Settings and onboarding windows, distinguishes local Keychain errors from HTTP 401/403 responses, and rejects newly entered URLs containing credentials, query strings, or fragments.
  - Local server validation for Ollama and LM Studio against the current model list, with empty-list cards showing the server address and refresh control without scrolling.
  - Custom Claude Code executable path/version/session verification with cancellation, plus isolated OpenCode model refreshes and connection tests that do not interrupt an active conversation.
  - Shared connection list across Settings and both command bars with **Hide from list** / **Restore** for inactive connections (preserving addresses, keys, models, and CLI sign-ins) and a **Configure** link for servers saved without a model.
  - Pre-switch model readiness checks that preserve your draft, allow canceling the check, and verify Codex sessions without forcing a token refresh.
- **Guided vs. acting work modes:** Added **Show me** and **Do it for me** modes across both command bars, Settings, and onboarding (later removed in Preview 5.1).
- **Apple Speech consent:** Sending speech to Apple Speech now requires explicit consent. Revoking consent stops listening and discards unsent audio and late transcripts (audio already sent cannot be retracted), while keeping the local-only push-to-talk option available.
- **Exact-action confirmations:** Bound approvals to the single verified action (target, content, recipient, amount), re-checking details immediately before execution and stopping if they changed or cannot be verified, with a 60-second expiry. Added **Ask before every external change** under `Settings` → `Behavior`.
- **Shelf numbering and T3 drafts:** Integrated the Shelf and T3 draft transfer workflow from the Preview 4.1–4.4 hotfix builds, adding separate numbering for the full list, images (`screen`), and text entries (`text`) unaffected by filters, optional caption editing on images, caption-included transfers (*"Wklej screen z opisem…"*), short commands for the active empty T3 draft, cancellation when a referenced entry changes before pasting, compact Finder access, and Unicode quote/compound-send handling.

#### Changed

- Removed outdated promises of free models from OpenCode descriptions in Settings.
- Instant commands no longer treat filename-like targets (such as `report.pdf`, `README.md`, or `main.swift`) as web domains to open.

#### Fixed

- Stabilized provider catalog drafts so browsing does not send model requests, cleared stale Codex session labels when a session becomes unknown, prevented overlapping Cancel and repair controls during model status changes, and aligned Settings card borders and Shelf filter accessibility labels.

### Preview 4.4 - 2026-12-21 (build 22)

Separate hotfix build based on Preview 4; its Shelf and T3 changes were later integrated into Preview 5.

#### Fixed

- **Shelf screenshot attachments to T3:** Opening a new T3 draft uses `⇧⌘N` (creating a draft in the current project instead of opening the project picker), handles empty editors that report a single newline, and verifies the attached image chip before finishing without sending or overwriting newer clipboard contents.

### Preview 4.3 - 2026-12-21 (build 21)

Separate hotfix build based on Preview 4; its Shelf and T3 changes were later integrated into Preview 5.

#### Added

- **Numbered Shelf selection and local saving:** Added selecting Shelf entries by number, saving spoken text directly to the Shelf (*"Dodaj do półki…"*), and recognizing spoken *"te trzy"* as T3.

#### Fixed

- Fixed *"Pokaż mi półkę"* not opening the Shelf window and T3 recognition failures in Shelf transfer commands.

### Preview 4.2 - 2026-12-21 (build 20)

Separate hotfix build based on Preview 4; its Shelf and T3 changes were later integrated into Preview 5.

#### Added

- **Local Shelf-to-T3 transfer:** Handled commands such as *"Skopiuj ostatni wpis z półki i wklej go do nowego wątku w T3 bez wysyłania"* locally, with cancellation during T3 launch and explicit focus timeouts.

### Preview 4.1 - 2026-12-21 (build 19)

Separate hotfix build based on Preview 4; its Shelf and T3 changes were later integrated into Preview 5.

#### Fixed

- Separated Hyperglide's local Shelf commands from Apple Notes to prevent notes meant for the Shelf from being routed to Apple Notes, and kept Shelf examples within the command bar help limit.

### Preview 4 - 2026-12-19 (build 18)

#### Added

- **Codex browser sign-in:** Added **Sign in with ChatGPT** through the local Codex CLI, opening the browser sign-in page with confirmation before replacing an existing session and clear status/error messages.
- **AI provider center:** Added the **Add provider…** five-path catalog (Account, OpenCode, Local, API Key, Custom server) and provider detail view in `Settings` → `AI`. Full API configuration and local provider workflows remained in progress.
- **OpenCode session checks:** Detects changes to OpenCode 1.x sign-in metadata at task boundaries without reading secrets.

### Preview 3 - 2026-12-19 (build 17)

#### Added

- **Independent Shelf recording consent:** Added **Show Notes shelf in recordings & streams** under `Settings` → `Behavior` → `Recording & streaming`, separate from the command bar toggle. Off by default and reset whenever Hyperglide quits; check your recorder preview because macOS does not guarantee window exclusion.

### Preview 2 - 2026-12-19 (build 16)

#### Added

- **Recording consent for the command bar:** Added **Show Hyperglide bar in recordings & streams** under `Settings` → `Behavior` → `Recording & streaming`. Off by default and reset whenever Hyperglide quits; check your recorder preview because macOS does not guarantee window exclusion. The Notes shelf remained excluded separately.
- **Connection isolation and account checks:** Pinned API keys to their saved server addresses (blocking sends to changed addresses without explicit confirmation and distinguishing unreadable Keychain entries), added Codex CLI account status checks, enforced provider/connection isolation across tasks, and added onboarding AI-skip support.

## 0.5.1 - 2026-12-19

### Added

- Full Polish and English UI localization (`Settings` -> `Behavior` -> `Interface language`), live menu-bar localization, and localized macOS permission descriptions.

### Fixed

- Aligned the Settings sidebar footer (`Licenses`/`Licencje`, `Autosave`/`Autozapis`, `Done`/`Gotowe` + `esc`) to the navigation icon and text columns, improved hit targets and baseline alignment, and stacked status and action into separate consistent rows when space is tight (including compact sidebar width).
- Polished the hybrid command bar talk disc shortcut label, keycap, and adaptive spacing.

## 0.5.0 - 2026-12-18

### Added

- In-app "Licencje" viewer displaying the bundled `LICENSE` and `THIRD_PARTY_NOTICES.md` from `Contents/Resources/`, accessible from both the menu-bar menu and the Settings sidebar.
- DMG release packager (`scripts/release_dmg.sh`) assembling signed `Hyperglide-<version>-arm64.dmg` images with an `Applications` symlink, `LICENSE`, `THIRD_PARTY_NOTICES.md`, `.sha256` checksum, and optional Apple notarization (`--notarize`).

### Changed

- Hyperglide now uses its own bundle identifier (`app.hyperglide.mac`), logging subsystem (`app.hyperglide`), Keychain service (`app.hyperglide.mac`), and data directories (`~/Library/Application Support/Hyperglide` and `~/Library/Caches/Hyperglide`) so it does not collide with an existing `Glide.app` installation. At first launch it migrates preferences from `app.glide.mac` (leaving the old domain untouched), copies API keys from the old Keychain service, and moves the `Application Support` (including voice models and notes) and `Caches` folders without overwriting existing data; the Freefall (`app.freefall.mac`) migration chain remains supported for direct upgrades. Because macOS ties privacy permissions and Login Items (`SMAppService`) to the bundle identifier, re-grant permissions and re-enable **Uruchamiaj przy starcie systemu** after upgrading.
- Updated OpenRouter attribution headers to `HTTP-Referer: https://github.com/Szewowsky/hyperglide` and `X-Title: Hyperglide`.
- `scripts/build_app.sh` now targets Apple Silicon (`--arch arm64`, verified with `lipo -archs`), requires Swift 6.2+, and signs builds with Hardened Runtime and `scripts/Hyperglide.entitlements`.
- Updated defaults for fresh installations (existing saved preferences keep precedence): default Claude model `sonnet`, `maxStepsPerTask` `80`, hybrid command bar enabled, and `Parakeet TDT v3` as the default speech model.

### Removed

- Removed the standalone React web demo (`demo/`, `package.json`, `vite.config.ts`, `tsconfig.json`, and related root tooling).

## 0.4.1 - 2026-12-18

### Added

- **Uruchamiaj przy starcie systemu** toggle in Settings → Behavior and checkmark item in the menu-bar menu, backed by macOS Login Items (`SMAppService.mainApp`) with live system status sync, Polish approval/error guidance, and background-only startup at login.

- A global shortcut for a conversation: **⌃⌥D** starts and ends it from any app, like ⌘D in the focused bar. The bar comes up without taking the keyboard, so you can go on typing where you are. Change it or turn it off in Settings > Shortcuts. If ⌃⌥D is already your Glide or Astra clip shortcut, that one keeps it and this one starts off. "Włącz rozmowę" and "zakończ rozmowę" do the same by voice.
- A latency log for comparing versions: with `defaults write app.glide.mac perfLogEnabled -bool YES`, each interaction writes one line of stage timings (no text) to `~/Library/Caches/Glide/perf-metrics.jsonl` and shows up as signposts in Instruments. `scripts/perf-summary.py` prints the median and p95 of each field. Off by default. See [docs/PERFORMANCE.md](docs/PERFORMANCE.md).
- Change lists: in the same window, a screen lists only the elements that changed since the last full list the model saw (`changed:`, `added:`, `removed: #ids`), instead of every element again. Element ids now stay the same from look to look while an element stays on screen. The full list still goes out for a new task or instruction, another window, after a failed or refused step, every 8 screens, when the change list would be more than 60% of the full list, and whenever the model might no longer see the earlier full list.
- Screenshots of a task in one window show only that window, at the same scale: the canvas becomes the front window (0,0 at its top-left corner), so clicks by coordinate still land exactly. A screen with a menu or popover over the window's edge keeps the whole display, and so does a screenshot the model asks for (`look screenshot`), which may need the Dock or a menu bar extra. Turn it off with `defaults write app.glide.mac cropScreenshotsToWindow -bool NO`.
- `--bench … --frames` measures both on a canned multi-step task (no real screen): message and screenshot sizes, and per-step latency and prompt tokens for each model.
- More accurate voice input. When a pause sends your words, Glide transcribes that audio again with Cohere Transcribe 2.0 Nano (Apache-2.0) on your Mac's Neural Engine, through [FluidAudio](https://github.com/FluidInference/FluidAudio), in its clean mode, which drops fillers and repeats. On the bundled test set (40 synthetic voice commands, Indian, US and UK English voices) its word error rate was 0% against 2% for Apple's recognizer, and 1.2% against 10.3% with noise added, at about 0.2 s per command on an M5. Apple's text is still sent when the model isn't ready, takes longer than 0.8 s, returns something implausible (repeated words or phrases, far too many or too few words), the utterance is longer than 35 s, or the language isn't one of the model's 14. Nothing leaves your Mac: the model is a one-time download of about 600 MB from Hugging Face to `~/Library/Application Support/Glide/Models`, and audio is only kept in memory (the last 35 s, while the microphone is on).
- Settings > Voice accuracy: Best (Cohere Transcribe on your Mac, the default) or Apple only, with the model's state ("Downloading voice model… 42%", "Preparing…", "Ready", or an error with Retry). People who use voice get the model downloaded, compiled for the Neural Engine and warmed up in the background at launch; otherwise it happens the first time they talk. Listening never waits for it.
- `--transcribe-bench <dir>` (debug builds): word error rate and per-clip time of Apple SpeechAnalyzer, Cohere Transcribe 2.0 Nano and, for comparison, Parakeet TDT v3 on recorded clips with reference transcripts, and with `--live` the app's own live path played in real time. It never uses the microphone.
- OpenCode provider: free models such as DeepSeek V4.1 Flash with no API key, through a local `opencode serve` process with an isolated agent: its one tool, `read`, must ask, and Glide rejects every request (OpenCode's free models refuse requests that offer no tools). Signed-in OpenCode providers (`github-copilot/<model>`) work too.
- Commands written as DeepSeek tool-call markup are read and run.
- Instant commands: "open Safari", "go to github.com", "new tab", "scroll down" and similar requests run without a model call (Settings > Run simple requests instantly).
- App notes: tips for common apps in what the model sees, plus your own in `AppNotes.json`.
- Progress checks: the model is told when its commands changed nothing, and a task that repeats the same commands without effect stops.
- Settings has a Done button, and Escape closes it.
- A redesigned command bar. At rest it is a small "Ask Glide" capsule at the top of the screen with a microphone button; it grows downward for typing, voice, work in progress, steering, confirmations, errors and the conversation. It follows the system's light or dark appearance and respects Reduce Motion.
- The bar can be dragged to the left, center or right of the top of the screen, and remembers where it was put.
- A red Stop button and the elapsed time while a task runs. The first Escape in the bar shows "Esc again to stop".
- A Stop Task item in the menu-bar menu, and a menu-bar icon that changes to a pointer with motion lines while a task runs.
- ⌘D in the command bar switches between voice and typing, keeping what was typed.
- A waveform of the microphone level while you talk, and spoken words shown dimmed until the task picks them up.
- Resting the pointer on the bar shows an X that minimizes it; a running task keeps going. A minimized bar comes back by itself only for a confirmation, an error that ended the task, or the final reply.
- Confirmations appear as a card with Cancel and Continue. Typing in the field below the card declines it and sends your words as a new instruction.
- Resting the pointer on a drawing shows an X that removes it. The agent's own clicks never do.
- The done check: a `done` after a click, Return or app launch is accepted only when the screen shows a change within about 1.5 seconds (and the opened app is in front). Screens with too few accessible elements to compare are not checked. The model is told once; a second refusal ends the task with "I'm not certain the last step worked."
- Sheets, dialogs, popovers and menus are recognized as layers: their controls are listed first and tagged `(in sheet)` and the like, and the screen shows the sheet's or dialog's text.
- Right before Return or Space, Glide checks what the key would press in the live app and asks first if that is a Send or Delete-style button.
- Retries for transient provider failures (dropped connections, HTTP 500, 502, 503, 504 and 529, overload errors, cut-off streams, and 429 when the provider asks for a wait of 3 seconds or less): up to two within 6 seconds, only before any text has arrived.
- "page up", "page down", and "again" or "more" after an instant scroll, as instant commands.
- `--panel-snapshot` renders every command bar state in light and dark appearance. A new `GlideUITests` test target covers the bar's logic.

### Changed

- The app is now called Hyperglide: `Hyperglide.app`, the command bar, menu, Settings, messages and permission prompts. Commands that name the app understand "Hyperglide", its usual Polish transcripts ("hajperglajd") and "Glide". The bundle id (`app.glide.mac`), the executable, the Swift modules, the settings and `~/Library/Application Support/Glide` keep their names, so nothing has to be moved or downloaded again. Move an older `Glide.app` to the Trash before opening the new one.
- A conversation (⌘D) can send your words after 0.6 s of real quiet instead of a pause counted from Apple's last word, which trails your voice. The local model transcribes during the quiet, so the text is ready when it ends. A sentence that breaks off at "i", "ale", "do" and the like waits 1.2 s. Opt in with **Settings → Voice → Koniec wypowiedzi (⌘D) → Automatycznie (cisza)**; the default stays **Stała pauza**, so a conversation behaves as before until you choose otherwise. In the automatic mode the pause length is kept as the limit in a noisy room or without a ready model. The latency log says what ended each utterance (`commitReason`).
- Push-to-talk starts recording when the shortcut goes down, so the first word isn't cut off, and uses a ready local model alone: a waveform while you hold, the text after you release. A tap erases that recording at once. A saved choice for **Przytrzymanie skrótu · transkrypcja bez Apple** stays as it is; turn it off for live words. Until the model is ready, Apple Speech takes over as before.
- Replies appear in the command bar from their first words, while the model is still writing them, instead of once the line is complete. A reply that follows commands in the same turn still waits until they have run.
- The screenshot's long edge is capped at the screenshot width, so a portrait display no longer gets a picture taller than wide.
- Live words come from Apple's SpeechAnalyzer and SpeechTranscriber on macOS 26 and later: on device, with no one-minute limit per recognition task, and a fresh analyzer for each utterance. Glide downloads the language's model through the system if it is missing (and uses the older recognizer until it is there). `SFSpeechRecognizer` is still used on macOS 14 and 15, when SpeechAnalyzer doesn't support the language, and if it fails mid-session.
- Building Glide needs Swift 6.0 (Xcode 16) or later, for FluidAudio; Swift 6.2 (Xcode 26) or later for the SpeechAnalyzer engine.
- Renamed Freefall to Glide. The app is now `Glide.app` with bundle id `app.glide.mac`, the Swift targets are `Glide` and `GlideCore`, the repository is `kendrekaran/glide`, and the debug key variables are `GLIDE_<PRESET>_API_KEY`. macOS treats it as a new app, so Screen Recording, Accessibility, Microphone and Speech Recognition have to be granted again (and the old Freefall entries can be removed in System Settings). At first launch Glide copies your settings (from `app.freefall.mac`), your API keys (from the Keychain service `app.freefall.mac` to `app.glide.mac`, which may ask once for Keychain access) and `~/Library/Application Support/Freefall` (moved to `Glide`; if a `Glide` folder already exists, only the files it lacks are moved). Nothing already set under the new name is overwritten, and the old settings and Keychain items are left in place.
- The risk gate also asks before OK or Yes in a warning dialog, Return or Space on a focused Send or Delete button, dragging onto the Trash, and typing destructive shell commands.
- Before a click, the target is checked again: a changed role, a label that became risky, or a covering window or dialog cancels the click.
- A failed command drops the rest of its batch, including lines still streaming, and the next screen lists what was skipped. A `done` in that turn is refused, and a task stops after three failing turns in a row that make no progress.
- Element ids that weren't on screen, `type` and `set` lines with an unclosed quote, and invalid lines after commands are refused before they run. Lines after `done` or `look` are ignored.
- A model-written `confirm` waives the risk gate's question only when it repeats the risky step's words, and covers a password-field prompt only when it mentions a password.
- In a sheet or dialog, the risk gate judges a button against that dialog's text instead of the whole screen.
- Clicks and `set` on a control that reads disabled are refused, after a short wait in case it is being enabled.
- Instant shortcuts depend on the app in front: "reload", "go back" and "go forward" run instantly only in browsers, tab shortcuts only in browsers, Finder and the terminals. In other apps those requests go to the model, so ⌘R is no longer pressed in Mail (Reply) or ⌘T in Mail (the Fonts panel).
- After a batch, the screen is looked at again while it still matches the old one (up to 1 s, 1.5 s after opening an app), so slow apps are not reported as unchanged. Fast apps cost nothing extra.
- Sparse screens are read in one pass together with their screenshot instead of two.
- A rejected `reasoning_effort` steps from none to minimal to low before the field is dropped, and the level is remembered across launches. Gemini 4 and Gemini 3 Flash models, which only work with thinking on, start at the lowest level they accept.
- Starting voice input also warms the provider connection.
- The model prompt: use only listed ids, a disabled control may be clicked right after the command that enables it, commands stay in English while typed text follows your language, and `wait` after `open` is rarely needed.
- Steers show in the command bar's conversation. Try Again repeats the original instruction without them.
- A confirmation is approved only by a click, or by Return on an empty field after the bar was focused and the card has been up for 0.4 seconds. The shortcut focuses the bar instead of hiding it while a confirmation waits.
- The finished state stays for a reading time based on the reply (8 to 30 seconds) and pauses while the bar is hovered or focused.

### Fixed

- The command bar cut its conversation, error messages included, down to a one-pixel sliver. Errors now show in full, with Try Again and Settings… buttons.
- Invisible characters (zero-width spaces, direction marks) in on-screen labels could hide a Send or Delete button from the risk gate. They are now removed.
- An approved `confirm` with unrelated text could cover a risky click that followed it (for example a `confirm "Open settings?"` before a click on "Delete account").
- After `open` gave up waiting for a slow app, the next `type` or `key` could land in the previous app. Keys now wait up to 500 ms for the opened app and are refused if another app is still in front. They are also refused while an unseen Gatekeeper or notification alert is in front.
- `set` could press ⌘A and type into a whole document or page when its click missed the field. It now refuses targets that can't take text and checks the focus before selecting.
- Opening a URL in the current tab could type it into a web page's field. It is now typed only when the address bar has the focus, and opens a new tab otherwise.
- The default Gemini preset paid for a rejected request on its first turn.

## 0.1.0 - 2026-12-15

First public release.

### Added

- Menu-bar app with a command bar (⌃⌥Space by default) for typed and spoken instructions.
- Real-time agent loop: observe the frontmost app, send it to the model, and run each command the moment its line arrives while the reply is still streaming.
- Line-based action language: `click`, `move`, `drag`, `scroll`, `type`, `set`, `key`, `open`, `wait`, `look`, `say`, `confirm`, `done`, and on-screen drawings (`circle`, `arrow`, `box`, `highlight`, `note`, `draw`, `clear`).
- Steering mid-task, double-Escape stop, and automatic pause when you use the mouse or keyboard.
- "Show me" answers with drawings on screen instead of clicks.
- Perception from the accessibility tree, with screenshots from a warm ScreenCaptureKit stream when the element list isn't enough.
- Voice input that sends at each short pause, and optional spoken replies.
- Model backends:
  - Claude Code CLI, using your Claude subscription, with a warm process and a standby.
  - Anthropic Messages API format: MiniMax, DeepSeek, Kimi (Moonshot), OpenRouter, Anthropic API and any other Anthropic-compatible endpoint.
  - OpenAI Chat Completions format: OpenAI, Google Gemini, Groq, LM Studio and any other OpenAI-compatible endpoint.
  - Ollama's native API for local models.
- Settings for the AI provider: API key, model, base URL, Refresh models and Test connection.
- Model menu in the command bar listing Claude Code models and configured API models.
- API keys stored in the macOS Keychain, never logged.
- Thinking turned off where providers allow it, with an automatic fallback for models that reject the setting.
- Safety layers: model-written `confirm`, a model-independent risk gate for send, buy and delete actions, approval for password fields and guarded shortcuts, password fields never read, and on-screen text treated as data.
- Debug modes: `--bench`, `--dry-run`, `--run-task` (one real task with confirmations declined and a 120 s timeout), `--list-models`, `--dump-screen`, `--panel-snapshot` and `--version`, with `--model <id>` and `--base-url <url>` options and `GLIDE_<PRESET>_API_KEY` key overrides.
- Unit tests for the core logic, with a stub HTTP server and a fake Claude Code CLI, so tests need no network or keys.
- Build and signing scripts, CI, and project documentation.
