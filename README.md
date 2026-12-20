<div align="center">

<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/amai-wordmark-dark.svg">
    <img src="docs/assets/amai-wordmark.svg" alt="Amai" width="240">
  </picture>
</h1>

**Ambient Personal AI**

Every AI assistant starts by asking you to explain yourself again.<br>
Amai follows your day-to-day activity in the background and builds up personal context<br>
that its built-in assistant and your other AI agents can use. Local first, open source, under your control.

[![Release](https://img.shields.io/github/v/release/Penrose0v0/Amai?label=release&color=2f6feb)](https://github.com/Penrose0v0/Amai/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](src/node/macos/Package.swift)
[![MCP](https://img.shields.io/badge/MCP-read--only-6e40c9)](docs/mcp.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

**English** · [简体中文](README.zh-CN.md) · [日本語](README.ja.md)

https://github.com/user-attachments/assets/e37c3621-7a5b-4beb-a040-862892749546

<sub>Screenshots and the video show synthetic sample data from <a href="eval/samples/">eval/samples/</a>, not a real person's activity.</sub>

</div>

---

## Quick start

```bash
brew install --cask Penrose0v0/tap/amai
```

Or download the zip from [GitHub Releases](https://github.com/Penrose0v0/Amai/releases/latest). Requires an Apple Silicon Mac with macOS 15 or later; see [Install](#install) for details.

## Why Amai

Most AI assistants know only what you type into them. Each new chat, and each new tool, starts with the same paragraph about what you are working on, what you decided last week and what is on your screen right now.

Amai is an Ambient Personal AI that builds this context for you. It keeps up with what you do, turns it into an activity log and long-term memory, and makes that memory available where you need it: in its own assistant, and in the agents you already use.

| | |
|---|---|
| 🌙 **Ambient** | No journaling, no prompts. Amai records what is on your screen and writes the activity log itself. |
| 🧠 **Continuous context** | Daily activity becomes long-term memory of your projects, decisions, habits, goals and the people you work with, so context carries over from one day to the next. |
| 💬 **Built-in assistant** | One shortcut opens a chat that already knows what is on your screen and can answer from your memory, with sources. |
| 🤖 **Agent ready** | A read-only MCP server lets Claude Desktop, Claude Code and other agents search your memory, within the access you grant each of them. |
| 🔒 **Local first** | Everything Amai records is stored in a database on your Mac. The model that turns it into memory is your choice: a model running on your own Mac, or a cloud service after you confirm what will be sent. |
| 📝 **Yours to read and export** | You browse, edit and delete memory in the app. A Markdown copy in `~/.amai/memory` is refreshed every 10 minutes, and you can export Markdown or JSON at any time. |
| 🔍 **Traceable** | Every remembered item links back to the activities and screen records it came from. |

## Features

These are the features in **v0.3.0**, the current release. The next version, now in development, removes the built-in local models: models are connected through a subscription, an API key or a model service you run yourself. Where it differs from v0.3.0, this is noted.

The main window has three pages, one for each layer of what Amai keeps: **Activity** (what you did), **Memory** (what Amai learned from it) and **Screen History** (what Amai actually saw).

### Activity

About every 20 minutes, the memory model turns new screen records into activities, each with a time range, a title, a summary, the apps involved and a screenshot from that time. The Activity page shows one day at a time; opening an activity shows its evidence and lets you edit or delete it. Time away from the computer and paused periods appear as quiet single lines.

<p align="center"><img src="docs/assets/screenshots/en/activity.png" alt="Amai screenshot: a day of activities" width="860"></p>

<table>
  <tr>
    <td width="50%"><img src="docs/assets/screenshots/en/activity-evidence.png" alt="Amai screenshot: an activity and its evidence"></td>
    <td width="50%"><img src="docs/assets/screenshots/en/activity-search.png" alt="Amai screenshot: searching activities"></td>
  </tr>
  <tr>
    <td align="center"><sub>An activity and its evidence</sub></td>
    <td align="center"><sub>Search</sub></td>
  </tr>
</table>

### Long-term memory

After each day ends, Amai updates long-term memory in six areas: **General**, **Work**, **Social**, **Goals**, **Health** and **Finance**.

- Every item needs evidence. Open an item to see where it came from and jump to the activity or the screen record behind it.
- You can add, edit, confirm, retire and delete items, and change how private each one is. Items you wrote, edited or confirmed are protected: Amai will not rewrite or remove them.
- Earlier versions of an item are kept as history.
- Social memory is organized by person. Amai never merges two people on its own; it can suggest a merge, and you decide. A merge can be undone.
- A Markdown copy of your memory is written to `~/.amai/memory` every 10 minutes. It is an export: editing those files does not change your memory, and a file you have edited is never overwritten.

<table>
  <tr>
    <td width="50%"><img src="docs/assets/screenshots/en/memory-work.png" alt="Amai screenshot: work memory grouped by project"></td>
    <td width="50%"><img src="docs/assets/screenshots/en/memory-evidence.png" alt="Amai screenshot: where a memory item came from"></td>
  </tr>
  <tr>
    <td align="center"><sub>Work memory, grouped by project</sub></td>
    <td align="center"><sub>Every item links back to where it came from</sub></td>
  </tr>
</table>

### Screen History

Amai keeps what it saw as searchable records: for each window, the app name, the window title and the text in it, plus a screenshot with sensitive content blacked out. You can browse by time and app, search the text, and delete any time range. Deleting a time range also removes the activities and memory items that had no other evidence; a preview shows what will go before you confirm.

<p align="center"><img src="docs/assets/screenshots/en/screen-history.png" alt="Amai screenshot: Screen History" width="860"></p>

Screen history does not depend on any model. If no memory model is set up, or the model fails, recording and search keep working.

### Built-in assistant

Press **⌘⇧Space** in any app to open the chat panel. The shortcut can be changed in Settings.

- **It knows what you are looking at.** Each question carries the current app, window title, selected text and the text on screen. A toggle next to the input attaches a screenshot as well.
- **It answers from your memory.** Amai retrieves the relevant activities and memory items before the model is called, so even a small model can answer "what did I work on last Tuesday?". The memory it used is listed under the answer, and each source opens in the main window.
- **Semantic search is optional.** With an embedding model set up, a question also finds memory that is worded differently or written in another language. Without one, or while it is unavailable, retrieval falls back to keywords. In v0.3.0 this is a small local model (Qwen3-Embedding-0.6B, ~330 MB) downloaded in Settings. From the next version it is any service with an OpenAI-compatible `/embeddings` endpoint, such as Ollama, llama.cpp or LM Studio on your Mac, or OpenAI. You can skip it during onboarding, changing the model rebuilds the index automatically, and external agents' `search_memory` uses the same search.
- **It works on selected text across apps.** Select text anywhere, then open the panel: translate, polish, explain and summarize appear as one-click suggestions, or ask your own question about the selection. Answers can be copied or regenerated.
- **It starts preparing early.** Opening the panel reads the screen and prepares memory retrieval while you type. In v0.3.0 it also warms up the local model: on an M5 Pro with Gemma 4 E4B, the first word arrived about 0.2 s after submitting, compared with about 2 s without this preparation.
- **You choose the model.** There is no default: pick your own API key or model service (Anthropic, or any OpenAI-compatible endpoint), a ChatGPT subscription or a Claude subscription; v0.3.0 also offers its built-in local models. Until you do, the assistant stays off. You also choose which memory areas it may read; Health and Finance are closed by default.
- **It is read-only.** The assistant does not change your memory and does not act in other apps. Conversations are stored on your device and can be deleted in Settings.

### Models

Capturing the screen and reading its text needs no model. A model is used for two things, and you choose each one separately.

**The memory model** turns screen records into activities and long-term memory, and decides how private each piece of content is. Amai preselects no source. From the next version there are three:

- **API key or model service**: your own Anthropic or OpenAI API key, or any OpenAI-compatible endpoint, including a model server you run yourself such as Ollama, llama.cpp or LM Studio. For a custom endpoint the API key is optional.
- **ChatGPT subscription**: through the official *Sign in with ChatGPT*.
- **Claude subscription**: through the Claude Code you are signed in to on this Mac.

A model service at `localhost` or another loopback address counts as on your Mac: nothing leaves your device and no confirmation is needed. Any other address, including one on your local network, is treated like a cloud service. With a cloud source, the memory model reads your screen records directly, so Amai shows what will be sent and asks you to confirm before it is ever called (see [Privacy](#privacy)). You can also leave the choice for later: Amai then only keeps screen history and generates no memory until you pick a model in Settings.

What has been validated: as of v0.3.0, memory generation has been run on real data over a long period only with the Claude subscription (Claude Code, Sonnet). The local model and the ChatGPT subscription were run on synthetic test data. The API key path, which model services also use, has not yet been tested for memory generation with a real service.

**Local models in v0.3.0.** v0.3.0 has a fourth source: a Gemma model running on your Mac with [MLX](https://github.com/ml-explore/mlx-swift), downloaded in Settings. The next version removes this built-in inference. To keep everything on your Mac, run a model server and choose it as a model service. If you used a local model, the memory model and the assistant stay unset after upgrading until you choose a source; screen history keeps being recorded in the meantime.

| Model | Download | Memory |
|---|---|---|
| Gemma 4 E2B | ~2 GB | ~3 GB |
| Gemma 4 E4B | ~5 GB | ~8 GB |
| Gemma 3 12B | ~8 GB | ~10 GB |
| Gemma 4 26B | ~16 GB | ~18 GB |

<p align="center"><img src="docs/assets/screenshots/en/memory-model.png" alt="Amai screenshot: choosing the memory model" width="520"></p>

**The assistant's model** is chosen separately, from the same sources. In v0.3.0, if it is the same local model as the memory model, the two share one copy in memory; a local assistant model stays loaded while Amai runs so that the panel responds immediately, so count its memory as permanently in use.

### More

- **First-run onboarding** covers languages, what is recorded and where data goes, permissions (Screen Recording is required, Accessibility is optional), the memory model and the assistant (which you can skip). Nothing is recorded until you finish it.
- **In-app upgrade from 0.2.x** (v0.3.x): the first launch after upgrading backs up and migrates your existing memory into the database before anything else starts (see [Upgrading from 0.2.x](#upgrading-from-02x)). From the next version, upgrade to 0.3.x first.
- **Menu bar app**: pause or resume recording at any time; the icon always shows the current state, and turns blue when a new version is available. For a Homebrew install, **Update to vX** in the menu upgrades and reopens Amai.
- **All displays** are captured.
- **Three languages** (简体中文, English, 日本語) for the interface, set separately from the language memory is written in.

## How it works

```mermaid
flowchart LR
    A["Perception<br/>window-level capture<br/>OCR · Accessibility text"] --> B["Bridge<br/>mask credentials<br/>deduplicate"]
    B --> C[("Main database<br/>screen history<br/>activities · memory")]
    G["Memory generation<br/>the memory model you chose"] <--> C
    C --> H["Markdown export<br/>every 10 minutes"]
    C --> D["Built-in assistant<br/>memory retrieval<br/>+ current screen"]
    C --> E["External agents<br/>read-only MCP<br/>per-client grants"]
    C --> F["You<br/>Activity · Memory<br/>Screen History"]
    A -. "live screen read" .-> D
```

1. **Perception** takes a screenshot when something happens (a click, a pause in typing, the end of a scroll, an app switch), and otherwise every 10 seconds (longer on battery). For each visible window it reads the text with Apple Vision OCR and, if you granted Accessibility, directly from the window. Windows that did not change are not read again. No model is involved.
2. **The Bridge** masks credentials, marks content that must never go to a cloud model, removes duplicates and writes the result to the main database. Screenshots are stored only after sensitive regions are blacked out. This is the only path into the store, and it works with or without a memory model.
3. **The main database** (SQLite, on your Mac) holds screen history, activities, long-term memory, people, the links between them, and a privacy level for every piece of content. Every read states who is asking: you, Amai's own model, or an external agent with a grant.
4. **Memory generation** runs the memory model you chose as an agent with a fixed set of tools. About every 20 minutes it writes activities; after each day ends it updates long-term memory. Every write is checked by code (evidence required, no credentials, no rewriting what you edited) before it is stored.
5. **Markdown export** writes your memory and activities to `~/.amai/memory` every 10 minutes.
6. **Built-in assistant** answers in one fixed pass: it reads the current screen, retrieves memory (the activities of any day you mention, plus keyword and optional semantic search), and calls the model once. It only reads.
7. **External agents** read through the read-only MCP server, limited to what you granted each client.

From the next version, the main database and everything that works on it (memory generation, retrieval for the assistant, the MCP server, the Markdown export) run in a separate background process, the **Amai Hub** (`amai-hub`, shipped inside the app and started by it). The app itself is a **Node**: it captures the screen, masks credentials, marks content that must never go to a cloud model, and hands the result to the Hub. In the app, the Hub runs on the same Mac.

More detail: [architecture](docs/architecture.md) · [memory system](docs/memory.md).

## Privacy

Amai sees your screen, so privacy is built into the design rather than added as a setting.

- **What is kept, and for how long.** Screen text is kept on your Mac until you delete it (you can set a retention period in Settings → Privacy). Screenshots are kept for 30 days by default, with sensitive content blacked out before they are saved. The unredacted raw screen buffer is temporary: at most 72 hours or 2 GB, whichever comes first.
- **Sensitive moments are skipped.** Nothing is captured while you type into a password field. Password managers (1Password, Bitwarden, KeePassXC, Keychain Access), other apps you exclude and private browsing windows are blacked out. If an exclusion can't be confirmed, the frame is dropped.
- **Keystrokes are never recorded.** Amai notes only that there was activity, app switches and how long you have been idle.
- **Credentials are masked** in screen text before it is saved, and logs contain counts and timings only, never screen content.
- **With a memory model on your Mac, nothing leaves your Mac.** In v0.3.0 that is the built-in local model; from the next version, a model service at `localhost` or another loopback address.
- **With a cloud memory model, screen text is sent to the service you chose.** From the next version this includes a model service at any other address, even one on your local network. To generate memory, the model searches and reads your screen records: on-screen text, window titles and app names, along with existing activities and memory, may be sent to that service. Never sent: passwords, keys, tokens and other credentials, and the contents of password managers. Screenshots are sent only if you allow images for the cloud model in Settings → Privacy, which is off by default. You confirm this once per model, and again if you change the model. If a cloud call fails, Amai does not fall back to another model.
- **Privacy levels.** Content that must never go to a cloud model (credentials, password managers) is detected by local rules before it is stored. Everything else gets a level that decides how far it may be opened to external agents; unclassified content is not opened to them at all. You can change any level.
- **A cloud assistant sends only what a conversation needs.** If you pick a cloud model for the assistant, Amai shows what will be sent and asks you to confirm once: your questions and the conversation, selected text, the current app name and on-screen text, a screenshot only when you attach one, and memory retrieved from the areas you allow. This happens only while you use the assistant. With a model on your Mac, none of it leaves your device.
- **An embedding service that is not on your Mac** (next version) receives the memory, activities and questions it computes vectors for, never credentials or Protected (L4) content, and is used only after you confirm it.
- **The assistant reads the screen only when you open it.** It follows the same exclusions as background capture, so it refuses while a password field or an excluded app is in front. Amai does not monitor the keyboard or your selections.
- **Amai's own connections.** Besides the model services you choose, Amai connects only to GitHub every 6 hours to check for a new version, which sends no personal data. v0.3.0 also connects to Hugging Face to download local models.
- **You can see and delete everything.** Browse what was recorded in Screen History, delete any time range, edit or delete any memory item, delete assistant conversations in Settings, and pause from the menu bar.

## Connect your AI agents (MCP)

Amai ships a read-only MCP server, `amai-mcp`, inside the app. It is **off by default**, and once it is on, each client still reads nothing until you grant it access.

| Tool | What it returns |
|---|---|
| `search_memory` | Matching memory items and activities, with their area, date and source dates |
| `get_timeline` | One day's activities and notes (`today`, `yesterday` or a date) |
| `get_memory` | One memory area, optionally a single section or project |
| `get_evidence` | What a memory item or an activity was derived from |
| `search_observations`, `get_observation` | Text that appeared on screen |

**1. Turn on the master switch** in `~/Library/Application Support/Amai/config.json`:

```json
"mcp": { "enabled": true }
```

From the next version the switch is kept by the Amai Hub. The setting in `config.json` is carried over on the first launch; after that, change it while Amai is running:

```bash
/Applications/Amai.app/Contents/MacOS/amai-hub settings --data-dir "$HOME/Library/Application Support/Amai/store" --mcp on
```

**2. Add Amai to your agent, giving the connection a client name:**

```bash
# Claude Code
claude mcp add amai -- /Applications/Amai.app/Contents/MacOS/amai-mcp --client claude-code
```

```jsonc
// Claude Desktop: ~/Library/Application Support/Claude/claude_desktop_config.json
{ "mcpServers": { "amai": { "command": "/Applications/Amai.app/Contents/MacOS/amai-mcp", "args": ["--client", "claude-desktop"] } } }
```

**3. Grant that client access** in Settings → Privacy: choose what it may read (activities, each memory area, screen history) and up to which privacy level. Grants take effect immediately and are enforced by the database, not by the agent's good behaviour. From the next version, granting a client access also creates the access token its `amai-mcp` connection uses; the agent's configuration stays the same.

The server never changes your memory. Whatever an agent reads is sent to that agent's model provider, so grant only what you are comfortable sharing. Full guide: [docs/mcp.md](docs/mcp.md).

> Upgrading from 0.2.x: the `mcp.categories` list from 0.2.x is not converted into grants. After the upgrade, external clients cannot read memory until you grant each of them access in Settings → Privacy.

## Use cases

- **"What did I actually do this week?"** Read the Activity page, or ask the assistant, instead of reconstructing your week from memory.
- **Pick up where you left off.** Project memory keeps decisions, open questions and progress, each linked to its evidence.
- **Find something you saw.** Search Screen History for a phrase that was on your screen last week.
- **Ask without setting the scene.** Open the assistant over whatever you are working on. It already has the screen, your selection and your memory.
- **Handle text where it is.** Select a paragraph in any app and translate, polish, explain or summarize it without switching windows.
- **Give agents real context.** Let Claude look up your current projects and goals before it answers, without pasting them in.
- **Own your history.** Your memory is in a database on your own disk, with a Markdown copy you can grep, version and back up however you like.

## Install

### Homebrew (recommended)

```bash
brew install --cask Penrose0v0/tap/amai
```

### Manual download

Download `Amai-<version>.zip` from [GitHub Releases](https://github.com/Penrose0v0/Amai/releases/latest), unzip it, move `Amai.app` to `/Applications` and run:

```bash
xattr -dr com.apple.quarantine /Applications/Amai.app
```

Amai is signed but **not yet notarized**. The Homebrew cask removes the quarantine flag for you; a manual download needs the command above.

### Requirements

- Apple Silicon Mac, macOS 15 Sequoia or later
- Disk space for screen history (text is kept until you delete it, screenshots for 30 days by default) plus up to 2 GB of short-term raw screen buffer
- v0.3.0 only, if you use its built-in local model for memory or for the assistant: the download (about 2 to 16 GB) and enough memory to run it (about 3 to 18 GB, see [Models](#models)). From the next version, a model server you run yourself has its own requirements.

### First run

Amai lives in the menu bar. Open it once to start onboarding. It explains what is recorded and where data goes, asks for Screen Recording permission (Accessibility is optional: with it, Amai reads window text directly and the assistant can read your selection), and lets you choose the memory model or leave that for later. Recording starts only when you click **Start recording** at the end. The assistant can be set up in the same flow or later in Settings.

### Upgrading from 0.3.x (next version)

The first launch after upgrading hands your existing database over to the Amai Hub. Nothing needs to be done: Amai backs up the database first and restores it if the takeover fails. Grants for external agents carry over. If you used a built-in local model, choose a new model source in Settings.

### Upgrading from 0.2.x

> This describes v0.3.x. From the next version, Amai no longer migrates 0.2.x data itself: install v0.3.x first and let it migrate, then upgrade. If the next version finds only 0.2.x data, it does not take it over, tells you to install v0.3.x first, and leaves your data untouched.

In 0.2.x your memory was a set of Markdown files. In 0.3.0 it lives in a local database, so the first launch after upgrading shows an upgrade window and does nothing else until you have gone through it:

1. **What changed.** How the screen is recorded, where memory is stored, and what a cloud memory model now receives.
2. **Back up and migrate.** Amai backs up your memory and settings, rehearses the migration in a temporary database and checks every item, then imports your memory and activity history. If anything fails or is interrupted before the migration is committed, your data is restored to what it was before, and 0.2.x can still read it.
3. **Permissions.** Screen Recording carries over; Accessibility is new and optional.
4. **Confirm the memory model.** Because a cloud memory model now reads screen text rather than only activity summaries and memory text, memory generation stays off until you confirm a model here. You can skip this and only keep screen history.

Good to know:

- Nothing is recorded until the migration has finished.
- If something cannot be carried over unchanged, the migration stops rather than lose content, and tells you which file and line.
- Nothing is deleted. Your old data and the backups stay on disk and take extra space until you remove them in Settings → Advanced.
- By default, screen text is now kept until you delete it and redacted screenshots are kept for 30 days. In 0.2.x, screenshots stayed only in the 72-hour buffer.
- `~/.amai/memory` becomes an export folder. Files in it that Amai did not write are listed for you before the migration and are left untouched.
- External MCP clients need new grants (see [above](#connect-your-ai-agents-mcp)).
- Going back to 0.2.1 remains possible: it reads the exported Markdown. It rewrites the settings file without the new sections, and changes it makes to the Markdown are not imported if you upgrade again.

### Your data

| Location | Contents |
|---|---|
| `~/Library/Application Support/Amai/` | The main database (screen history, activities, memory, people, access grants) and redacted screenshots; settings, the short-term raw screen buffer, search index and assistant conversations. After an upgrade from 0.2.x, also the old data and the upgrade backups. |
| `~/.amai/memory/` | Markdown export of your memory, refreshed every 10 minutes. Configurable. |

`brew uninstall --cask amai` removes only the app. `brew uninstall --zap --cask amai` also removes `~/Library/Application Support/Amai`, **including the main database**: screen history, activities and memory. The Markdown export in `~/.amai/memory` is never removed, and a later install of v0.3.x imports it again through the upgrade flow; screen history, evidence links, privacy levels and people are not part of the Markdown and cannot be restored from it.

## Status and roadmap

Amai is at **v0.3.0**, an early release built and used daily by its author. Expect rough edges. It runs on Apple Silicon Macs.

**Released**

- **v0.1.0**: screen capture, timeline and daily summary, long-term memory in Markdown, on-device models, cloud and subscription sources for memory organization, read-only MCP server, onboarding, three interface languages.
- **v0.2.0**: built-in assistant (chat panel, memory Q&A with sources, keyword and semantic retrieval, suggestions for selected text across apps), in-app update for Homebrew installs, new logo and icons.
- **v0.2.1**: fixes for switching the interface language.
- **v0.3.0**: a new architecture. Window-level capture with screen history kept as searchable records; a local database as the store for screen history, activities and memory, with Markdown as an export; memory written by an agent that must cite evidence; memory you can edit in the app; privacy levels and per-client grants for external agents; people as part of Social memory; a redesigned main window (Activity, Memory, Screen History); in-app migration from 0.2.x. Also: assistant retrieval fills a token budget instead of taking a fixed top six, recognizes more date expressions, and starts a new conversation when the panel is reopened after three minutes.

**Known limitations**

- Not notarized yet.
- Memory generation has been validated on real data with one model source so far, the Claude subscription (see [Models](#models)).
- Recognizing text in real time costs CPU: in the author's measurement, capture used about 41% of one core while recognizing, and about 1% when recognition was deferred. Recognition is postponed on low battery, in Low Power Mode and while you use the assistant, and caught up later.
- Memory imported from 0.2.x has no evidence links and mostly no privacy level yet, so external agents cannot read it until it is classified.
- Notes you wrote by hand in the 0.2.x Markdown files are imported and shown, but cannot be edited in the app yet.
- The assistant is only as good as its retrieval and its model. In the author's evaluation on v0.2 (31 days of real memory, 100 questions, Gemma 4 26B running locally), 61% of all questions were answered correctly: 55% of the answerable ones, while 93% of the unanswerable ones were correctly declined. This has not been re-measured on 0.3.0, where the assistant retrieves from the database.
- Cloud sources for the assistant have been tested less than the built-in local models of v0.3.0. Model services such as Ollama (next version) have not been evaluated with the assistant yet.
- Selected text cannot be read in every app (spreadsheet cells, for example), formulas are shown as raw LaTeX, and the shortcut is chosen from a few presets.
- The MCP master switch is turned on by editing a config file (from the next version, with a command). Per-client grants are in Settings.

**Planned**

- System audio and microphone transcription
- The MCP master switch in the Settings window
- Notarization
- Long-run stability and resource measurements

**Exploring, no commitment**

- Other platforms. An iOS screen-capture study and proof of concept exist in the repository; nothing has been measured on a device yet.
- Agent abilities on top of the assistant. Today it answers questions and does not take actions or write memory.

Details and progress: [docs/roadmap.md](docs/roadmap.md).

## Development

Requires macOS 15+, Xcode 26 and Swift 6 for the macOS app, and Go 1.27 for the Hub.

```bash
swift build --build-system native --package-path src/node/macos --scratch-path .build   # build the macOS app (Node)
(cd src/hub && go build ./...)   # build the Hub
./scripts/test.sh                # all tests; `./scripts/test.sh swift <filter>` or `./scripts/test.sh go <packages>` for a subset
./scripts/bundle.sh              # assemble the dev variant ".build/dev/Amai Dev.app" (with amai-hub and amai-mcp, signed)
open ".build/dev/Amai Dev.app"   # run (menu bar app)
./scripts/memory-preview.sh      # open the main window on synthetic sample data only
./scripts/verify-instance.sh     # check a fresh install or an upgrade in an isolated home (see docs/release.md)
```

`bundle.sh` signs with your "Apple Development" certificate if you have one, so Screen Recording and Keychain permissions survive rebuilds. Without one, it falls back to the self-signed `Amai Local Dev` certificate made by `./scripts/setup-dev-cert.sh`. Set `AMAI_SIGN_IDENTITY` to choose another identity. The dev variant has its own bundle id, data directory, memory directory, keychain prefixes and hot key, so it can run next to an installed Amai; `AMAI_VARIANT=official` builds the official identity ([docs/switch-to-host.md](docs/switch-to-host.md)). Release packaging is described in [docs/release.md](docs/release.md).

### Architecture

v0.3.0 is a single Swift app. In the next version, Amai is one **Hub** and one or more **Nodes** that talk only through a defined protocol: the Hub (Go) holds the main database and everything that works on it; a Node (today the macOS app, in Swift) captures, redacts and shows the interface. The app starts and supervises its own Hub; it no longer opens the database itself.

```text
src/
├── node/macos/               macOS app (Node), a Swift package
│   ├── Amai/                 Menu bar app, chat panel, settings, onboarding, wiring
│   ├── AmaiCore/             Data contracts, clock, logging, paths, egress gate
│   ├── AmaiPerception/       Capture triggers, window-level capture, OCR, Accessibility text, raw buffer, privacy policy, live screen reads
│   ├── AmaiSealing/          Credential masking, Protected (L4) detection and image redaction before anything leaves the capture device
│   ├── AmaiHubIngest/        Persistent outbox and uploader to the Hub
│   ├── AmaiHubClient/        Protocol client for the Hub
│   ├── AmaiHubReadPath/      The main window's data, read from and written through the Hub
│   ├── AmaiHubSupervisor/    Starts and supervises the bundled amai-hub, including taking over a 0.3.x database
│   ├── AmaiModels/           Value types shared by the interface and the Hub client
│   ├── AmaiMemoryUI/         Main window: Activity, Memory, Screen History; privacy settings
│   ├── AmaiPreviewStore/     In-memory synthetic data for the isolated preview and interface tests
│   ├── AmaiUpgrade/          Leftover data from earlier versions, listed for deletion in Settings
│   ├── AmaiMCP/, AmaiMCPServer/   amai-mcp: forwards an external agent's stdio to the Hub's MCP server
│   └── AmaiBenchmark/, AmaiBenchmarkCLI/   Evaluations (amai-bench, development only)
├── hub/                      Amai Hub (Go, amai-hub): ingestion, main database (SQLite), memory generation, privacy
│                             classification, retrieval, assistant, MCP server, export, backup
├── proto/                    The Hub–Node protocol and conformance vectors shared by both sides
└── agent/                    Reserved for a future independent agent (README only)
```

| Document | Contents |
|---|---|
| [docs/product.md](docs/product.md) | Product definition and scope |
| [docs/architecture.md](docs/architecture.md) | Modules, data flow and storage layout |
| [docs/memory.md](docs/memory.md) | Memory system: generation rules, Markdown export format, migration |
| [docs/mcp.md](docs/mcp.md) | MCP server setup and grants |
| [docs/benchmark.md](docs/benchmark.md), [docs/qa-eval.md](docs/qa-eval.md) | Evaluations |
| [docs/release.md](docs/release.md) | Packaging, distribution, install and upgrade verification |
| [docs/decisions/](docs/decisions/) | Architecture decision records |
| [AGENTS.md](AGENTS.md) | Engineering principles for contributors and coding agents |

Project documentation is currently written in Chinese.

## Acknowledgements

Amai's design was inspired by open-source projects including [Dayflow](https://github.com/JerryZLiu/Dayflow), [Screenpipe](https://github.com/mediar-ai/screenpipe), [OpenClaw](https://github.com/openclaw/openclaw) and [Hermes Agent](https://github.com/NousResearch/hermes-agent).

Thanks to these projects and their contributors for supporting the open-source ecosystem.

## License

[MIT](LICENSE)
