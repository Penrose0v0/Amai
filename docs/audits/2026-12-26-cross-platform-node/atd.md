# Atd source study (https://github.com/JUNERDD/Atd)

Commit studied: `c35e749ea4c584607dca9acb6cd54452a14f599f` (2026-12-12, "Merge PR #132 release/0.13.1").
Installed copy inspected (file names, sizes, Info.plist only): `/Applications/Atd.app`, version **0.10.7**, so older than the source.

Evidence labels
- **[code]** read in source at the commit above.
- **[plan]** stated in the maintainer's migration plan `docs/plans/2026-09-29-macos-native-frontend.md`. `docs/` was later git-ignored and the history rewritten, so it is not in the main tree; it is still publicly served through PR #12's ref (`refs/pull/12/head`). Measurements in it are the maintainer's, not reproduced here.
- **[history]** commit messages, PR text, issues, releases.
- **[bundle]** listing of the installed app.
- **[inferred]** my reading or engineering judgement, not something the source states.

Nothing from Atd was built or run. The app was not launched and `~/.atd` was not read. No runtime memory or CPU figure below is my own measurement.

Path shorthand: `AIShell/`, `AICore/`, `AIRelay/` = `apps/macos/Sources/<name>/`; `desktop/` = `apps/desktop/`.

---

## 0. The points that matter most

1. **Atd is macOS-only.** No Windows or Linux shell exists, and none is planned in the repo. It shows how to host a React UI in a native macOS shell. It gives no evidence about sharing that UI across platforms or about WebView2.
2. **It did not migrate from SwiftUI to web.** It moved from **Electron to a native Swift shell around the same React renderer** (PR #12, merged 2026-10-01). Since then, light floating surfaces have moved from web to native.
3. **"Hybrid" does not mean a thin shell.** The Swift side is about 197k lines (including tests and 11.8k generated). The web host itself is 859 lines; the rest is system features and native surfaces.
4. **Only four roles use the web UI**: main panel, settings, onboarding, generative views. Menu bar, selection toolbar, mini panel, result "island", capture overlays, permission guide, notifications, alerts and updater UI are native.
5. **One web view stays resident** (the panel, loaded hidden at launch). Settings is destroyed on close.
6. **The bridge is the best part to copy**: one TypeBox contract → JSON Schema → generated Swift Codable, validated on both sides, drift-checked in CI.
7. **There is no resource budget.** The plan says WebView + Node will not reach native memory levels, cites Raycast at 300 MB+ resident, and sets no target.
8. **The Node sidecar, not the web UI, dominates size**: about 82% of the 626 MB bundle; the renderer is 29 MB (<5%).

---

## 1. Layout, size, packaging, platforms

- **Licence: MIT**, verified in `LICENSE` ("Copyright (c) 2026 JUNER") and by the GitHub API (spdx `MIT`). [code]
- Repo created 2026-09-08; 1,272 commits; 66 stars. A young project with few outside reports, so absence of an issue is weak evidence. [history]
- pnpm + turbo monorepo plus a Cargo workspace. `AGENTS.md:24` describes the split: React renderer in `apps/desktop/src`, macOS shell in `apps/macos` (one SwiftPM package, thin XcodeGen app target), "The native app is the only frontend", client core in `apps/desktop/src/client/`. [code]

| Part | Language | Lines (git-tracked) |
|---|---|---|
| `apps/macos` | Swift | 196,611 (tests 21,010; AIShell 111,269; AICore 52,090, of which generated 11,831; AIRelay 3,481; AIComputerDriver 2,671) |
| `apps/desktop` (the renderer, despite the name) | ts / tsx / css | 70,411 / 82,112 / 13,209 |
| `apps/agent-service` | TS on Node | 151,686 |
| `packages/ui` | tsx / ts / css | 4,025 / 1,544 / 730 |
| `packages/agent-contracts`, `agent-client`, `plugin-kit`, `app-kit` | TS | 21,886 / 4,128 / 13,978 / 4,993 |
| `crates/file-index` | Rust | 4,689 (+252 napi) |
| `apps/chrome-extension` | TS | 16,114 |

- AIShell by area: Capture 23,504; Computer 19,493; Island 18,195; Selection 7,299; App 5,872; Recording 4,691; MiniPanel 4,319; Windows 4,297; Chrome 4,125; TaskActivity 3,184; Hotkeys 980; **Web 859**. SwiftUI is imported in 126 files, mostly Island, MiniPanel and TaskActivity; Selection, Capture and Recording are mostly AppKit. [code]
- Web packaging: `vite build` → `apps/desktop/dist-native`, copied into `Contents/Resources/renderer` by the "Embed renderer and service" build phase (`apps/macos/project.yml`), served in-process through the custom scheme `ai-app://renderer` (`AIRelay/RendererAssets.swift:7,42-58`). The page is not served by a local web server. [code]
- **Windows/Linux: none.** No WebView2, Tauri, WinUI or GTK code. What remains is `win32` branches in the Node service (`agent-service/src/storage.ts:34`, `config-lock.ts:92`, `login-shell-path.ts:170`, `mcp/launch-resolve.ts:152`, `diagnostics/doctor-probes.ts:212`). Packaging removes natives for other platforms (`apps/macos/scripts/service-pack/prune-arch.mjs:38`). The plan deletes the Windows branch of file search. [code][plan]
- Vite targets `safari18` only (`desktop/vite.config.ts:45`), so the bundle and its CSS are tuned to one engine. [code]
- iPhone app, PR #121 (closed, unmerged): fully native SwiftUI, "no Swift code shared with macOS", and no reuse of the web UI. [history]

## 2. Which surfaces are web, which are native

**Web roles** (`WebViewRole`, `AIShell/Integration/ShellServices.swift:7-13`), picked in the page by URL hash (`desktop/src/main.tsx:23-31`): [code]

| Role | Created | Lifetime |
|---|---|---|
| `panel` | At launch, `AIShell/App/ShellController.swift:106` | Resident |
| `onboarding` | On demand, `ShellController.swift:114-121` | While open |
| `settings` | On demand, `ShellController+Settings.swift:14` | "Closing releases the window and its web view; opening again builds a fresh one" (`AIShell/Windows/SettingsWindowController.swift:4-6,126-135`) |
| `view` | One per generated view, `ShellController+Views.swift:10` | While open |

Also: user apps and plugin surfaces in separate WKWebViews with their own scheme and own `WKWebsiteDataStore(forIdentifier:)` (`AIShell/UserApps/UserAppWebConfiguration.swift:40-75`), and a hidden WKWebView that rasterises pin icons (`AIShell/DesktopPins/PinIconRasterizer.swift`).

**Native surfaces**: status item and menus (`App/AppMenus.swift`), selection toolbar (AppKit), mini panel at the screen edge (SwiftUI in NSPanel), command island and result cards (SwiftUI, native Markdown), screenshot / annotation / recording / long-screenshot overlays (AppKit), permission guide docked under System Settings, notifications, NSAlert confirmations, file panels, Sparkle updater UI, per-window loading and recovery views, WidgetKit, Finder extension. [code]

**Prewarm, reuse, suspend** [code]
- The panel page loads at launch while hidden (`ShellController.swift:263-264`). The window is ordered front with `alphaValue = 0; ignoresMouseEvents = true` (`AIShell/Windows/PanelWindowController.swift:62-65`).
- "Hidden" keeps that state on purpose, because "`orderOut` throttles WebKit timers to 1/s" (`PanelWindowController.swift:4-7`; hide at :196-197, show at :126-127).
- No suspension or discarding of WebContent and no shared process pool was found.
- The page reduces its own work: a `window.visibility` event sets `data-window-visible` (`desktop/src/window-state.ts:22-31`), which the glow canvas, file search and modals read.
- Consequence [inferred]: at rest Atd always holds one WebContent process, the GPU/Network helpers WebKit needs, the shell and a Node service. That is reasonable for a chat panel summoned many times a day; it is a poor default for a background recorder whose window is opened occasionally.

## 3. Bridge between page and shell

**Transport** [code]
- JS → Swift: `window.webkit.messageHandlers.aiNative.postMessage`, either `{type:'call', id, method, params}` or `{type:'post', …}` (`desktop/src/native-bridge/contract.ts:48-52`, `client.ts:119-142`).
- Swift → JS: `callAsyncJavaScript("window.aiNative.deliver(message)")` (`AIShell/Web/WebViewHost.swift:174-209`).

**Schema and type generation** [code]
- Contract written in TypeBox under `desktop/src/native-bridge/*.ts`, `contract.ts` being the "single source of truth": **84 calls, 21 posts, 39 events**. The user-app bridge is separate and small: 4 calls, 4 posts.
- `desktop/scripts/export-bridge-schema.mjs` writes `desktop/src/native-bridge/native-bridge.schema.json` (17,714 lines); `--check` runs in lint.
- `apps/macos/scripts/generate-bridge-types.mjs` with `bridge-emitter.mjs` emits Swift Codable. Decoding checks unknown keys, lengths, patterns, ranges, item counts and literals, "since the page's messages cross a trust boundary" (`bridge-emitter.mjs:1-4`). `codegen:check` runs in CI.
- They wrote their own generator because quicktype and swift-openapi-generator failed: output that did not compile under Swift 6, or no validation of lengths/patterns (7 of 13 invalid probes accepted). [plan] For Amai this predicts friction with off-the-shelf generators if strict validation is wanted. [inferred]

**Versioning**: none in the native bridge; page and shell ship in the same bundle. The shell–service side has `protocolVersion`, `epoch` and `buildId` in `endpoint.json` (`agent-service/src/index.ts:300-315`) and an epoch precondition header on relayed requests. [code]

**Request/response, streaming, errors, cancellation** [code]
- A refused call is answered with `error` for its id (`AIShell/Web/BridgeMessageHandler.swift:36-46`). JS validates every message from Swift and drops/logs invalid ones (`client.ts:153-176`).
- No generic timeout or cancel for bridge calls was found [inferred from `client.ts`]. HTTP fetches through the scheme handler are cancellable via `stop` (`AIRelay/SchemeTaskTable.swift:21-23,40`).
- `AICore/Bridge/BridgeOutbox.swift`: at most one `callAsyncJavaScript` in flight per view. Three message scopes: *state* (latest value only, replayed to each ready page), *app* messages (kept across reloads), *document* messages (dropped on unload). Batches ≤4 MiB, document generation counters. Their measurement: 8.1 ms p99 for a 2,000-frame burst, against 141 ms when batching only per run-loop turn (`BridgeOutbox.swift:5-22`).
- Back-pressure: when the page falls behind, its streams are closed (`WebViewHost.swift:155-164`).
- **Business data does not go through bridge calls.** The page does same-origin `fetch('/v1/…')`; the scheme handler relays to the service and adds the Authorization header. Streams are "virtual sockets" multiplexed over the bridge (`AIRelay/VirtualSocketPipe.swift`: max 16, only subscribe/ping upstream, close code 1012 on service restart), because a scheme handler cannot carry WebSockets.

**Trust boundary** [code]
- Messages accepted only from the main frame of `ai-app://renderer` (`AICore/Bridge/RendererOrigin.swift:55-59`) and the expected web view instance (`BridgeMessageHandler.swift:25-31`).
- Navigation is locked (`RendererOrigin.swift:40-51`, `WebViewHost.swift:280-291`), `window.open` refused (`WebViewHost.swift:307-312`), external links go through `link.open`, http/https only.
- Relay gate (`AIRelay/RendererSchemeHandler.swift:10-22,58-87`): Origin and mainDocumentURL check, path normalisation, `x-ai-relay: 1` on mutations, then a **route manifest that denies by default**. Every service route must declare `exposure: 'renderer' | 'shell'` or startup throws (`agent-service/src/relay-routes.ts:66-75`); a manifest that fails to decode denies everything (`AICore/Relay/RouteManifest.swift:3-5`).
- The page never holds the service token.
- CSP is sent as a header (`AICore/Relay/ContentSecurityPolicy.swift:46-63`): `default-src 'self'`, `script-src 'self'`, `style-src` with `unsafe-inline`, `connect-src 'self'`, `object-src 'none'`. WebKit does not enforce `frame-ancestors` for custom schemes. [code][plan]

## 4. Backend process

- `agent-service`: TypeScript on a bundled official Node binary. Fastify HTTP `/v1` plus WebSocket `/v1/stream`, default host `127.0.0.1` (`agent-service/src/config.ts:203`), OS-assigned port. After listening it writes `endpoint.json` with url, pid, epoch, protocolVersion and buildId (`src/index.ts:300-315`). Every route needs a bearer token, compared with `timingSafeEqual` (`src/auth.ts:9-13,62-65`). [code]
- The shell spawns it with `Process`, logs to a rotated file (`AIRelay/ServiceProcess.swift:30-78`), waits up to 15 s for the endpoint (:82-99). Stop: shutdown request → 20 s graceful → 2 s → SIGKILL (:136-168). [code]
- `AIRelay/ServiceSupervisor.swift:5-19`: an existing service is reused only if it runs the same build **and** its executable is inside this app bundle; restart backoff 500 ms → 15 s; three exits in 5 minutes open a circuit breaker; a generation counter guards against stale callbacks. [code]
- Debug builds only connect; they never start the service. [code]
- Other processes: `atd-computer-driver` (separate so a crash in private-symbol calls does not take down the shell, `project.yml`), `atd-chrome-host`, MCP and browser workers. The Rust file index is a napi addon in a worker thread, not a process. [code]

## 5. Native feel: what it costs

- **Material/transparency**: transparent WKWebView over `NSGlassEffectView` (macOS 26) or `NSVisualEffectView` (15) (`AIShell/Windows/NativeMaterialView.swift`). This needs **private WebKit API**: `drawsBackground = false` and `useSystemAppearance`, guarded by `responds(to:)` (`AIShell/Web/WebKitPrivate.swift:3-31`). The plan accepts that there is no public alternative for a transparent page over glass. [code][plan]
- **Dragging**: WKWebView ignores `-webkit-app-region`. The page publishes drag rectangles (`desktop/src/native-host/drag-regions.ts:112-200`, Mutation + Resize observers); Swift hit-tests in `mouseDown`, calls `performDrag`, and honours the system double-click setting (`AIShell/Web/WindowDraggingWebView.swift:4-40`). Traffic lights are the real ones. [code]
- **Resize flicker**: no dedicated fix found. The native window owns "the outer clipping, edge, blur and shadow" and the page paints a shared translucent fill (`desktop/src/styles.css`, `.task-panel`); only `view` windows get their fill natively. Whether live resize flickers is not verified. [code]
- **IME**: `packages/ui/src/lib/ime.ts` (`isComposingKey` = `isComposing || keyCode === 229`, `ignoreComposingEscape`, `useCompositionQuery`), used in about 20 components. CodeMirror draws the caret because WebKit's left a ghost (`editor-state.ts:99`). Fixes: `bc3ba4fd`, `f97a2d4a`. Directly relevant to Amai's Chinese and Japanese users. [code][history]
- **Focus and keyboard** are the largest recurring cost: `Support/PanelKeyboard.swift`, shortcut-release handling, panel click activation using private `_setPreventsActivation:`, and `desktop/src/features/agent/use-panel-window.ts:5-49`, needed because a hidden page refuses element focus. [code]
- **Shortcuts and Edit menu**: Undo/Redo are forwarded to the page as `edit.command`, since CodeMirror's history is invisible to WebKit's undo stack (`desktop/src/lib/edit-commands.ts:3-28`). [code]
- **Files and paste**: drops, promised files and pastes are handled natively because Blob bodies arrive empty in the scheme handler (`AIShell/Web/ShellWebView.swift`). [code][plan]
- **Context menus**: web components in the page (history list, cards); native NSMenu for shell surfaces. [code]
- **Fonts**: bundled Inter Variable, not SF, so text differs from system apps. **Dark mode**: the shell sets the app appearance and the page follows `prefers-color-scheme` (`desktop/src/theme/color-scheme.ts`). **Accent and reduced transparency** are pushed by event, as WebKit lacks `prefers-reduced-transparency`. [code]
- **Workarounds**: about 64 comments naming WebKit in renderer/UI code: glass compositing (`packages/ui/src/styles.css:356-385`), `animationend` suppressed at alpha 0 (`panel-modal.css:99`), rAF paused in the hidden panel (`drag-regions.ts:144`), key-up lost while Command is held, SVG/MathML paint bugs, a `content-visibility` bug (281570). [code]

## 6. Floating windows, hot keys, first paint

- Panel: `NSPanel` with `.nonactivatingPanel`, titled and resizable (`PanelWindowController.swift:36-41`), `.fullScreenAuxiliary, .moveToActiveSpace`. Showing by shortcut waits up to 2 s for the keys to be released. [code]
- **No web surface is sized to its content.** The panel is user-resizable; every autosizing popup is native. So Atd offers no proven recipe for an autosizing web popup. [code]
- Hot keys: Carbon `RegisterEventHotKey`, pressed and released (`AIShell/Hotkeys/CarbonHotKeys.swift:5-53`). Double-tap modifiers use global NSEvent monitors and need Accessibility (`ModifierTapMonitor.swift`). Non-exclusive registration never reports a conflict, so occupancy by other apps cannot be detected. [code][plan]
- The hot-key set is pushed by the panel page; **until the page loads, no shortcut is registered** (`HotKeyRegistrar.swift:6-9`). [code]
- First paint: resident preloaded panel; `Windows/WindowLoadingStage.swift` shows a native loading view until the page reports ready, and a native recovery view after 5 s; immutable cache headers; state and i18n primed before the first render; settings modules preloaded. [code]

## 7. Front-end stack

- React 19.3 with React Compiler, Vite 8, Tailwind 4 (CSS-first), shadcn style `radix-rhea`, lucide. About 36 base components in `packages/ui`, tokens in `packages/ui/src/styles.css`. [code]
- State: TanStack Query with retry and refetch-on-focus off, invalidated by pushes (`desktop/src/lib/query-client.ts:21-50`); otherwise external stores and hooks, no Redux or Zustand. **No router library**: window by hash, view by state. [code]
- Long lists: TanStack Virtual for history (`history-list.tsx:53`), `content-visibility: auto` for transcripts. [code]
- i18n: i18next, 13 namespaces, en and zh-CN; English bundled, others lazy. Native strings live separately in a String Catalog, with the language pushed by `language.set`, so **text is maintained in two systems**. [code]
- Tests: 64 renderer test files / about 302 `it` in vitest + jsdom over a fake bridge; about 607 in agent-service; about 713 Swift `@Test`, some with a real WKWebView. **No Playwright or visual tests of the renderer**; PRs repeatedly note visual acceptance was not performed. [code][history]
- **No plain-browser mode.** Outside the shell the page shows a "runs only inside the app" notice (`main.tsx:35-37,166-171`); the earlier browser preview was removed in the migration. The project's own debugging notes list the cost: CDP tools cannot attach to WKWebView, so every rendered check goes through the Debug app and Safari Web Inspector (`.agents/skills/runtime-debugging/SKILL.md`). [code]

## 8. Build and distribution

- `pnpm dev` runs service, Vite (127.0.0.1:5181) and the Debug app. The scheme handler proxies Vite modules (`RendererAssets.swift:60-134`); the HMR WebSocket connects directly, allowed only by the dev CSP (`ContentSecurityPolicy.swift:36-44`). Hot update about 24 ms. [code][plan]
- SwiftPM + XcodeGen, macOS 15+, arm64 and x64 as separate builds. Sparkle with a feed per architecture and hourly checks (`App/AppUpdater.swift`). Developer ID, hardened runtime, notarised; only Node gets `allow-jit` and `disable-library-validation` (`apps/macos/SIGNING.md`). [code]
- Installed 0.10.7 is **626 MB** [bundle]: agent-service 395 MB, Node 116, main binaries 39, renderer 29 (953 files), plug-ins 26, signature 16, frameworks 2.9.
- arm64 DMG sizes [history]: Electron 350–357 MB; native 0.3.0 511, 0.4.0 412, 0.7.1 327, 0.7.2 131, 0.13.1 161 MB. **Leaving Electron did not shrink the app by itself**; the first native release was larger, and pruning the Node pack is what brought it down. [inferred from the sequence]

## 9. Resource cost

- No memory or CPU budget, and no test of WebContent memory. The plan's risk section: "没有资源占用目标：WebView 加 Node 的内存不会降到纯原生水平。按 Raycast 的实测，常驻约 300MB 以上" (`atd-native-plan.md:430`). The Raycast figure is second-hand; I did not fetch that post. [plan]
- Maintainer figures: file index about 190 MB physical, p95 query 7 ms. PR #5 (Electron era): eager JS, gzipped, panel 698 → 468 KB and settings 812 → 287 KB; panel ready about 90 ms. `092a301f` releases idle agent sessions after 10 minutes because memory grew with tasks. [plan][history]
- Crash recovery: `webViewWebContentProcessDidTerminate` rebuilds the web view and keeps queued app events (`WebViewHost.swift:299-304`); more than 3 crashes in 60 s shows a native recovery card (`WebViewHost+Diagnostics.swift:28-54`). [code]

## 10. Trouble and history

- PR #12 (merged 2026-10-01, +84,027 / −21,385, 138 commits): "Replaces the Electron app and the browser preview with a native macOS shell that hosts the React renderer in a WKWebView". Stated motive: native window behaviour and Liquid Glass, modelled on Raycast 2.0. About 8k lines of client core stayed in TypeScript. [history][plan]
- Web → native afterwards: result cards, Markdown and review moved to the native island (`2eab3632`, `1ad8ef9b`); issue #90 asked for a lightweight window instead of the full panel. [history]
- Spike results worth reusing on macOS [plan]: ArrayBuffer bodies up to 32 MiB work in a scheme handler, Blob/File bodies silently become 0 bytes and streams error; answering a stopped scheme task must be avoided; custom schemes get no CORS preflight, so cross-origin POSTs reach the handler and must be refused there; a custom scheme counts as a secure context; alpha 0 keeps timers at full speed, `orderOut` drops them to 1/s.
- Recurring fixes concentrate on focus, keyboard hand-off and activation: `d48047ff`, `74bea92a`, `bd3f9218`, `29468265`, `145500a3`, `7d66f8c5`, `bbd3a98f`, `46bae1c07`, `b957e94f8`. Bridge hardening: `a22b59dc`, `5014376e`, `fec7844e`. [history]
- Issues: #130 bundled Node crashes with SIGTRAP on Intel (open), #131 unnamed process in the task manager, #73 full-screen summon and permission wording, #54 and #56 shortcuts and placement. None reports a blank web view or web-view memory, but the user base is small. [history]

## 11. Lessons for Amai (all engineering judgement)

**Adopt**
1. One typed contract in TypeScript → JSON Schema → generated native types, validated on both sides, with a CI drift check.
2. A relay in the native side, so the page never holds the Hub token, with default-deny route exposure. This suits Amai, where access is enforced by the backend.
3. Outbox rules: one delivery in flight, latest-value state replayed to a new page, app vs document message scopes, a bounded backlog.
4. Navigation lock, header CSP, origin / main-frame / view-identity checks.
5. Native loading and recovery views around every web window, with a crash limit.
6. IME helpers from day one.
7. Keep tray/menu, hot keys, small floating surfaces, overlays, permissions and notifications native. Atd is moving further in this direction.
8. Per-window entry chunks; settings-type windows destroyed on close.

**Do differently**
1. **Validate WebView2 ourselves.** Atd cannot answer it. To test on Windows: serving local assets and intercepting requests, streaming, message throughput, title-bar dragging, transparency/Mica, IME, focus of non-activating windows, memory after close. The likely APIs (`SetVirtualHostNameToFolderMapping`, `WebResourceRequested`, `chrome.webview.postMessage`, `app-region`, `TrySuspend`, `MemoryUsageTargetLevel`) are from my own knowledge, not from Atd, and need checking.
2. **Keep the contract platform-neutral**, with capability flags. Atd's has macOS concepts throughout and its CSS assumes WebKit.
3. **Keep a plain-browser mode with a mock bridge**, and run Playwright on both Chromium and WebKit. Atd dropped this and pays for it in every rendered check. For a UI that must run on two engines it is close to a requirement.
4. **No Node sidecar.** Amai already has a Go Hub, and the Node back end will be Go or Rust.
5. **Do not keep the main web view resident by default.** Destroy it on close, measure reopen time, and preload only if the measurement demands it. Amai is a long-running background app with a resource-efficiency constraint; Atd is a summon-often chat panel.
6. **Core functions must not depend on a page.** Capture state, pause/stop and hot keys must work with no web view loaded, unlike Atd's hot-key registration.
7. **Set budgets first** (idle memory with no window, memory with the window open, cold open time, bundle size) and use them as phase acceptance criteria against the current SwiftUI app.
8. **Avoid private WebKit API** if possible: use an opaque or native-framed content area rather than a transparent page over glass.
9. **Plan for two string systems.** Atd duplicates native and web strings; Amai has three languages, so generate both from one source.

**Correction to the premise.** "Follow Atd's hybrid architecture" is sound for macOS shell structure. Atd does not show that the approach costs little native code, that it saves memory, or that it works across platforms. Those three need Amai's own PoC.

## 12. Not verified

- Atd's real memory, CPU, energy and launch time; all figures are the maintainer's or Raycast's.
- Anything about Windows/WebView2 behaviour.
- The Raycast 2.0 engineering post (linked in the plan, not fetched).
- Internals of the signing scripts, and most of the bridge generator beyond its header and helpers.
- Whether the 0.10.7 bundle breakdown still holds for 0.13.1 (only the DMG size, 161 MB, is known).
