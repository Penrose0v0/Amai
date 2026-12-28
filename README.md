<div align="center">

<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/amai-wordmark-dark.svg">
    <img src="docs/assets/amai-wordmark.svg" alt="Amai" width="240">
  </picture>
</h1>

**Ambient Personal AI**

An open-source app that uses continuous ambient perception to build and organize your personal memory, giving the AI tools you use the context they need to understand you.

[![Release](https://img.shields.io/github/v/release/Penrose0v0/Amai?label=release&color=2f6feb)](https://github.com/Penrose0v0/Amai/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](#requirements)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](src/node/macos/Package.swift)
[![MCP](https://img.shields.io/badge/MCP-server-6e40c9)](docs/mcp.md)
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

As AI becomes part of everyday life, what it knows about you shouldn't come only from what you choose to tell it. It can build up naturally from your daily activity. The devices and apps you use, and the knowledge, experiences and decisions that come out of using them, can all help an AI understand you.

At the same time, personal data is scattered across devices, apps and services, which makes it hard to manage in one place or use freely. Whatever understanding an AI builds up about you also tends to be tied to one platform.

Amai aims to use continuous ambient perception to build a personal data layer that is independent of any particular app or AI service. You accumulate, manage and use your own data, and you decide which AI tools and apps can see what.

We want AI's understanding of each person to keep growing, without it becoming the exclusive asset of any single platform.

## Features

These are the features in **v0.6.0**, the current release.

The main window has three pages, one for each layer of what Amai keeps: **Activity** (what you did), **Memory** (what Amai learned from it) and **Screen History** (what Amai actually saw). Memory is put to use by the [assistant](#assistant) and, through an MCP server, by [other AI agents](#connect-your-ai-agents-mcp).

### Activity

About every 20 minutes, the memory model turns new screen records into activities, each with a time range, a title, a summary, the apps involved and a screenshot from that time. The Activity page shows one day at a time; opening an activity shows its evidence and lets you edit or delete it. Two things done at the same time, such as watching a video while writing code, become two activities side by side, and the overlapping time is counted once in the totals. Time away from the computer and paused periods appear as quiet single lines.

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
- A Markdown copy of your memory is written to `~/.amai/memory` every 10 minutes. It is an export: editing those files does not change your memory, and a file you have edited is never overwritten. You can also export Markdown or JSON at any time.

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

### Assistant

Press **⌘⇧Space** in any app to open the chat panel. The shortcut can be changed in Settings. The assistant is optional and off until you enable it.

It runs on [Amai Agent](https://github.com/Penrose0v0/amai-agent), an independent open-source project that uses Claude Code or Codex with its own sign-in. Install it on this Mac from Settings or onboarding, without a terminal, or connect to one on another Mac by typing its address and a one-time code.

- **It knows what you are looking at.** Each question carries the current app, window title, selected text and the text on screen, read before the panel takes the focus. A toggle next to the input attaches a screenshot as well.
- **It uses your memory.** The agent looks up your activities and memory items in Amai, within the areas you allow, and keeps a separate long-term memory of its own. The sources it used are listed under the answer.
- **It carries out tasks.** It can work with files and run commands on the Mac it runs on. By default it asks before anything other than reading in its own workspace; the panel shows the full command or path, and you allow or deny it. You can interrupt it at any time.
- **It can operate your Macs, if you let it.** Viewing the screen, opening apps and files, running commands, and clicking and typing are four separate permissions per device, all off by default. See [Device control](#device-control).
- **It works on selected text across apps.** Select text anywhere, then open the panel: translate, polish, explain and summarize appear as one-click suggestions, or ask your own question about the selection.
- **Conversations continue.** Closing the panel does not stop a task. After a lost connection the panel reconnects and catches up. Earlier conversations can be reopened or deleted.
- **Semantic search is optional.** With an embedding service set up, memory is also found when it is worded differently or written in another language. Without one, search uses keywords. It can be any service with an OpenAI-compatible `/embeddings` endpoint, such as Ollama, llama.cpp or LM Studio on your Mac, or OpenAI.

Without the agent, recording, activities, memory and the MCP server all work as usual.

### Device control

An agent on any machine can act on a Mac through Amai, without SSH and without opening a port on that Mac. Three things have to be in place, and pairing a device grants none of them:

1. **The Mac allows it**: a switch in that Mac's own settings, off by default.
2. **The agent has permission** for that Mac and that kind of action, either "ask me each time" or "allow". Commands always ask.
3. **You approve the action** in the panel, which shows the device and exactly what will be done. No answer within two minutes, a lost connection or a changed permission counts as no.

The assistant's reading of the screen follows the same privacy rules as recording. It cannot read or operate a locked screen, click in Amai's own windows, or type into terminals. An approved command runs with your user account and without a sandbox.

### Several Macs

One Mac can hold the memory for others. Turn on access for other devices in Settings → Devices, then choose to connect to another Mac on the second one and type the one-time code. Screen text is redacted on the Mac that records it, before it is sent over an encrypted connection; while the first Mac cannot be reached, recordings wait and are sent later. Any paired Mac can be removed at any time.

### Models

Capturing the screen and reading its text needs no model. A model is needed for memory, and the assistant uses its own.

**The memory model** turns screen records into activities and long-term memory, and decides how private each piece of content is. Amai preselects no source. There are three:

- **API key or model service**: your own Anthropic or OpenAI API key, or any OpenAI-compatible endpoint, including a model server you run yourself such as Ollama, llama.cpp or LM Studio. For a custom endpoint the API key is optional.
- **ChatGPT subscription**: through the official *Sign in with ChatGPT*.
- **Claude subscription**: through the Claude Code you are signed in to on this Mac.

A model service at `localhost` or another loopback address counts as on your Mac: nothing leaves your device and no confirmation is needed. Any other address, including one on your local network, is treated like a cloud service. With a cloud source, the memory model reads your screen records directly, so Amai shows what will be sent and asks you to confirm before it is ever called (see [Privacy and control](#privacy-and-control)). You can also leave the choice for later: Amai then only keeps screen history and generates no memory until you pick a model in Settings.

What has been validated: so far, memory generation has been run on real data over a long period only with the Claude subscription (Claude Code, Sonnet). The ChatGPT subscription was run on synthetic test data. The API key path, which model services also use, has not yet been tested for memory generation with a real service.

Amai no longer includes built-in local models, which v0.3.0 had. To keep everything on your Mac, run a model server and choose it as a model service.

<p align="center"><img src="docs/assets/screenshots/en/memory-model.png" alt="Amai screenshot: choosing the memory model" width="520"></p>

**The assistant** does not use the memory model. Amai Agent runs Claude Code or Codex with its own sign-in, which does not touch the one you use in Terminal.

### More

- **First-run onboarding** covers languages, what is recorded and where data goes, permissions (Screen Recording is required, Accessibility is optional), the memory model and the assistant (optional). Nothing is recorded until you finish it.
- **Menu bar app**: pause or resume recording at any time; the icon always shows the current state, and turns blue when a new version is available. For a Homebrew install, **Update to vX** in the menu upgrades and reopens Amai.
- **All displays** are captured.
- **Open at login** is an option in Settings, off by default.
- **Three languages** (简体中文, English, 日本語) for the interface, set separately from the language memory is written in.

## How it works

```mermaid
flowchart LR
    A["Perception<br/>window-level capture<br/>OCR · Accessibility text"] --> B["Bridge<br/>mask credentials<br/>deduplicate"]
    B --> C[("Main database<br/>screen history<br/>activities · memory")]
    G["Memory generation<br/>the memory model you chose"] <--> C
    C --> H["Markdown export<br/>every 10 minutes"]
    C --> E["AI agents over MCP<br/>per-client grants"]
    E <--> D["Assistant<br/>Amai Agent, on this Mac<br/>or another one"]
    C --> F["You<br/>Activity · Memory<br/>Screen History"]
    A -. "live screen read" .-> D
```

1. **Perception** takes a screenshot when something happens (a click, a pause in typing, the end of a scroll, an app switch), and otherwise every 10 seconds (longer on battery). For each visible window it reads the text with Apple Vision OCR and, if you granted Accessibility, directly from the window. Windows that did not change are not read again. No model is involved.
2. **The Bridge** masks credentials, marks content that must never go to a cloud model, removes duplicates and writes the result to the main database. Screenshots are stored only after sensitive regions are blacked out. This is the only path into the store, and it works with or without a memory model.
3. **The main database** (SQLite, on your Mac) holds screen history, activities, long-term memory, people, the links between them, and a privacy level for every piece of content. Every read states who is asking: you, Amai's own model, or an external agent with a grant.
4. **Memory generation** runs the memory model you chose as an agent with a fixed set of tools. About every 20 minutes it writes activities; after each day ends it updates long-term memory. Every write is checked by code (evidence required, no credentials, no rewriting what you edited) before it is stored.
5. **Markdown export** writes your memory and activities to `~/.amai/memory` every 10 minutes.
6. **The assistant** is a chat panel connected directly to Amai Agent. The panel sends your question with the current screen, after the same privacy filter as recording; the agent reads your memory through the MCP server like any other external agent.
7. **External agents** read memory through the MCP server, limited to what you granted each client. Those you also allow to operate a device reach it through the Hub, which checks the permission and asks you.

The main database and everything that works on it (memory generation, search, the MCP server, the Markdown export) run in a separate background process, the **Amai Hub** (`amai-hub`, shipped inside the app and started by it). The app itself is a **Node**: it captures the screen, masks credentials, marks content that must never go to a cloud model, and hands the result to the Hub. Usually the Hub runs on the same Mac; other Macs can connect to it.

More detail: [architecture](docs/architecture.md) · [memory system](docs/memory.md).

## Privacy and control

Amai sees your screen, so privacy is part of the design rather than a setting added later. The design has three parts: keep high-risk content out of the record, send nothing off your Mac without your confirmation, and leave you in control of what is kept and who may read it.

### What is recorded

- **What is kept, and for how long.** Screen text is kept on your Mac until you delete it (you can set a retention period in Settings → Privacy). Screenshots are kept for 30 days by default, with sensitive content blacked out before they are saved. The unredacted raw screen buffer is temporary: at most 72 hours or 2 GB, whichever comes first.
- **Sensitive moments are skipped.** Nothing is captured while you type into a password field. Password managers (1Password, Bitwarden, KeePassXC, Keychain Access), other apps you exclude and private browsing windows are blacked out. If an exclusion can't be confirmed, the frame is dropped.
- **Keystrokes are never recorded.** Amai notes only that there was activity, app switches and how long you have been idle.
- **Credentials are masked** in screen text before it is saved, and logs contain counts and timings only, never screen content.
- **The assistant reads the screen only when you open it**, or when you have allowed it to view a device. It follows the same exclusions as background capture, so it refuses while a password field or an excluded app is in front. Amai does not monitor the keyboard or your selections.

### What leaves your Mac

- **With a memory model on your Mac, nothing leaves your Mac.** That means a model service at `localhost` or another loopback address.
- **With a cloud memory model, screen text is sent to the service you chose.** This includes a model service at any other address, even one on your local network. To generate memory, the model searches and reads your screen records: on-screen text, window titles and app names, along with existing activities and memory, may be sent to that service. Never sent: passwords, keys, tokens and other credentials, and the contents of password managers. Screenshots are sent only if you allow images for the cloud model in Settings → Privacy, which is off by default. You confirm this once per model, and again if you change the model. If a cloud call fails, Amai does not fall back to another model.
- **The assistant sends what a conversation needs** to the model service its agent uses (Anthropic or OpenAI): your questions and the conversation, selected text, the current app name and on-screen text, a screenshot when you attach one or allow it to view the screen, and the memory it reads from the areas you allow. Credentials are replaced first. If the agent runs on another machine, the conversation is kept there, and the connection is encrypted.
- **An embedding service that is not on your Mac** receives the memory, activities and questions it computes vectors for, never credentials or Protected (L4) content, and is used only after you confirm it.
- **External agents read only what you grant.** What an agent reads through MCP goes to that agent's model provider; see [Connect your AI agents](#connect-your-ai-agents-mcp).
- **Amai's own connections.** Besides the model services you choose, and other devices or an agent you connect yourself, Amai connects only to GitHub every 6 hours to check for a new version, which sends no personal data. Installing Amai Agent downloads the tool you choose for it.

### What you control

- **Recording.** Nothing is recorded until you finish onboarding, the menu bar icon always shows whether Amai is recording, and you can pause at any time.
- **Which model sees your data.** No model source is preselected, for memory or for the assistant, which is off until you enable it. Without a memory model, Amai only keeps screen history.
- **Privacy levels.** Content that must never go to a cloud model (credentials, password managers) is detected by local rules before it is stored. Everything else gets a level that decides how far it may be opened to external agents; unclassified content is not opened to them at all. You can change any level.
- **Who may read what.** Each external agent reads only the areas and privacy levels you grant it, enforced by the database rather than left to the agent. The assistant follows the same rules. Permission to operate a device is separate and never follows from permission to read.
- **Correcting and deleting.** Browse what was recorded in Screen History and delete any time range, edit or delete any memory item, and delete assistant conversations in Settings.
- **Keeping a copy.** Everything is in a database on your own disk (see [Your data](#your-data)). Memory is also exported as Markdown that you can grep, version and back up however you like.

## Connect your AI agents (MCP)

Amai ships an MCP server, `amai-mcp`, inside the app. It is **off by default**, and once it is on, each client still reads nothing until you grant it access.

| Tool | What it returns |
|---|---|
| `search_memory` | Matching memory items and activities, with their area, date and source dates |
| `get_timeline` | One day's activities and notes (`today`, `yesterday` or a date) |
| `get_memory` | One memory area, optionally a single section or project |
| `get_evidence` | What a memory item or an activity was derived from |
| `search_observations`, `get_observation` | Text that appeared on screen |

**1. Turn on the master switch** while Amai is running (when you upgrade from 0.3.x, your existing setting is carried over):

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

**3. Grant that client access** in Settings → Privacy: choose what it may read (activities, each memory area, screen history) and up to which privacy level. Grants take effect immediately and are enforced by the database, not by the agent's good behaviour. Granting a client access also creates the access token its `amai-mcp` connection uses; the agent's configuration stays the same.

The server never changes your memory. Whatever an agent reads is sent to that agent's model provider, so grant only what you are comfortable sharing. An agent on another Mac can connect over an encrypted port with its own token, and a client you allow to operate a device gets six more tools for that. Full guide: [docs/mcp.md](docs/mcp.md).

> Upgrading from 0.2.x: the `mcp.categories` list from 0.2.x is not converted into grants. After the upgrade, external clients cannot read memory until you grant each of them access in Settings → Privacy.

## Use cases

- **"What did I actually do this week?"** Read the Activity page, or ask the assistant, instead of reconstructing your week from memory.
- **Pick up where you left off.** Project memory keeps decisions, open questions and progress, each linked to its evidence.
- **Find something you saw.** Search Screen History for a phrase that was on your screen last week.
- **Ask without setting the scene.** Open the assistant over whatever you are working on. It already has the screen, your selection and your memory.
- **Handle text where it is.** Select a paragraph in any app and translate, polish, explain or summarize it without switching windows.
- **Hand over a task.** "Look at this error and fix it on my other Mac." The assistant does it there and asks before each command.
- **Give agents real context.** Let Claude look up your current projects and goals before it answers, without pasting them in.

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
- If you run your own model server, it has its own disk and memory requirements

### First run

Amai lives in the menu bar. Open it once to start onboarding. It explains what is recorded and where data goes, asks for Screen Recording permission (Accessibility is optional: with it, Amai reads window text directly and the assistant can read your selection), and lets you choose the memory model or leave that for later. Recording starts only when you click **Start recording** at the end. The assistant can be set up in the same flow or later in Settings.

### Upgrading from 0.4.x

- **The built-in assistant is replaced.** The panel and the shortcut stay the same, but it now needs Amai Agent: enable it in Settings → Assistant and choose which memory it may read. The model you had chosen for the assistant is no longer used. Earlier conversations can still be read and deleted.
- The first launch updates the database format, which takes seconds. **Version 0.4.0 cannot open the database afterwards**; make a backup first if you may want to go back.
- Settings, access for external agents and their tokens stay as they are.

### Upgrading from 0.3.x

The first launch after upgrading hands your existing database over to the Amai Hub and upgrades its format. Nothing needs to be done; with a large screen history this takes a few minutes. Amai backs up the database first and restores it if the takeover fails.

- Grants for external agents carry over, but agents **may see less**: grants for memory areas now also limit activities and screen history. An agent that only had screen history can read only content without personal information until you also open the areas it needs.
- If you used a built-in local model, the memory model and the assistant stay unset until you choose a source in Settings. Screen history keeps being recorded in the meantime.
- To go back to 0.3.x, see the [release notes](docs/releases/v0.4.0.md).

### Upgrading from 0.2.x

Amai no longer migrates 0.2.x data itself. Install [v0.3.0](https://github.com/Penrose0v0/Amai/releases/tag/v0.3.0) first, open it once and complete the migration in its upgrade window (its release notes describe the steps), then upgrade to this version. If this version finds only 0.2.x data, it does not take it over, tells you to install v0.3.x first, and leaves your data untouched.

### Your data

| Location | Contents |
|---|---|
| `~/Library/Application Support/Amai/` | The main database (screen history, activities, memory, people, access grants) and redacted screenshots; settings, the short-term raw screen buffer, search index and conversations with the assistant before 0.6.0. After an upgrade from 0.2.x, also the old data and the upgrade backups. |
| `~/.amai/memory/` | Markdown export of your memory, refreshed every 10 minutes. Configurable. |
| `~/.amai-agent/` | Only if you install Amai Agent on this Mac: its conversations, its own memory, its sign-in and the tools it uses. Removing the agent in Settings → Assistant stops it and keeps this folder. Do that before uninstalling Amai, or the agent keeps running. |

`brew uninstall --cask amai` removes only the app. `brew uninstall --zap --cask amai` also removes `~/Library/Application Support/Amai`, **including the main database**: screen history, activities and memory. The Markdown export in `~/.amai/memory` is never removed, but a later install does not import it: Amai starts with an empty database and leaves those files where they are. If you edited any of them, move the folder away first.

## Status and roadmap

Amai is at **v0.6.0**, an early release built and used daily by its author. Expect rough edges. It runs on Apple Silicon Macs.

**Released**

- **v0.1.0**: screen capture, timeline and daily summary, long-term memory in Markdown, on-device models, cloud and subscription sources for memory organization, read-only MCP server, onboarding, three interface languages.
- **v0.2.0**: built-in assistant (chat panel, memory Q&A with sources, keyword and semantic retrieval, suggestions for selected text across apps), in-app update for Homebrew installs, new logo and icons.
- **v0.2.1**: fixes for switching the interface language.
- **v0.3.0**: a new architecture. Window-level capture with screen history kept as searchable records; a local database as the store for screen history, activities and memory, with Markdown as an export; memory written by an agent that must cite evidence; memory you can edit in the app; privacy levels and per-client grants for external agents; people as part of Social memory; a redesigned main window (Activity, Memory, Screen History); in-app migration from 0.2.x. Also: assistant retrieval fills a token budget instead of taking a fixed top six, recognizes more date expressions, and starts a new conversation when the panel is reopened after three minutes.
- **v0.4.0**: storage and the memory engine moved to a separate background process, the Amai Hub; support for a model service you run yourself, and the built-in local models removed; an optional embedding service; grants for memory areas also limit activities and screen history; stricter privacy levels; source dates for memories returned over MCP.
- **v0.6.0**: the assistant runs on [Amai Agent](https://github.com/Penrose0v0/amai-agent), with tasks, approvals and its own memory; device control through the Hub; one Hub for several Macs; agents on another Mac; overlapping activities; open at login. (0.5.0 was not published.)

**Known limitations**

- Not notarized yet.
- Memory generation has been validated on real data with one model source so far, the Claude subscription (see [Models](#models)).
- Recognizing text in real time costs CPU: in the author's measurement, capture used about 41% of one core while recognizing, and about 1% when recognition was deferred. Recognition is postponed on low battery, in Low Power Mode and while you use the assistant, and caught up later.
- Memory imported from 0.2.x has no evidence links and mostly no privacy level yet, so external agents cannot read it until it is classified.
- Notes you wrote by hand in the 0.2.x Markdown files are imported and shown, but cannot be edited in the app yet.
- The answers of the assistant have not been evaluated systematically. The first words take about 1 to 4 seconds, a question that needs memory about 10 seconds.
- Actions the assistant takes are real. Approving is a check, not a sandbox: read a command before you allow it.
- The Hub runs inside the app: while Amai is closed or the Mac sleeps, other Macs and remote agents cannot reach it.
- Model services such as Ollama have not been evaluated yet for memory generation.
- Selected text cannot be read in every app (spreadsheet cells, for example), formulas are shown as raw LaTeX, and the shortcut is chosen from a few presets.
- The MCP master switch is turned on with a command. Per-client grants are in Settings.
- Privacy levels, and which areas a piece of content belongs to, are judged by a model and can be wrong. You can correct them in the app.

**Planned**

- System audio and microphone transcription
- The MCP master switch in the Settings window
- Notarization
- Long-run stability and resource measurements

**Exploring, no commitment**

- Other platforms. An iOS screen-capture study and proof of concept exist in the repository; nothing has been measured on a device yet.
- An assistant that offers help on its own.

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

Amai is one **Hub** and one or more **Nodes** that talk only through a defined protocol: the Hub (Go) holds the main database and everything that works on it; a Node (today the macOS app, in Swift) captures, redacts and shows the interface. The app starts and supervises its own Hub; it no longer opens the database itself.

```text
src/
├── node/macos/               macOS app (Node), a Swift package
│   ├── Amai/                 Menu bar app, chat panel, settings, onboarding, wiring
│   ├── AmaiCore/             Data contracts, clock, logging, paths, egress gate
│   ├── AmaiPerception/       Capture triggers, window-level capture, OCR, Accessibility text, raw buffer, privacy policy, live screen reads
│   ├── AmaiSealing/          Credential masking, Protected (L4) detection and image redaction before anything leaves the capture device
│   ├── AmaiHubIngest/        Persistent outbox and uploader to the Hub
│   ├── AmaiHubClient/        Protocol client for the Hub
│   ├── AmaiAgentClient/      Client for Amai Agent: pairing, conversations, approvals, reconnecting
│   ├── AmaiDeviceControl/    Carries out what an approved agent asks of this Mac
│   ├── AmaiHubReadPath/      The main window's data, read from and written through the Hub
│   ├── AmaiHubSupervisor/    Starts and supervises the bundled amai-hub, including taking over a 0.3.x database
│   ├── AmaiModels/           Value types shared by the interface and the Hub client
│   ├── AmaiMemoryUI/         Main window: Activity, Memory, Screen History; privacy settings
│   ├── AmaiPreviewStore/     In-memory synthetic data for the isolated preview and interface tests
│   ├── AmaiUpgrade/          Leftover data from earlier versions, listed for deletion in Settings
│   ├── AmaiMCP/, AmaiMCPServer/   amai-mcp: forwards an external agent's stdio to the Hub's MCP server
│   └── AmaiBenchmark/, AmaiBenchmarkCLI/   Evaluations (amai-bench, development only)
├── hub/                      Amai Hub (Go, amai-hub): ingestion, main database (SQLite), memory generation, privacy
│                             classification, retrieval, MCP server, device control, export, backup
├── proto/                    The Hub–Node protocol and conformance vectors shared by both sides
└── agent/                    README only: the agent is a separate project, Amai Agent
```

| Document | Contents |
|---|---|
| [docs/vision.md](docs/vision.md) | Long-term vision, mission and core principles |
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
