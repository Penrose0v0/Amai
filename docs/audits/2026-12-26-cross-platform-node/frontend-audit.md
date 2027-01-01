# Amai front-end audit: SwiftUI → shared web UI (React/TS/Vite/Tailwind/shadcn) in native shells

Read-only audit of worktree `cross-platform-node` at `acf83a1`. Nothing was built, run or modified.
Paths are relative to `src/node/macos/Sources/` unless they start with `src/`, `docs/`, `scripts/` or `Tests/`.

Labels: **[F]** verified in source or docs (or an external page, linked) · **[J]** engineering judgement · **[?]** must be tested before relying on it.

---

## 0. Bottom line

1. **[F]** The UI already has the seam a web port needs. Views never touch the Hub, a database or capture; they get data only through injected closures: 74 of them in 4 environments (`AmaiMemoryUI`), plus about 45 `AppModel` methods for settings, permissions, models and devices. A second implementation of the same interface already exists (`AmaiPreviewStore`, in memory).
2. **[F]** The size in scope is about **15.9k Swift LOC**: 11.4k of view code (7.2k main window and privacy page, 2.4k settings/onboarding/devices, 1.8k chat content) and 4.5k of UI-framework-free view-model logic. The shell and OS integration stay native.
3. **[F]** The contract has **15 production services / 101 RPCs**, not 14 (`docs/architecture.md:510` counts Session and Pairing as one). The app uses 97. Proposed split: **80 RPCs can be passed through** unchanged, **8 must be wrapped** by a node operation, **11 stay node-internal**, 2 are unused (`ListChanges`, `WatchChanges`; both useful to the web UI).
4. **[F]** The Hub cannot be called from a web page directly: Unix socket or pinned self-signed TLS, bearer token, mandatory `Amai-Protocol-Version` header, no CORS handling. A **node proxy that adds credentials** is required. Connect-ES fits, because its web transport accepts a custom `fetch`.
5. **[F]** **HEIC is a hard blocker for Chromium on the most visible image.** The screenshot in the detail inspector asks for `max_height=1440`; stored images are scaled to a 1080-high display, so the Hub returns the original HEIC bytes. Fix it at the Hub with an additive "give me JPEG" option.
6. **[F]** **WebView2's request-interception API cannot stream.** Its documentation requires the whole body to be available when the event deferral completes. Assistant streaming (`Ask`) therefore needs a message bridge or a loopback server, not a custom scheme. Decide the bridge before writing pages.
7. **[J]** Keep native everywhere: tray/menu bar, hot key, chat window shell, permission prompts, folder dialog, updater, login item, screen-context capture with the egress gate, export to disk, MCP token files, key storage. On macOS, do **not** migrate the chat panel, onboarding permission step or menu bar now.
8. **[J]** The main new risk is security, not looks: the page would hold *owner* rights and render untrusted text captured from the screen. See §8.1.

---

## 1. Surface inventory

### 1.1 Sizes [F]

| Target | LOC | Note |
|---|---|---|
| `Amai` | 11,657 | assembly, menu bar, settings, onboarding, devices, assistant, tours, preview seed (1,840) |
| `AmaiMemoryUI` | 11,442 | main window and privacy settings; 26 files |
| `AmaiHubReadPath` | 2,446 | closures → RPC, plus settings, assistant, export, MCP tokens |
| `AmaiPreviewStore` | 2,401 | in-memory implementation of the same closures |
| `AmaiHubClient` | 1,974 | Connect client, auth, TLS pinning, pairing |
| `AmaiModels` / `AmaiUpgrade` | 2,085 / 126 | value types / leftover scan |

Third-party UI dependencies: none (`Package.swift`: only GRDB and swift-protobuf). Minimum macOS 15.

### 1.2 Platform features: used and not used [F, by grep]

- **Not used anywhere in the UI**: Quick Look, drag and drop, user notifications, URL schemes, direct `NSOpenPanel`/`NSSavePanel`, Charts/Canvas, Sparkle. No replacement is needed for these.
- **Used**: `NSPanel` ×2 (chat, pairing approval), `NSAlert` ×1 (update confirm), one `fileImporter` (export folder, `AmaiMemoryUI/MemoryManagementComponents.swift:312`), `NSPasteboard` (copy), `SMAppService` (`OpenAtLogin.swift`), Carbon hot key, `NSWorkspace` for app names and icons, `NSGlassEffectView`, `NSTextView` input.

### 1.3 Surfaces, data, class, disposition

Class = effort to reach parity on the web: S / M / L.

| Surface | Files (LOC) | Data it needs | Platform-specific | Class | Disposition [J] |
|---|---|---|---|---|---|
| Menu bar icon and menu | `Amai/AmaiApp.swift` (367; icon 135–208, menu 220–367) | node status, issues, update, record toggle | `MenuBarExtra`, non-template blue icon when an update is waiting | – | **Native** on every OS |
| Main window frame | `MainWindowView` 78, `MainWindowModel` 149, `MainWindowStyle` 926 | routing between pages | unified toolbar, `.searchable`, `.inspector`, removed title | M | **Thin native + web** |
| Activity | `ActivityDayView` 1,073, `ActivityPageModel` 492, `DayActivityStatistics` 45 | 7 activity + 5 note RPCs, evidence, frames, images, `latestObservation`; local `recordingStatus` | app icons | M | **Web** |
| Memory | `MemoryPageView` 604, `MemoryPageModel` 593, `MemoryCategoryLayouts` 463, `MemoryInspectorView` 243, `MemoryOrganizer` 296, `MemoryManagementComponents` 429 | 10 memory RPCs, notes, evidence | none | L | **Web** |
| People | `PeopleViews` 1,168, `MemoryPageModel+People` 431, `PeopleModels` 296, `PeopleEnvironment` 94 | 20 people RPCs (`identify` calls a model and is slow) | none | L | **Web**, together with Memory (same model object) |
| Screen history + inspector | `ScreenHistoryView` 592, `ObservationInspector` 402, `ObservationBrowserModel` 570 | search, detail, 3 privacy writes, images | app icons, HEIC | M | **Web**, first page to port |
| Erase sheet | `ObservationEraseSheet` 225 | preview from Hub; the deletion itself spans node and Hub | none | S | **Web UI, node operation** |
| Export | `MemoryExportModel` 80 + sheet in components | Hub streams; node writes files | folder dialog, security scope | S | **Web UI, native dialog, node writes** |
| Settings window, 8 tabs | `SettingsView` 329 | config, permissions, apps, folders | Finder, relaunch, `SMAppService` | M | **Web**, OS actions via node API |
| – Memory model | `MemoryModelSections` 502, `MemoryGenerationSection` 83 | Settings and ModelAccount RPCs | opens browser | M | Web |
| – Assistant, embedding | `AssistantSettingsView` 401, `EmbeddingSettingsSection` 106 | Settings, grants | hot key choice (6 presets) | M | Web |
| – Privacy | `PrivacySettingsView` 534, `PrivacySettingsModel` 636, `ObservationPrivacyLabels` 231, `PrivacyTopicExamplesView` 63 | Privacy RPCs, backup settings | MCP token files written by the node | M | Web |
| – Status | `RuntimeStatusView` 131 | capture metrics (node), statistics (Hub) | none | S | Web |
| – Devices, joining a Hub | `DevicesSettingsView` 267, `PairingViews` 172, `DevicesModel` 522 | pairing RPCs, local admin endpoint | keychain, relaunch | M | Web UI; `DevicesModel` logic belongs in the node |
| Pairing approval pop-up | in `PairingViews` | pending requests | non-activating floating panel; deliberately no default Return button | S | **Native** |
| Onboarding, 6 steps | `OnboardingView` 417 | model settings, permissions (polled every 700 ms) | screen-recording grant, relaunch | M | Web content on Windows; **keep native on macOS** |
| Chat window shell | `ChatWindowController` 440, `AssistantController` 157, `HotKeyManager` 63, `VisualEffectBlur` 32 | – | see §5 | L | **Native, per OS** |
| Chat content | `MessageBubble` 693, `ChatView` 338, `ChatInputTextView` 257, `HistoryPopover` 167, `MathRendering` 133, `GlassStyle` 127, `InputCardView` 118, `ChatViewModel` 365 | `Ask` stream, prepare, sessions | IME, transparency | L | Web on Windows; on macOS last, or not at all |
| Update | `UpdateController` 125 | GitHub release check; Homebrew upgrade | detached shell | – | **Native**, per OS |
| Open at login | `OpenAtLogin` 113 | – | `SMAppService` | – | Native; toggle shown in web |
| Tours and verify tools | `MainWindowTour` 746, `MemoryPreviewTour` 183, `VerifyRun` 148, `VerifyControl` 194, `PreviewSeed` 1,840 | – | `screencapture` | M | Replace for web pages (§7) |

LOC that would move: main window + privacy views 7,166; settings, onboarding, devices 2,408; chat content 1,833; logic 4,163 + 365.

### 1.4 Behaviours of the main window that are easy to lose [F]

- Arrow keys move the selection: ±1 in lists, ±1 row in the thumbnail grid. The column count comes from the same formula as the grid (`ScreenHistoryView.swift:40-54`, `276-279`).
- Erasing from the Activity page goes through the Screen history flow and then reloads all pages and empties the decoded-image cache, so deleted pictures do not stay in memory (`MainWindowStyle.swift` `ScreenshotCache.removeAll`).
- "Today" scrolls to the newest activity once, then never steals the scroll position (`ActivityDayView.swift`, `scrollToLatest`); it refreshes every 60 s unless the user is editing or searching.
- The person page covers the list without unmounting it, so the list keeps its scroll position (`MemoryPageView.swift`, `content`).
- Layout tokens: board width 900, two columns from 640, card spacing 14, inspector 340/400/560, window minimum 760×520, default 1100×720. They map directly to CSS variables and container queries.

---

## 2. View-model layer

### 2.1 Files with no SwiftUI or AppKit import [F]

`AmaiMemoryUI`, **4,163 LOC in 12 files**: `PrivacySettingsModel` 636, `MemoryPageModel` 593, `ObservationBrowserModel` 570, `ActivityPageModel` 492, `MemoryManagementEnvironment` 481, `MemoryPageModel+People` 431, `PeopleModels` 296, `MemoryOrganizer` 296, `MainWindowModel` 149, `PeopleEnvironment` 94, `MemoryExportModel` 80, `DayActivityStatistics` 45.

Portable logic also sits inside view files: `CardColumns.split` (two-column balancing), `ListNavigation.target`, `DayText`, `ScreenRecordGrouping` and `ScreenRecordText` (`ScreenHistoryView.swift:190-264`), `PrivacyLabels` and `ObservationUIError` (`ObservationPrivacyLabels.swift`), `PersonPromptText`, `ExportReport` reasons.

### 2.2 Where each piece should go [J]

| Logic | Target | Why |
|---|---|---|
| Page state (load/select/edit/confirm), generation counters, paging, 60 s staleness, criteria frozen at search | TypeScript | Pure UI state |
| `MemoryOrganizer`, `PersonOrganizer`, `DayActivityStatistics`, `DayStatus` | TypeScript | Presentation of data already loaded; no extra round trip |
| Grant rules (L2 needs a separate confirmation, L3/L4 never) | TypeScript for the flow | The Hub enforces them anyway; the UI only explains |
| Error text derived from Hub messages (`HubReadPath.translate`, `MemoryUIError`) | TypeScript | It parses fixed English phrases in Hub messages. Treat those phrases as contract or add reason codes |
| Erase across spool → outbox → Hub (`AppModel.swift:1217-1226`) | **Node** | Must be ordered and exclusive with uploads |
| Markdown export conflict rules (`HubExport.swift:28-137`), JSON write | **Node** | Local files, hash checks, `isSafeRelativePath` |
| MCP token files coupled to grants (`HubEnvironments.swift:117-134`, `HubMCPTokens.swift`) | **Node** | Secrets on disk |
| Joining a Hub, set-aside outboxes, address change (`DevicesModel.swift:269-460`) | **Node** | Keys, fingerprint, proof |
| Issue list (`AppModel.swift:1353-1408`) | **Node** | Both the tray and the web page show it |

Nothing here requires a change to the Hub's core. Do not move page state into the node back end: it would turn a local click into a round trip and duplicate state.

### 2.3 Tests that define behaviour [F]

`Tests/AmaiMemoryUITests`: 4,602 LOC, **146 tests**. By my reading of the test names: about 106 model/logic tests, 36 rendering tests, 3 open-at-login tests, 1 snapshot tool gated by an environment variable.

| File | Tests | Covers |
|---|---|---|
| `ObservationUIModelTests` | 28 | search, paging stability, privacy writes, the whole erase flow, error states |
| `PeopleUITests` | 20 (12 model, 8 rendering) | merge, undo, unlink, delete, identify |
| `ObservationUIPrivacySettingsTests` | 19 | grants, L2 confirmation, retention, backup |
| `MemoryPageModelTests` | 17 | browse, edit, protect, delete, read-only |
| `MainWindowModelTests` | 13 | organizer, navigation, evidence and citation routing |
| `ActivityPageModelTests` | 11 | statistics, editors, day status |
| `MemoryManagementRenderingTests` / `ObservationUIRenderingTests` | 12 / 16 | text that must appear, three languages |

`AmaiBenchmarkTests` (`HubReadPathTests`, `HubAssistantTests`) run the closures against a real Go Hub and stay valid for the node side.

---

## 3. Interface today and proposed contract

### 3.1 Today [F]

| Group | Closures | Source |
|---|---|---|
| `MemoryManagementEnvironment` | 32 + `people` | `AmaiMemoryUI/MemoryManagementEnvironment.swift` |
| `PeopleEnvironment` | 20 | `PeopleEnvironment.swift` |
| `ObservationBrowserEnvironment` | 9 | `ObservationBrowserModel.swift:13-45` |
| `PrivacySettingsEnvironment` | 11 + 2 (backup) | `PrivacySettingsModel.swift:29-103` |
| `HubSettings` | ~27 functions | `AmaiHubReadPath/HubSettings.swift:251-554` |
| `HubAssistantSession` | 6 operations | `HubAssistant.swift:76-179` |
| `AppModel`, `DevicesModel` | ~45 + ~17 methods | `Amai/AppModel.swift`, `Devices/DevicesModel.swift` |

RPC use by the app (all targets except the benchmark and generated code):

| Service | RPCs | Used | Service | RPCs | Used |
|---|---|---|---|---|---|
| Activity | 7 | 7 | Pairing | 8 | 8 |
| Assistant | 6 | 6 | People | 20 | 20 |
| Evidence | 2 | 2 | Privacy | 7 | 7 |
| Export | 3 | 3 | Session | 5 | 4 |
| Ingest | 3 | 2 | Settings | 5 | 5 |
| Memory | 10 | 10 | Status | 3 | 1 |
| ModelAccount | 8 | 8 | Note | 5 | 5 |
| Observation | 9 | 9 | **Total (15)** | **101** | **97** |

A 16th service, `TestControlService` (22 RPCs), exists only in test builds. Server streams: `Ask`, `SignInChatGPT`, `ExportMarkdown`, `ExportJSON`, `WatchChanges`.

Outside the contract: `GET /v1/observations/{id}/image`, and admin endpoints the app calls: pairing codes, device roles, MCP tokens, network listener, secrets import.

### 3.2 Can Connect-ES be used? Yes, through a node proxy

- **[F]** The Hub registers ordinary connect-go handlers without restricting codecs (`src/hub/internal/transport/server.go:161-185`), so JSON and binary both work. Request limit 8 MiB (`server.go:41`).
- **[F]** Every authenticated request needs `Authorization: Bearer` and `Amai-Protocol-Version` (`interceptor.go:103-137`). There is no CORS or Origin handling.
- **[F]** Connect-ES `createConnectTransport` takes a `fetch` override and `useBinaryFormat` (default JSON) ([docs](https://connectrpc.com/docs/web/choosing-a-protocol/)). TypeScript clients can be generated from `src/proto/amai/v1` unchanged.
- **[J]** The proxy only needs to forward bytes: check the procedure against an allow-list, add the two headers, copy status and body back. It does not decode messages, so it is small in Go, Rust or Swift.
- **[F]** The Swift client can already forward unary bytes (`HubClient.http`, `HubClient.swift:126-135`). Its stream call decodes protobuf (`runStream`, `171-219`), so a raw variant would be needed.
- **[F]** Many ids are `int64` (block ids, merge ids, versions). In protobuf-es they are `bigint`, which breaks naive `JSON.stringify` and React keys. Set a convention early.
- **[F]** **Concurrency limit: 4 requests in flight per device, streams included** (`server.go:45`, `interceptor.go:49-75`). Over the limit the Hub rejects at once; it does not queue. The Swift client caps itself at 3 (`HubClient.swift:22`). A web grid firing 30 image requests would fail, so **the proxy must queue** and give images lower priority than RPCs.

### 3.3 Transport between page and node

| Option | Unary | Streaming | Assessment |
|---|---|---|---|
| A. Custom scheme (`WKURLSchemeHandler` / WebView2 `WebResourceRequested`) | yes | macOS **[?]**; **WebView2 no [F]**: the stream "must have all the content data available by the time the … deferral … is completed" ([Microsoft](https://learn.microsoft.com/en-us/microsoft-edge/webview2/reference/win32/icorewebview2webresourceresponse)) | Good for static assets and images |
| B. Message bridge (`postMessage`) behind Connect-ES's `fetch` option | yes | yes, one message per chunk | Same code on every OS, no port. Bytes probably need base64 [?]; fine for messages, poor for images |
| C. Loopback HTTP server | yes | yes | Any local process or browser page can reach the port: needs a secret, Host and Origin checks. Adds a listener |

**[J] Recommendation: B for RPC, A for assets and images, C only for development with Vite.**
A POST-body bug in `WKURLSchemeHandler` was [fixed in 2019](https://bugs.webkit.org/show_bug.cgi?id=191362), with Blob bodies still open; with B it does not matter.

### 3.4 Proposed split

**A. Hub API via proxy: 80 pass-through RPCs + the image GET**

| Service | Count | Excluded from pass-through |
|---|---|---|
| Activity 7, Memory 10, Note 5, Evidence 2, People 20 | 44 | – |
| Observation | 8 | `EraseRange` |
| Privacy | 5 | `SetGrant`, `RemoveGrant` |
| Settings 5, ModelAccount 8, Status (`GetStatus`) 1 | 14 | – |
| Assistant | 4 | `Ask`, `PrepareTurn` |
| Pairing, owner side | 5 | 3 joiner-side calls |

Add `WatchChanges` later as **one** node-held stream fanned out to pages. It carries only kinds and ids (`status.proto:113-175`) and could replace UI polling. It permanently uses one of the four slots.

**B. Node local API: 41 operations** (suggested as a separate `amai.node.v1` proto package, so its types are generated the same way and the Hub contract is untouched)

| Group | Operations | Today |
|---|---|---|
| Status (4) | `WatchNode` stream (recording state, issues, Hub phase, permissions, outbox, update, navigation events), `SetRecording`, `GetCaptureMetrics`, `RetryHubConnection` | `AppModel` 404–419, 528, 1281, polls every 2 s at 1343 |
| Permissions (2) | `RequestPermission`, `OpenPermissionSettings` | 712–735 |
| Preferences (4) | `GetPreferences`, `SetInterfaceLanguage`, `SetOpenAtLogin`, `SetHotKey` (returns conflict) | 972–1027, `OpenAtLogin`, `HotKeyManager` |
| Apps (1 + icon URL) | `GetAppInfo(ids)` | `MainWindowStyle.AppIdentity` |
| Files and links (5) | `ExportMarkdown`, `ReplaceExportConflicts`, `ExportJSON`, `RevealFolder(kind)`, `OpenExternal(allow-listed)` | `HubExport`, 737–750, 1122 |
| Erase (1) | `EraseRange` | 1217 |
| Grants (2) | `SetGrant`, `RemoveGrant` | `HubEnvironments` 117–134 |
| Assistant (6) | `PrepareTurn`, `Ask` stream, `WatchPanel` stream, `SetPanelOptions`, `ClosePanel`, `OpenSource` | `HubAssistant` 76–121, `ChatViewModel` |
| Devices (9) | get/set network access, start/submit/cancel join, change address, list/recover/discard set-aside data | `DevicesModel` |
| Lifecycle (7) | `InstallUpdate`, `FinishOnboarding`, `ReopenOnboarding`, `Relaunch`, `ListLeftovers`, `RemoveLeftovers`, `ApplyAssistantSettings` | 446, 479, 692–709, 857, 1229–1241 |

Wrapped RPCs (8): `EraseRange`, `SetGrant`, `RemoveGrant`, `PrepareTurn`, `Ask`, and the 3 export calls. Node-internal (11): Ingest 3, Session 5, Pairing joiner 3.

### 3.5 What must never reach the web layer

1. Access tokens, the local bootstrap token, the device private key (`HubAuthentication.swift`).
2. TLS pinning decisions. The fingerprint may be displayed, but the check stays in the node (`HubEndpoint.swift:47-92`).
3. MCP token values (returned once at issue, written to files by the node).
4. Stored API keys: the Hub returns only masks. A newly typed key does pass through the page once.
5. **Raw screen context.** `HubAssistant.swift:196-250` reads it and applies the egress gate. The page may receive only the summary (app, title, "selected", blocked reason). It must not be able to supply its own context or skip the gate, which is why `Ask` is wrapped.
6. Unredacted capture buffers and paths to them.

---

## 4. Images and HEIC

### 4.1 What the Hub returns [F]

- Handler `src/hub/internal/query/image.go:33-101`: JPEG, HEIC or PNG with the matching `Content-Type`, `Cache-Control: private, no-store`, `nosniff`, `X-Amai-Masked-Regions`. For the owner, a 404 carries the reason.
- **There is no format negotiation**: no query parameter, and `Accept` is ignored.
- `Codec.Render` (`src/hub/internal/blob/codec.go:353-401`): if nothing is masked **and** no downscaling is needed, the **original bytes** are returned. Otherwise it decodes and re-encodes as JPEG quality 85.
- The owner is never masked: masking runs only when `vis.kind != visibleEverything` (`src/hub/internal/store/image_read.go:134`). So for the UI the format depends only on height.
- The macOS node stores HEIC, scaled as if the display were 1080 high (`AmaiSealing/ImageSealing.swift:13`, `154-158`).

| Where | `max_height` | Result for a typical window ≤ 1080 high |
|---|---|---|
| Activity row thumbnail (`ActivityDayView.swift:555`) | 200 | JPEG, unless the window is shorter than 200 px |
| Screen history grid and list (`ScreenHistoryView.swift:407`) | 360 | JPEG, unless shorter than 360 px |
| Activity inspector (`ActivityDayView.swift:935`) | 720 | HEIC or JPEG, depending on the window |
| Screen record inspector (`ObservationInspector.swift:388`) | 1440 | **HEIC practically always** |

### 4.2 Consequences

- **[J/?]** Chromium/Edge has not supported HEIC in `<img>`. A search gave one conflicting report about a Canary build, so test the WebView2 runtime that will ship. Windows' own HEVC decoder is a separate, normally paid Store package, so it cannot be relied on either.
- **[J/?]** WKWebView on macOS 15+ should display HEIC. Not tested.
- **[J] Recommended fix:** an additive `format=jpeg` parameter (or honouring `Accept`) on the image endpoint. The decode and JPEG encode already exist in `Render`. Measured decode cost: 15–28 ms for 2360×1560 (`docs/host-client-architecture.md:1054`). This is a small Hub change that needs approval, although the core and RPC contract do not change.
- Fallback without touching the Hub: transcode in the node. Go can reuse the same pure-Go decoder; Rust would need its own HEIC decoder. This also covers an older remote Hub that ignores the parameter.
- A Windows node should upload **JPEG**. The Hub accepts `image/jpeg` and `image/png`; `image/webp` is listed in the proto but rejected (`codec.go:58`). Known cost: JPEG was 2.9× the size of HEIC at equal legibility (`docs/refactor-plan.md:1117`).

### 4.3 Other image requirements

Load with a small queue (§3.2), cancel when scrolled away, keep a bounded cache (today 240 decoded images), and drop everything after an erase.

---

## 5. Assistant panel: behaviours to preserve

| Behaviour | Where |
|---|---|
| Global hot key, default ⌘⇧Space (dev ⌃⌥Space), six presets, conflict reported | `HotKeyManager.swift:18-19`, `AssistantConfiguration.swift:37-59`, `AssistantController.swift:104` |
| **Focus and selection are read before the panel appears**, including a menu-copy fallback for apps that do not expose the selection | `AssistantController.swift:118-131`, `AmaiPerception/LiveContextReader.swift:299` |
| Non-activating panel: takes the keyboard without activating Amai, so the previous app keeps its state | `ChatWindowController.swift:9-10`, `61` |
| Floats, follows the active Space, works over full-screen apps, does not hide on deactivation | `:66-79` |
| Movable by background, resizable, minimum 380×400, default 460×580 bottom right, frame saved, recovered when off screen | `:17`, `:250-267`, `:394-435` |
| Pressing the hot key again moves it to the current Space or screen, or closes it | `:195-251` |
| Closes on focus loss after about 300 ms unless pinned or another Amai window took focus | `:42`, `:111` |
| Watched app/title refreshed on app switch and about every 1.5 s | `:223` |
| Glass material, forced dark appearance | `:144-181` |
| New session after 3 idle minutes | `ChatViewModel.swift:145-157` |
| **IME-safe Return**: submits only without marked text; Shift+Return inserts a line; 1–6 lines auto-size | `ChatInputTextView.swift:33`, `:221` |
| Streaming with cancel. Disconnecting cancels the turn and removes it from history | `HubAssistant.swift:89-121` |
| Streaming-tolerant Markdown: code, tables with alignment, quotes, headings; copy buttons; regenerate; source chips that open the main window | `MessageBubble.swift` |
| Screenshot attachment off by default; image screened on the device before sending | `AppModel.swift:928-947` |
| Quick actions on a selection; translate and polish run without memory | `ChatView.swift:239-338` |

Notes:

- **[F]** **Math is not typeset today.** `MathRendering.swift:14-16` always returns nil, so LaTeX source is shown. KaTeX on the web would be an improvement, not a parity item.
- **[F]** The close animation has no effect because `onScreenSnapshot()` returns nil (`ChatWindowController.swift:388`).
- **[?]** Esc and X call `orderOut` directly (`ChatView.swift:56`, `90`) instead of the controller's `close()`. From reading only, a pinned panel may keep a stale "showing" state. Unify this in any port.
- **[J]** IME is the most likely regression for this user base (Chinese and Japanese). WebKit and Chromium order `compositionend` and `keydown` differently; checking `isComposing` alone is not enough. Test real input methods on both engines.
- **[J]** Windows has no exact equivalent of a non-activating key window. Focus return and selection capture there need their own prototype.

---

## 6. Localisation and accessibility

**[F]** `src/node/macos/Resources/Localizable.xcstrings`: 505 KB, **1,092 keys**, source zh-Hans. 1,083 are fully translated to English and Japanese; 9 are marked not to translate. 189 keys contain placeholders (146 `%@`, 80 `%lld`, 1 `%lf`). **No plural variations** (a known English plural flaw is recorded in `docs/audits/2026-12-24-closeout-acceptance.md` §7.2).

- Keys are the Chinese source sentences. By literal match, 513 occur only in `AmaiMemoryUI` and 517 only in `Amai`.
- About 65 keys mention Mac, Finder, System Settings, Homebrew or ⌘-style keys and need per-platform wording.
- **[J] Sharing:** keep the String Catalog as the single source during coexistence. A script exports JSON per language, turning `%@`/`%lld` into numbered arguments. Reverse the direction only once most UI is web.
- `LocalizationTests.swift` checks (completeness, placeholders, no Simplified characters in Japanese) can run on the exported JSON.
- `scripts/localize.sh` extracts keys with the Swift compiler. Web code needs its own extraction, and `xcstringstool sync` must not remove keys that only the web uses.
- Dates come from system formatters in the interface language. `Intl` is close but not guaranteed identical.
- Language switching is immediate today (`InterfaceLanguageBundle.swift`); the page must receive a language event.

**Accessibility [F]:** few explicit annotations: 12 labels, 10 hidden, 5 traits, 1 element, 1 value, plus 76 `.help` tooltips. Most accessibility comes free from system controls. shadcn/Radix covers dialogs, menus and tabs; selectable rows, the grid with arrow keys and the timeline need explicit ARIA roles.

**Icons [J]:** the UI uses SF Symbols (at least 49 distinct names, up to 95). To my knowledge Apple's licence limits them to Apple platforms; confirm this. Expect to replace them with lucide, a visible change on macOS.

---

## 7. Test and preview infrastructure

**[F] What exists**

- `scripts/memory-preview.sh` starts an isolated app with synthetic data; edits live only in memory. Flags select tour, appearance, scale (empty/large), language and error states.
- `MainWindowTour.swift`: screenshots plus about 40 functional checks through the real window. The last full run was 41/41 in three languages, 102 shots per appearance (closeout audit §7.2).
- 24 reference images in `docs/assets/main-window/`.
- `PreviewFixture` implements all four closure groups (`PreviewFixture.swift:73, 160, 187, 212`). Export is not available in it.

**[J] Oracle for the web port**

1. **Fixture export:** serialise the seeded preview data as Hub responses (protobuf JSON). The same file drives the web preview and tests, so both UIs show identical data.
2. **Ported model tests:** the ~106 model tests become TypeScript tests against an in-memory Connect router (`createRouterTransport`).
3. **Text assertions:** the 36 rendering tests check that certain text appears. Port them as DOM assertions in three languages.
4. **Playwright walk-through** replacing the tour, with the same named checks, on Chromium **and** WebKit.
5. **Side-by-side screenshots** for human review. Pixel comparison with SwiftUI is not useful.
6. **Contract tests** of the proxy against a real Hub: allow-list, cancellation, stream end, queueing.
7. Native shell behaviour (§5) still needs checks in a real app on each OS.

---

## 8. Risks

### 8.1 Security and privacy (new with a web layer) [J]

- The page acts as **owner**: it can read everything including L4, change grants, erase data. It also renders **untrusted text** (window titles, OCR of web pages and mail, model output). A script injection would be a full compromise.
- Required: strict CSP (no remote origins, no inline script), no raw HTML rendering, Markdown images disabled (they could leak data through the URL), navigation and new windows blocked, external links only through `OpenExternal`, developer tools off in release builds, proxy allow-list.
- Screenshots and memory text must not land in a browser profile on disk: use a non-persistent data store. WebView2's crash reporting and URL reputation checks must be reviewed and switched off where they could send content or URLs out **[?]**.
- For L2 grants to external agents and for erasing, consider a native confirmation so that page code alone cannot complete them.

### 8.2 Resources

| Baseline [F] | Value | Source |
|---|---|---|
| App footprint, 3.5 days | median 269 MB, p95 426, max 497 | closeout audit §7.1 |
| Hub footprint | median 120 MB, p95 141, max 146 | same |
| CPU average | App 4.4 %, Hub 8.6 % | same |
| Product target | resident < 300 MB, CPU < 5 % of one core, idle ≈ 0 | `docs/product.md` §6 |
| Unix-socket round trip | 0.29 ms p50 at 50 KB | `docs/host-client-architecture.md:1060` |

App and Hub medians together are already about 390 MB, above the target. A web view adds processes for content, GPU and networking. **No measurement of that exists in the repository [?]**; the PoC must provide one.

- **[J] Rule:** no web process while no Amai window is open. Destroy the web view when the last window closes.
- That rule conflicts with an instantly appearing chat panel: keeping a web view warm costs memory all day, starting cold delays the panel. This is the main reason to keep the macOS chat panel native.

### 8.3 What users would notice

| Change | Mitigation |
|---|---|
| Long lists. Screen history pages by 30 with no upper bound | Virtualise from the start |
| Delay when opening the window | Native window appears at once with the right background; measure time to first content |
| Loss of the native look: toolbar, inspector animation, controls, scroll feel, SF Symbols | Keep the native frame and toolbar on macOS; accept the rest or do not migrate |
| Text selection, spell check, dictation, IME in editors | Test explicitly |
| Two implementations during coexistence | Freeze features on a page while it is being ported; keep the period short |

---

## 9. Migration order and coexistence [J]

### 9.1 Coexistence in the macOS app

- A per-page switch in `MainWindowView`: each page is either SwiftUI or a view into **one shared** `WKWebView`. Default stays SwiftUI until the page passes its acceptance checks.
- Keep the native toolbar (page picker, search field, refresh/more) during coexistence and send its events to the page. On Windows the page draws its own.
- `MainWindowModel` keeps routing. Add navigation messages in both directions for evidence, citations, "erase this range" and "open person".
- Edits on one side must refresh the other: reload on page change at first, `WatchChanges` later.

### 9.2 Order

| Step | Content | Effort | Acceptance |
|---|---|---|---|
| 0 | Foundation: bridge + proxy with allow-list and queue, TS client generation, design tokens, i18n export, fixture export, shell page, resource measurements | **L** | `Ask`-style stream and 30 images work in WKWebView **and** WebView2; memory and start-up numbers recorded; go/no-go |
| 1 | Screen history, record inspector, erase sheet; image format fix | **M** (+ S for the Hub option) | 28 model + 16 rendering behaviours; no HEIC failure in WebView2 |
| 2 | Activity | **M** | 11 model tests, thumbnails, day status |
| 3 | Memory and People, export UI | **L** | 17 + 20 tests, merge/undo walk-through |
| 4 | Settings: privacy, status, model, assistant, devices/join | **M** each for the larger tabs | 19 privacy tests, cloud confirmation flows |
| 5 | Windows onboarding content | **M** | Windows only |
| 6 | Chat content on Windows, after the native shell prototype | **L** | IME, focus return, streaming, cancel |
| 7 | macOS chat content | L | Only if step 6 shows equal start-up and memory; otherwise never |

Screen history comes first because it exercises every uncertain part at once: images, concurrency, long lists, app icons, a composite node operation. It also has the best test coverage. **For Windows**, steps 1–5 are all needed before a usable release because there is no SwiftUI fallback; joining a remote Hub (step 4) can move earlier if the first Windows node connects to an existing Hub.

### 9.3 Do not migrate on macOS for now

Menu bar, chat panel (shell and content), hot key, pairing approval panel, onboarding (permission flow), updater, open-at-login, system dialogs. The macOS main window should switch only if step 0 shows acceptable memory and start-up; the shared UI is worth building for Windows either way.

---

## 10. Open questions

**To verify by experiment**

1. Memory of a hidden, visible and closed web view (all helper processes), WKWebView and WebView2.
2. Time from click to first content; time from hot key to a usable input field.
3. Message-bridge throughput and byte encoding; stream latency per token.
4. HEIC in the shipped WebView2 runtime and in WKWebView.
5. IME behaviour with Chinese and Japanese input methods on both engines.
6. Transparent web view above `NSGlassEffectView`.
7. WebView2 telemetry, crash reports and profile files.

**To decide by the user**

1. Is an additive image-format option on the Hub acceptable under "keep the existing contract"?
2. Should the macOS main window eventually become web, or stay SwiftUI while Windows uses the web UI? The second avoids any macOS regression but keeps two implementations.
3. Is the assistant panel part of the first Windows release?

**Method limits:** effort classes are estimates from size and risk, not from a trial port. The RPC-use and string counts come from pattern matching. Rendering/model test split is from test names. External facts were checked only on the linked pages; the SF Symbols licence, WKWebView HEIC support and WebView2 privacy switches are from general knowledge.
