<img src="Assets/AppIcon.png" width="128" alt="Tiro app icon" align="right">

# Tiro

_Named after Marcus Tullius Tiro, Cicero's secretary, who took down his speeches and invented one of the first shorthand systems._

Tiro is a small native macOS menu bar app that records your meetings and turns them into transcripts with speaker names. It picks up the audio of Webex, Microsoft Teams, Zoom and browser calls together with your microphone, and it also records in-person conversations. Tiro is lightweight (a single Swift binary, no Python, no Electron) and private by default: recordings stay on your Mac and go only to the transcription service you choose, which can be your own server or a speech engine that Tiro installs and runs on your Mac. Transcripts are plain Markdown and JSON files in a folder you control, so you can read them, search them, and hand them to coding agents such as Claude Code or Codex through the included `tiro` command and agent skill.

> **Before you record anyone, read [Legal & responsible use](#legal--responsible-use).** Auto-recording and voice recognition are **on by default**.

## Contents

[Features](#features) · [Requirements](#requirements) · [Installation](#installation) · [How it works](#how-it-works) · [Transcription providers](#transcription-providers) · [AI title & summary](#ai-title--summary) · [Agents & command line](#agents--command-line) · [Settings](#settings) · [Files & data locations](#files--data-locations) · [Privacy](#privacy) · [Legal & responsible use](#legal--responsible-use) · [Building from source](#building-from-source) · [Known limitations](#known-limitations) · [Third-party software & models](#third-party-software--models) · [Trademarks](#trademarks) · [License](#license)

## Features

- **Automatic meeting detection** for Webex, Teams and Zoom: recording starts when a call is actually running, not when the app is merely open, and stops when the call ends.
- **Browser meetings** (Google Meet, Jitsi, Teams/Zoom/Webex in the browser) in Chrome, Edge, Brave, Arc, Vivaldi, Opera, Firefox and Safari. They are detected, but recorded automatically only if you turn that on.
- **In-person conversations**: one click records your microphone.
- **System audio and microphone** are captured separately and mixed into one 16 kHz mono WAV file.
- **Transcription with speaker diarization** after the meeting, on your Mac (Tiro installs the [NeMo-Speech.cpp](https://github.com/muthmann/NeMo-Speech.cpp) engine and its models on request), by your own NeMo-Speech.cpp server, or by ElevenLabs or Deepgram. Long recordings are split at quiet spots automatically.
- **Speaker names**: Tiro suggests the meeting title and attendee names from your calendar, recognises your own voice by microphone level, and can recognise other people by their voice through local voice profiles.
- **Review in the menu**: name the speakers, play audio samples, and click a mini timeline to hear who said what. A larger window shows the full transcript.
- **Optional AI title and summary** from a local model (Ollama, LM Studio) or a cloud model (OpenAI, OpenRouter, Mistral, Anthropic, or any OpenAI-compatible URL).
- **Agent-ready**: the `tiro` command line and the `tiro-meetings` skill for Claude Code, Codex, OpenCode, Gemini CLI and Antigravity.
- **Resilient**: if the server is offline, the app quits or the Mac crashes, the recording is kept and transcribed later.
- **English and German UI** that follows your macOS language settings.

## Requirements

- **macOS 15 (Sequoia) or later.**
- **Apple Silicon.** Release builds are arm64 only. Intel Macs are untested; you can try [building from source](#building-from-source).
- **A transcription backend**: the local engine that Tiro installs for you (about 2.5 MB plus roughly 1 GB of models), your own NeMo-Speech.cpp server (local or in your network), or an API key for ElevenLabs or Deepgram.
- Optional: macOS Calendar with your meeting calendars (for example Exchange through Internet Accounts), and a language model for titles and summaries.

## Installation

1. Download the latest `Tiro-x.y.z.dmg` from the [Releases](../../releases) page.
2. Open the DMG and **drag Tiro into Applications**. Start it from there, not from the DMG or Downloads, otherwise Tiro cannot update itself.
3. If macOS blocks the first launch because the app is not notarized, open **System Settings → Privacy & Security** and click **Open Anyway** (you only do this once).
4. Grant the permissions:

| Permission | When it is requested | What happens without it |
|---|---|---|
| Microphone | On first launch | Recordings contain only system audio (the menu shows a notice). |
| System audio recording | When the first recording starts (System Settings → Privacy & Security → Screen & System Audio Recording → "System Audio Recording Only") | System audio is silent; only the microphone is recorded. |
| Calendar (optional) | At the first recording, if "Meeting name & attendees from calendar" is on (default) | No calendar title or name suggestions; everything else works. |

5. Open **Settings → Transcription** and choose your provider (see [Transcription providers](#transcription-providers)). To keep everything on your Mac, choose **On this Mac** and click **Install**.

Tiro lives in the menu bar (video icon, red while recording). If the menu bar icon is hidden, for example behind the camera notch, launch Tiro again from Spotlight or Finder to open its window. Release builds check for updates once a day and ask before installing; you can also use **Settings → General → Check for updates …**.

## How it works

### Detection

Core Audio reports for every process whether it is currently using the microphone or playing audio. Reading this needs no permission. Tiro maps helper processes (for example the Teams WebView helpers) to their app and polls every 2 seconds.

| | Desktop apps (Webex, Teams, Zoom) | Browsers |
|---|---|---|
| Start | Microphone **and** audio output of the app active for 6 s | Microphone of the browser active for 6 s |
| End | No audio output for 15 s, or the app quits | Microphone inactive for 15 s |
| Auto-record | On by default | **Off by default** (the mic in a browser can also be dictation or a voice message) |

- An app that is merely open (chat, background) does not trigger anything. Muting yourself does not end a desktop recording, because only the app's audio output is checked.
- If a desktop meeting and a browser meeting run at the same time, the desktop app wins.
- **Browser limits:** Tiro records *all* audio of that browser, including other tabs. Safari's audio runs in a shared WebKit process, so Safari meetings are matched heuristically (the WebKit process that uses the microphone while Safari is running).
- **Manual recording:** the record button says **Record meeting** when a meeting is detected and **Record conversation** otherwise. A manual recording runs until you stop it and captures your microphone plus the audio of any open meeting app.
- **Stop recording** ends the recording; the same meeting is then not recorded again automatically.

### Recording and transcription

1. While recording, Tiro writes `meeting.wav` (16 kHz, mono, 16-bit) into a session folder, plus the separate levels of microphone and system audio.
2. When the meeting ends, the recording is finalised in the background (a meeting that follows right away is recorded immediately) and uploaded to your transcription provider in one pass, so speaker numbers stay consistent across the whole meeting.
3. Failed uploads are retried (3 attempts with backoff). If the provider is unreachable or the app was quit, the session stays on an "unfinished" list and is retried at the next launch, every 10 minutes and via **Retry now** in the menu. After a crash, the WAV header is repaired first.

**Long recordings** that exceed the provider's limit (documented, reported by your server, or learned from an "audio too long" response) are split into parts of nearly equal length. Each cut falls on the quietest moment within the last 60 seconds before the mark. The parts are transcribed one after another and merged with the correct time offsets. With voice recognition, Tiro links the same speaker across parts; without it, each part gets its own speaker numbers and the speaker window asks you to give the same people the same names.

### Speaker names and voice profiles

- **Meeting name:** if the recording starts during a calendar event (or up to 2 minutes before it), its title is suggested and its attendees become name suggestions. You can type or change the name at any time.
- **Your own voice:** the speaker who talks mostly while your microphone is clearly louder than the system audio gets your name ("My name" in Settings). This is reliable with headphones. In in-person conversations everyone talks into the microphone, so this needs voice recognition instead.
- **Voice profiles:** like faces in a photo library. Whenever you confirm a speaker's name, Tiro stores that speaker's voice embedding in the person's local profile (up to 30 samples). After each transcription, speakers are compared with the profiles; a match is filled in and marked "recognised · 82 %" until you confirm it. **Analyze voices** in the speaker window does this for older transcripts.
- Voice profiles require a speaker embedding model: the local engine (voice fingerprint model) or your own server with one (see below). Cloud providers return no embeddings, so voice recognition is unavailable with them. Embeddings are only compared with profiles learned by the same model.
- **Settings → People** lists all known names and whether a voice is stored. You can delete a person (name and voice), delete all voice profiles, or turn voice recognition off.

### Menu, mini timeline and large window

- **Menu:** status and detection, the record button with the **Auto-record** switch, and the latest meeting with a name field per speaker, suggestions and an audio sample. The header opens the last 8 meetings (with the number of unnamed speakers); **Open older transcript …** (⌘O) opens any transcript JSON.
- **Mini timeline:** a colour strip under the meeting name shows who spoke when; click to listen from that point.
- **Large window** (arrow icon next to the name): a timeline per speaker, name fields with suggestions (you, calendar, people), text and audio samples, and the transcript in speaker blocks; click a timestamp to play from there. Changes are saved automatically to the JSON and the Markdown is regenerated.

## Transcription providers

Choose the provider in **Settings → Transcription**. All providers produce the same transcript format (words with timestamps and speakers).

| | On this Mac | Own server (NeMo-Speech.cpp) | ElevenLabs | Deepgram |
|---|---|---|---|---|
| Audio goes to | Nowhere (local engine on `127.0.0.1`) | Your server | ElevenLabs (`api.elevenlabs.io`) | Deepgram (`api.deepgram.com`) |
| Model | Your choice per task (default: Nemotron 3.5 ASR) | Whatever the server has loaded | `scribe_v3` (configurable) | `nova-3` (configurable) |
| Language | Model | Server model | Automatic, or set a code | Automatic, or set a code |
| Word timestamps | Yes | Yes | Yes | Yes |
| Speaker diarization | Yes | Yes, if the server has a diarization model | Yes | Yes |
| Voice recognition | Yes (TitaNet voice fingerprint) | Yes, with a speaker embedding model | No | No |
| Max length per request | As reported by the engine (default 60 min) | As reported by the server, otherwise learned | 15 h / 5 GB | 2 GB (about 17 h of Tiro audio) |
| API key | – | Optional (Bearer) | Required | Required |

**On this Mac.** Tiro itself contains no engine and no models. When you choose this provider and click **Install**, Tiro downloads the macOS package of [NeMo-Speech.cpp](https://github.com/muthmann/NeMo-Speech.cpp) from its GitHub releases (`nemo-speech-<version>-macos-arm64.tar.gz`, about 2.5 MB; the newest release with a macOS package, pre-releases included), verifies it against the published SHA-256 checksum, unpacks it to `~/Library/Application Support/NeMoSpeech/<version>/` and points the link `current` at it. **Update to …** appears when a newer macOS package exists; **Remove …** deletes only what Tiro installed (each version folder carries a `.installed-by-tiro` marker) and asks whether to keep the downloaded models (default: keep). Tiro asks GitHub's public API for releases when you open these settings, click **Check** or **Install** (no account; GitHub allows 60 requests per hour per IP address, and Tiro says so when the limit is reached).

- **Models** belong to the pipeline and keep their own licenses. Settings lists every model for speech recognition, speaker separation and voice fingerprint with size, status and location, with **Download**/**Remove** buttons, the total disk use and the model folder (default `~/Library/Caches/NeMoSpeech/models`, as reported by `nemo-speech model list`). The defaults need about 940 MB: Nemotron 3.5 ASR (742 MB), Nemotron 3 Diarization (107 MB) and TitaNet-Large (88 MB). Before the first transcription, Tiro downloads missing models of your selection itself (the voice fingerprint only with voice recognition on); the menu shows the progress. You can also pick another model of the pipeline or your own GGUF file per task. Voice profiles only match recordings transcribed with the voice fingerprint model they were learned with; Settings warns when you pick a different one, and an own GGUF file always counts as a separate model.
- **Lifecycle.** The engine runs only when there is something to transcribe: Tiro starts `nemo-speech serve` on a free port on `127.0.0.1` with a random API key, waits until it has loaded the models (the first start can take about a minute; the menu shows "Starting local engine …"), uploads the recording, and stops the engine after 2 minutes without work and when Tiro quits. Long recordings are split like with your own server, using the engine's reported limit (default 60 min). If the engine crashes, the menu shows the error and the recording is retried later, not in a loop. The engine's output goes to `~/Library/Logs/Tiro/engine.log`. **Check** and the indicator at the bottom of the menu show *not installed*, *model missing*, *ready*, *running* or *error*.
- **Advanced** (collapsed): another pipeline folder, **Use own program …** (an existing `nemo-speech`, for example your own build; Tiro then downloads no engine), another model folder (passed as `NEMO_SPEECH_MODEL_DIR`) and the GitHub repository that provides the releases.

**Own server.** Tiro is built for [NeMo-Speech.cpp](https://github.com/muthmann/NeMo-Speech.cpp), a C++ runtime for NVIDIA speech models with an OpenAI-compatible API. Run it with `serve` (Tiro's default URL is `http://127.0.0.1:8100`). Tiro checks `GET /health` and `GET /v1/models` at launch, every minute and on **Check**, and uploads to `POST /v1/audio/transcriptions` with word timestamps and diarization. For voice recognition, start the server with a TitaNet speaker model (`--spk-model <titanet>.gguf`); the fork linked above provides this. If the server runs on your Mac or in your network, no audio leaves your infrastructure. Use HTTPS for servers outside your Mac, because Tiro also allows plain HTTP.

**Cloud providers.** Settings shows a clear notice that the recording is sent to the provider. **Check** only validates the API key. Tiro uses the providers' default global endpoints and does not set provider-specific retention options; configure data retention in your provider account.

## AI title & summary

Off by default (**Settings → AI**). When on, Tiro sends the finished transcript (compact, as `[mm:ss] Name: text`) to a language model and gets back a short title and a summary with decisions and action items. Transcription never depends on it; errors only show in the menu.

| Connector | Runs | Default URL |
|---|---|---|
| Ollama | Locally | `http://localhost:11434/v1` (native `/api/chat` with your context size) |
| LM Studio | Locally | `http://localhost:1234/v1` |
| OpenAI | Cloud | `https://api.openai.com/v1` |
| OpenRouter | Cloud | `https://openrouter.ai/api/v1` |
| Mistral | Cloud | `https://api.mistral.ai/v1` |
| Custom URL | Depends on the URL | Any OpenAI-compatible `/chat/completions` endpoint |
| Anthropic | Cloud | `https://api.anthropic.com/v1` (Messages API) |

- There is no built-in model: **Check** lists the models the service offers, or you type one.
- If the URL is not `localhost`, Settings states that the transcript is sent to that service.
- **Timing:** the title is suggested right after the transcript, but only if the meeting has no name yet. The summary is created right after the transcript if all speakers are named, otherwise 8 seconds after the last open speaker gets a name. Both can be regenerated in the large window. If names change later, the summary is marked as outdated and only regenerated on request.
- **Long meetings** that do not fit the context window are summarised in parts, then merged.
- **AI label:** the Markdown shows the summary under "Summary (AI-generated)" with model, time and "may contain errors". The JSON stores `summary.model` and `summary.createdAt`, and an AI title is marked `"titleSource": "ai"` until you edit it.
- The title and summary prompts are editable (placeholders such as `{transcript}`, `{participants}`, `{myName}`).

## Agents & command line

Coding agents can read your transcripts through the `tiro` command and the `tiro-meetings` skill, for example to answer "What did we decide in the last meeting?" or to work through your action items. Both are read-only, and Tiro itself sends nothing anywhere. What the agent does with the content depends on the agent (see [Privacy](#privacy)).

**Command line.** The `tiro` command is built into the app binary. **Settings → Automation → Command line** creates `~/.local/bin/tiro` as a symlink (and shows the line to add to your shell profile if that folder is not in your `PATH`). Without the link: `/Applications/Tiro.app/Contents/MacOS/Tiro help`.

```bash
tiro list [-n 10] [-q TEXT] [--all]   # meetings, newest first (JSON)
tiro show [REF]                       # transcript as Markdown; the header line names which speaker is you
tiro info [REF]                       # metadata (JSON)
tiro path [REF]                       # path to the Markdown transcript
tiro summary [REF] [--json]           # AI summary (exit code 3 if there is none)
tiro search TEXT [-n 20] [--in REF]   # full-text search (JSON)
```

`REF` is `1` (newest), `2`, …, a date (`2026-12-08`), a session folder name, or text from the title, session or a speaker name. Errors are JSON on stderr with a non-zero exit code. `tiro` reads the same folders as the app; `TIRO_MEETINGS=<folder[:folder]>` overrides them.

**Agent skill.** **Settings → Automation → Agents** installs, updates or removes the `tiro-meetings` skill (Agent Skills format) for the agents it finds on your Mac:

| Agent | Installed to |
|---|---|
| Claude Code | `~/.claude/skills` |
| Codex | `~/.agents/skills` |
| OpenCode | `~/.agents/skills` |
| Gemini CLI | `~/.agents/skills` |
| Antigravity | `~/.gemini/config/skills` |

Tiro marks its copies with a `.installed-by-tiro` file and only updates or removes folders with that marker. Delete the marker to keep your own edits.

**Custom command after each transcript** (advanced, Settings → Automation): a shell command that receives the `.md` and `.json` paths as `$1`/`$2` and the variables `TIRO_TRANSCRIPT_MD`, `TIRO_TRANSCRIPT_JSON`, `TIRO_AUDIO`, `TIRO_TITLE` and `TIRO_SESSION`.

## Settings

| Tab | Main options (defaults in brackets) |
|---|---|
| General | My name [first name of your macOS account] · Record meetings automatically [on] · Also record browser meetings automatically [off] · Meeting name & attendees from calendar [on] · version, logs, update check |
| Recording | Mic gain [1.0] · Filter speaker echo (beta) [off] · storage locations for recordings and transcripts · Delete recordings after 7/30/90 days [never] |
| Transcription | Provider [own server] · server URL [`http://127.0.0.1:8100`] and API key · local engine: install/update/remove, models per task, model downloads, advanced folders and release source · cloud API key, model, language · capabilities and max length |
| People | Recognize speakers by their voice [on] · names and voice profiles |
| AI | Title & summary with AI [off] · connector, URL, API key, model, context window · automatic title/summary [on, once AI is enabled] · prompts |
| Automation | Agent skill · `tiro` command · custom command after each transcript [none] |

API keys are stored in the macOS Keychain, one entry per service.

## Files & data locations

By default everything lives in one session folder per recording, `~/Library/Application Support/Tiro/meetings/YYYY-MM-DD_HH-MM_<app>/`. You can move recordings and transcripts to other folders (Settings → Recording → Storage locations); changes apply from the next recording.

| File | Content | Location |
|---|---|---|
| `meeting.wav` | Full recording (16 kHz mono) | Session folder (or your recordings folder) |
| `transcript.md` / `.json` | Transcript; the JSON (words, timestamps, speakers, names, summary) is the source of truth. Named `YYYY-MM-DD_HH-MM_<title>.*` once the meeting has a name. | Session folder (or your transcripts folder) |
| `meta.json` | Meeting name and calendar attendees | Session folder |
| `levels.f32` | Mic and system audio levels per 100 ms (used to detect your voice and find quiet cut points) | Session folder |
| `speaker-embeddings.json` | Voice embedding per speaker (only with a speaker model) | Session folder |
| `session.log` | Log of that recording | Session folder |
| `voice-profiles.json` | Voice profiles (readable only by your user) | `~/Library/Application Support/Tiro/` |
| `tiro.log` | App log, rotating (5 MB, 5 generations) | `~/Library/Logs/Tiro/` |
| `engine.log` | Output of the local engine (trimmed above 5 MB) | `~/Library/Logs/Tiro/` |
| Local engine | `<version>/` (with `.installed-by-tiro`) and the link `current` | `~/Library/Application Support/NeMoSpeech/` (Settings → Transcription → Advanced) |
| Models of the local engine | GGUF files managed by the pipeline | `~/Library/Caches/NeMoSpeech/models/` or your model folder |
| `engine.pid` | Process ID of a running local engine (to stop it after a crash of Tiro) | `~/Library/Application Support/Tiro/` |
| Settings, unfinished sessions | macOS preferences | `defaults read dev.uthmann.tiro` |
| API keys | Keychain items | Service `dev.uthmann.tiro` |

**Retention.** Tiro keeps everything until you delete it. With "Delete recordings" set, `meeting.wav` of fully transcribed sessions is moved to the Trash after 7, 30 or 90 days; transcripts, embeddings and voice profiles stay. Deleting a person in Settings → People removes their name and voice profile but does not change existing transcripts.

**Delete everything.** Quit Tiro, then:

```bash
rm -rf ~/Library/Application\ Support/Tiro   # recordings, transcripts in session folders, voice profiles
rm -rf ~/Library/Logs/Tiro
rm -rf ~/Library/Application\ Support/NeMoSpeech   # local engine (if Tiro installed it)
rm -rf ~/Library/Caches/NeMoSpeech                # models of the local engine – also used by your own NeMo-Speech.cpp, if any
defaults delete dev.uthmann.tiro
rm -f ~/.local/bin/tiro
```

Also delete your custom recordings/transcripts folders (if set), the `tiro-meetings` skill folders listed above, the Keychain items for `dev.uthmann.tiro` (Keychain Access), and `/Applications/Tiro.app`. `tccutil reset All dev.uthmann.tiro` removes the granted permissions. Empty the Trash if recordings were moved there.

## Privacy

Tiro has no account, no analytics and no telemetry. Data leaves your Mac only as listed here:

| Data | Leaves your Mac? | When | To whom |
|---|---|---|---|
| Meeting audio | Only for transcription | After the meeting (and on retries) | The server you configured, or ElevenLabs / Deepgram; never with the local engine |
| Speaker audio samples (up to 60 s per speaker) | Only on **Analyze voices** | When you click it | Your own server only (stays on your Mac with the local engine) |
| Release check and engine download | Only with the local engine | When you open its settings, click **Check**, **Install** or **Update** | GitHub (sees your IP address) |
| Model downloads | Only with the local engine | Before the first transcription or when you click **Download** | The model's source, usually Hugging Face or GitHub (sees your IP address) |
| Transcript text, title, speaker names | Only if AI is enabled | After the transcript, or when you click Summarize/Regenerate | The language model you configured: stays local with Ollama/LM Studio, otherwise the cloud provider |
| Update check | Release builds only | Once a day, or on request | GitHub (sees your IP address and app version) |
| Transcripts read by agents | Depends on the agent | When you ask the agent | Whatever model provider your agent uses |
| Output of your custom command | Depends on your command | After each transcript | Wherever your command sends it |
| API keys | Only to their own service | With each request | That service |

**Never leaves your Mac:** voice profiles and speaker embeddings, calendar data (read locally; the title and attendee names are saved in the session), recordings that are not sent for transcription, and logs (they contain technical events, file paths and session names, and stay local unless you share them). Tiro only asks your own server to transcribe and return results; whether the server keeps anything (logs, uploads) depends on how you run it.

## Legal & responsible use

Tiro records audio. Whether you may use it depends on where you and the other participants are and on the context. **You are responsible for using Tiro lawfully.**

**Know the defaults.** Tiro starts recording Webex, Teams and Zoom meetings **automatically** as soon as it detects one (browser meetings only if you enable that), and **voice recognition is on**: with a server that provides speaker embeddings, every name you confirm stores that person's voice profile. Turn auto-recording off with the **Auto-record** switch in the menu or in **Settings → General**, and voice recognition in **Settings → People → Recognize speakers by their voice**.

**Get consent before you record.** Unlike the built-in recording of Webex, Teams or Zoom, Tiro shows other participants no recording indicator. Tell everyone at the start, give them a chance to object, and don't record if anyone does. The same applies to in-person conversations.

- **Germany/EU:** Recording the non-public spoken word without authorisation is a criminal offence in Germany (§ 201 StGB). Deleting the audio afterwards and keeping only the transcript does not change that. Outside purely private use the GDPR applies: you need a legal basis and must inform participants (Art. 6, 13 GDPR).
- **USA:** Several states (for example California, Florida, Illinois, Maryland, Massachusetts, Pennsylvania, Washington) require the consent of all parties. Austria, Switzerland and the UK have their own rules.

**Voice profiles are biometric data.** Recognising people by their voice means processing biometric data to uniquely identify them (Art. 9 GDPR). Only create a profile with the person's explicit consent, and delete it on request (Settings → People). Illinois' BIPA requires informed written consent for voiceprints and provides statutory damages. Under the EU AI Act, identifying speakers against a stored voice database may be classified as a high-risk use (obligations for such systems apply from 2 December 2027). Voice profiles never leave your Mac.

**At work, ask first.** In Germany, tools that can monitor employees usually require the agreement of the works council (§ 87(1) no. 6 BetrVG) or staff council, plus a data protection review (possibly a DPIA). Your employer's confidentiality rules apply.

**Cloud providers mean your data leaves your device.** If you enable ElevenLabs, Deepgram, OpenAI, OpenRouter, Mistral or Anthropic, audio or transcripts are sent to these companies (mostly in the USA). For professional use you need a data processing agreement (Art. 28 GDPR) and a valid transfer mechanism. Prefer EU endpoints and zero-retention settings where offered, or use a self-hosted server and local models. Never send content covered by professional or official secrecy. The same applies to agents that read your transcripts.

**AI summaries are machine-generated** and can be wrong; Tiro labels them as AI-generated. Check them before you rely on or share them.

**No warranty, no legal advice.** Tiro is provided "as is", without warranty or liability, as set out in the [LICENSE](LICENSE). This section is not legal advice; if in doubt, ask your data protection officer or a lawyer.

### Responsible use checklist

- [ ] Inform all participants before recording, for example with a note in the meeting chat:
  > Heads-up: I'm recording this meeting with Tiro to create a transcript for my notes. It is processed on my own server and not shared. If you'd rather not be recorded, tell me and I'll stop.
- [ ] Stop recording if anyone objects.
- [ ] Get explicit consent before creating someone's voice profile, and delete it on request. Turn voice recognition off if you can't get consent.
- [ ] Check your workplace rules and, where one exists, involve the works or staff council.
- [ ] Prefer a self-hosted server and local models for confidential content.
- [ ] Don't use cloud providers for content under professional or official secrecy.
- [ ] Delete recordings you no longer need (or set "Delete recordings" in Settings → Recording).

## Building from source

Requires Xcode with Swift 6 (developed with Xcode 27 / Swift 6.4); `build.sh` uses `xcstringstool` and `vtool` from Xcode.

```bash
git clone https://github.com/muthmann/tiro.git && cd tiro
swift build          # debug build; the binary also works as the CLI
swift test           # unit tests (parsing, chunking, CLI, AI, agent installer, local engine, localization)
./build.sh           # release build → dist/Tiro.app (bundle, Info.plist, icon, Sparkle, localizations, signing)
open dist/Tiro.app
```

- **Configuration:** `app.env` (checked in, no secrets) defines the app name, bundle ID, minimum macOS version, the Sparkle public key and the GitHub repository that serves updates (`GITHUB_REPO`). If you distribute a fork, change `BUNDLE_ID` (and `TiroCLI.fallbackDefaultsDomain`, which must match), `GITHUB_REPO` and use your own Sparkle key. `./build.sh` builds without update checks; `./release.sh` turns them on (`ENABLE_UPDATES=1`). An optional, git-ignored `release.env` holds local release settings such as the signing identity.
- **Signing:** without a signing identity `build.sh` signs ad hoc, and macOS then resets the granted permissions with every new build. To keep them, create a stable self-signed identity with `scripts/create-signing-cert.sh` and set `SIGN_IDENTITY` in `release.env`.
- **Localization:** all UI text lives in the String Catalog `Localization/Localizable.xcstrings`; English is the development language (the English text in the code is the key). After changing UI text, run `scripts/sync-strings.sh` to add new keys, then add the translations (in Xcode or by editing the JSON). `swift test` fails while a translation is missing.
- **Adding a language:** add its translations to the catalog, add the language code to `LOCALIZATIONS` in `build.sh`, and add an `InfoPlist.strings` block there for the permission texts.

## Known limitations

- Meetings in which the app never opens the microphone (for example listening to a webinar without joining audio) are not detected; use **Record conversation**.
- Pre-join screens that already activate microphone and audio may start the recording a few seconds early.
- Browser recordings include the audio of all tabs of that browser. Safari detection is heuristic.
- Switching audio devices during a recording restarts the capture, which can cause a short gap.
- Detecting your own voice by microphone level is reliable only with headphones. **Filter speaker echo (beta)** for loudspeaker setups has not been tested in real meetings yet.
- Voice recognition needs the local engine or your own server with a speaker embedding model. Without it, recordings split into parts get separate speaker numbers per part.
- The local engine needs memory while it runs (roughly the size of the loaded models) and its first start takes up to a minute.
- Diarization quality and the maximum number of speakers depend on the server's model.
- The ElevenLabs and Deepgram adapters are built from the providers' documentation and tested with sample responses, but have seen little use against the live services. Deepgram aborts requests after 10 minutes of processing; very long recordings are untested.
- Release builds are not notarized by Apple (first launch needs **Open Anyway**) and are arm64 only.
- Ad-hoc signed builds may ask for Keychain access after an update ("Always Allow").

## Third-party software & models

| Component | Used for | License |
|---|---|---|
| [Sparkle](https://sparkle-project.org) | Automatic updates (bundled) | MIT-style; includes components under BSD, MIT and zlib-style licenses ([LICENSE](https://github.com/sparkle-project/Sparkle/blob/2.x/LICENSE)) |

Tiro ships no speech engine and no speech or language models. The NeMo-Speech.cpp engine (Apache-2.0), whether your own server or the package Tiro downloads from its GitHub releases for the local engine, runs models that keep their own licenses, for example:

| Model | Purpose | License |
|---|---|---|
| [NVIDIA Parakeet-TDT-0.6B-v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) | Speech recognition | CC-BY-4.0 |
| [NVIDIA Nemotron 3.5 ASR Streaming 0.6B](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b) | Speech recognition | OpenMDW-1.1 |
| [NVIDIA Nemotron-3-Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) | Speaker diarization | OpenMDW-1.1 |
| [NVIDIA TitaNet-Large](https://huggingface.co/nvidia/speakerverification_en_titanet_large) | Speaker embeddings (voice recognition) | CC-BY-4.0 |

Attribution: voice recognition uses "TitaNet-Large" (`speakerverification_en_titanet_large`) by NVIDIA, licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/), converted to GGUF format for NeMo-Speech.cpp.

ElevenLabs, Deepgram, OpenAI, OpenRouter, Mistral, Anthropic and any other service you connect are governed by their own terms and privacy policies, which you accept with your account there.

## Trademarks

Webex, Microsoft Teams, Zoom, Google Meet, Jitsi, Chrome, Edge, Brave, Arc, Vivaldi, Opera, Firefox, Safari, macOS, ElevenLabs, Deepgram, OpenAI, Codex, OpenRouter, Mistral, Anthropic, Claude, Claude Code, Gemini, Antigravity, OpenCode, Ollama, LM Studio and NVIDIA are trademarks of their respective owners. Tiro is an independent project and is not affiliated with, endorsed by or sponsored by any of them.

## License

See [LICENSE](LICENSE).
