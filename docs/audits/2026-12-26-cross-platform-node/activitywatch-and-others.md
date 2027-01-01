# ActivityWatch and comparable projects: source study

Read-only study of shallow clones (2026-12-26). Nothing was built or run; no Windows machine was involved. Benchmarks, memory figures and "verified" statements quoted from projects are **theirs**, not reproduced.

Labels: **[code]** seen in source · **[doc]** the project's own README/ADR/design doc · **[issue]** issue tracker · **[inferred]** my judgement.

## 0. Commits studied

| Repo | SHA | Repo | SHA |
|---|---|---|---|
| ActivityWatch/activitywatch | f8904a9 | yetone/alma (Go) | 7e64038 |
| aw-qt | 28d5219 | yetone/magpie (Go) | abbe69d |
| aw-tauri | b20194f | egoist/mygo (Go) | 514b0fc |
| aw-server-rust (also holds the live aw-client-rust) | ba5552d | Wox-launcher/Wox (Go) | d1828c5 |
| aw-watcher-window | bcd97fb | y3owk1n/neru (Go) | 86f860e |
| aw-watcher-afk | c98257f | dagucloud/dagu (Go) | 311162b |
| aw-watcher-window-wayland | 8f55d65 | web-casa/divemakeup (Go) | f767e2d |
| 2e3s/awatcher (Rust) | 6e3aeee | qoli/WindowsAgent (Go) | 042f9c6 |
| aw-android | 927367e | nskaggs/perfuncted (Go) | 8d9c24a |
| aw-webui | 5a365aa | glint (Go) | 6319c4c |
| yuka-friends/Windrecorder (Python) | df06bfb | deploymenttheory/go-bindings-winrt | dd0fccd |
| CapSoftware/Cap (Rust) | fa6ffc4 | saltosystems/winrt-go · go-winrtapi | b298124 · 9db1b59 |

---

## 1. ActivityWatch architecture

### 1.1 Parts and state of the migration
- Bundle = submodules: Python `aw-core/aw-client/aw-server`, watchers `aw-watcher-afk/-window/-input`, shells `aw-qt` and `aw-tauri`, `aw-server-rust`, `awatcher`, `aw-notify-rs` (`activitywatch/.gitmodules`) **[code]**.
- **Two distributions ship side by side** (v0.14.5, 2026-12-21). `TAURI_BUILD=true` drops aw-qt but still builds the **Python** window/AFK watchers; the Linux Tauri bundle uses awatcher (`activitywatch/Makefile`) **[code]**. README:259 still calls aw-server-rust the "planned future default" **[doc]**.
- Release assets: Windows setup 80 MB (Qt/Python) vs 42 MB (Tauri); macOS arm64 dmg 65 vs 51 MB. Windows setup downloads at reading time: 5389 vs 255 (GitHub API). **Tauri is not yet what users run**, so it is weak evidence for "Tauri works at scale".

### 1.2 Protocol
- Rocket mounts `/api/0/{info,buckets,query,import,export,settings}` (`aw-server/src/endpoints/mod.rs`, `build_rocket`) **[code]**. Heartbeat: `POST /api/0/buckets/<id>/heartbeat?pulsetime=` (`endpoints/bucket.rs:214-247`).
- Merge rule: same data and gap ≤ pulsetime → extend the last event, else insert (`aw-transform/src/heartbeat.rs:12-57`) **[code]**.
- Pulsetime must allow for jitter: `max(1.5×poll, poll+1)` (`aw_watcher_window/main.py:31-40`); a tighter value broke merge chains **[code]**.
- Offline queue, Rust: append-only JSONL + `.offset` + `.lock`, synced to disk before returning, 10 s pre-merge before commit, reconnect every 10 s, HTTP 400 dropped (`aw-client-rust/src/queue.rs`) **[code]**. The macOS Swift helper has a second, in-memory queue of its own (`macos.swift:466-`): the same function written twice because the watcher is in another language.
- Store: SQLite WAL, `synchronous=FULL`, commit every 15 s (`aw-datastore/src/worker.rs:36, 506-515`) **[code]**.

### 1.3 Localhost access control
- **Default is no authentication** **[code]**. Optional Bearer key, constant-time compare, `/api/0/info` exempt (`endpoints/apikey.rs`). Host-header check against DNS rebinding, only when bound to loopback (`endpoints/hostcheck.rs`, GHSA-v9fg-6g9j-h4x4). CORS admits any `moz-extension://`, narrowed later (`endpoints/cors.rs`, `extension_cors.rs`).
- activitywatch#1199 (open): any local process can read everything. aw-tauri#327: over-broad `localhost:*` capability and token visible in argv; aw-tauri#340: token written to the debug log **[issue]**.
- Fixed port 5600: on Windows, WinNAT/Hyper-V may reserve it → `WinError 10013`, server dies silently (activitywatch#571, #1594) **[issue]**.

### 1.4 Web UI
- Vue 2.7 + Bootstrap-Vue 2 + Vite 7 (`aw-webui/package.json:37-39,68,132`), static files served by the **same** Rocket server from embedded assets; UI talks plain REST through `aw-client` JS. Same bundle on desktop, browser and Android **[code]**.

### 1.5 Why Python → Rust/Tauri
- Python memory: ~40 MB server + ~30 MB per watcher; the maintainer's own first remedy was "put the server and watchers in the same process" (activitywatch#31, 2017) **[issue]**.
- PyInstaller + Qt unreliable; Electron rejected for running Chromium "for the tray icon" (aw-qt#32) **[issue]**.
- Antivirus false positives on the frozen, unsigned Python binaries (activitywatch#181, #140, #791, #797; signing still open in #632) **[issue]**.
- Still Python: window and AFK watchers on Windows/X11 and the macOS AFK watcher **[code]**.

### 1.6 What the multi-process model cost **[issue]** unless noted
- Orphans: parent crash (aw-qt#19), SIGTERM during start (aw-qt#170), still running after logout (aw-tauri#190), duplicates (activitywatch#447).
- Lost data: crashed watcher not restarted (aw-qt#103). Hangs on quit: aw-qt#172, aw-tauri#372.
- **[code]** Supervision alone in aw-tauri is `manager.rs`, 2,332 lines: 3 restarts, 2/4/8 s backoff, stable after 60 s (51, 120, 278-296); Windows stop = `TerminateProcess`, no graceful path (620-642); Job Object `KILL_ON_JOB_CLOSE` (644-671, 1127-1187); Linux `PR_SET_PDEATHSIG` (679-698); macOS `/bin/sh` watchdog polling the parent every second (705-746).
- **[code]** Counter-example: **awatcher's bundle runs idle + window watchers + tray + the whole aw-server in one process**, one tokio current-thread runtime (`awatcher/src/main.rs:18-92`, `src/bundle/server.rs:6-30`). Same functions, no supervisor.

---

## 2. Watchers per platform

### 2.1 Lines of code
| Part | Lines |
|---|---|
| Window, Windows | 114 (`windows.py`) |
| Window, macOS | 1,260 Swift (`macos.swift` 1144 + `macos_state.swift` 116) + ~320 of JXA/AppleScript/Python glue |
| Window, X11 | 367 (`xlib/xprop/xauth`) |
| Window, shared | 1,142 (`main` 518, `lib` 92, `config` 138, `privacy_filter` 202, `research_filter` 192) |
| AFK | Windows 82 · macOS 33 · Unix 641 · shared 186 |
| awatcher (Linux) | shared ~820+ (`idle` 404, `watchers` 158, `report_client` 257); 13 backend files, 39–313 each |

Taking ActivityWatch's scope (title + idle, no pixels or trees), platform code is roughly as large as shared code; the largest single part is macOS, because it is event-driven and reads AX.

### 2.2 Windows
- `GetForegroundWindow` + `GetWindowText` (`windows.py:63-69`), polled every 1 s (`config.py:12-19`) **[code]**.
- `OpenProcess(PROCESS_QUERY_INFORMATION)` + `GetModuleFileNameEx` (11-25): **denied for elevated windows** (activitywatch#889). The fallback is WMI (72-102), which cost 5–10 % CPU in WMI Provider Host (#654). Alma, neru, mygo use `PROCESS_QUERY_LIMITED_INFORMATION` + `QueryFullProcessImageName` instead **[code]**.
- UWP: foreground window belongs to `ApplicationFrameHost`; fix enumerates children and takes the one with a different pid (38-60); the child can be missing for ~1 s after activation. Reported 2018 (activitywatch#182), fixed only recently.
- hwnd 0 (UAC, lock, secure desktop) → skip (`lib.py:38-75`).
- Idle: `GetLastInputInfo` + `GetTickCount64`, with handling for 32-bit wrap and for `dwTime` moving backwards after `SendInput` (`aw_watcher_afk/windows.py:46-76`). **Lock detection is a TODO returning False** (41-43).

### 2.3 macOS
- `NSWorkspace` activation + `AXObserver` focus/title + 10 s reconcile poll (`macos.swift:387-429, 762-900`). Firefox web area search capped at 384 elements. Observers not removed leaked 7,339 Mach ports and 6.1 GiB wired memory (aw-watcher-window#139).
- `privacy_filter` cannot be applied in the Swift helper, so that strategy **refuses to start** when a filter is configured (`main.py:206-217`): fail-closed, but it shows what a rule split across processes/languages costs.
- Excluded window → pulsetime 0, so the merge does not bridge over the excluded period (`main.py:298-303, 429-448`).

### 2.4 Linux
- X11: `_NET_ACTIVE_WINDOW`, `_NET_WM_NAME`, `WM_CLASS`; under Wayland it sees XWayland only and warns (`main.py:109-127`).
- Wayland has no common way. awatcher tries at runtime, first that works (`watchers/src/watchers.rs:78-134`):
  - idle: `ext-idle-notify-v1` → KDE idle → X11 screensaver → Mutter D-Bus;
  - window: `wlr-foreign-toplevel` → COSMIC toplevel-info → **KWin script over D-Bus** → **GNOME Shell extension the user must install** → X11.
- So on GNOME, the most common desktop, even the window title needs a user-installed extension.

### 2.5 Android → §4.

---

## 3. aw-tauri

- Server runs **inside** the Tauri process (`lib.rs:1816-1817`) **[code]**; watchers are child processes.
- Main webview is created at start with `.visible(false)` pointing at the local URL (1830-1838); closing hides it (2146-2153). **It is never destroyed**, so a tray app pays for a webview all day.
- Consequence: webkitgtk up to 400 MB with the window closed (aw-tauri#223) → a separate `--mini` mode, "tray + server, no Tauri WebView (~400 MB saved on Linux)" (`mini.rs:1-2`). That figure is theirs, for Linux; I found none for WebView2.
- WebKitGTK: blank windows/DMA-BUF crashes needing an environment workaround (`webkit_env.rs`, aw-tauri#97).
- Linux without a tray: aw-qt#187, activitywatch#1615.
- Autostart: ~2,280 lines (`autostart.rs` 1237 + `autostart_entry.rs` 1041): macOS login items drop arguments → LaunchAgent; Windows registry; XDG `Hidden=true` (#375); an installer-made startup shortcut the toggle cannot remove (activitywatch#1640).
- `csp: null` in `tauri.conf.json`.

---

## 4. aw-android

- aw-server-rust built as a `cdylib` by a Gradle cargo plugin (`mobile/build.gradle:176-187`), loaded by `System.loadLibrary("aw_server")` (`RustInterface.kt:113-141`); ~a dozen string/JSON JNI functions with panics caught at the edge (`aw-server/src/android/mod.rs:86-389`, guard at 137) **[code]**.
- A foreground service runs the loopback HTTP server; the same web UI is shown in a WebView. Kotlin watchers skip HTTP and write through JNI.
- **Reused: store, query, server, web UI. Not reused: any watcher.** Kotlin: UsageStats 375 (`UsageStatsManager.queryEvents`, :233), sessions 416, browser URLs through an AccessibilityService 559, media 379, screen state 212.
- **[inferred]** For Amai the reusable mobile part would be protocol client, outbox, redaction and rules, which Go (gomobile) and Rust (JNI/UniFFI) can both supply; this does not decide the language.

---

## 5. Windows perception

### 5.1 Capture and exclusion
| Project | API | Notes |
|---|---|---|
| Windrecorder | GDI through `mss`, or ffmpeg | `record.py:745-772`; exclusion = skip the sample when the foreground **title** contains a word (`record_screen.py:127-133`) |
| Cap (Rust, `windows` 0.60) | WGC | below |
| mygo, WindowsAgent (Go, no cgo), Wox (Go + C++) | WGC | §6 |
| divemakeup (Go) | DXGI duplication, GDI fallback | `windows_dxgi.go`, `windows_observe.go:695` |
| neru (Go) | GDI `BitBlt` | hides its own windows for the moment of capture (`capture_exclusion.go`) |
| alma (Go) | activity recorder: full-display JPEG from the desktop host (`recorder.go`, `HostShot`); screenshot tool: `PrintWindow` with full content for one window (`desktop-native/internal/app/sl_winwindow_windows.go:443-477`) | sensitive apps skipped by app only |

Cap details **[code]**:
- Support check and per-property probing (`IsBorderRequired`, `IsCursorCaptureEnabled`, `MinUpdateInterval`) (`crates/scap-direct3d/src/lib.rs:241-246, 423-442, 574-586`); adapter pinning with WARP fallback (268-331); pool rebuilt on size change after a device-removed check, because the failure otherwise ends the process on an uncatchable thread (717-756).
- 8-bit SDR formats only; HDR affects pacing, not colour (`sources/screen_capture/windows.rs:410, 469-471`).
- **Excluding other windows from a display capture exists only on macOS**: `excluded_windows` is `#[cfg(target_os = "macos")]` (`screen_capture/mod.rs:568`). On Windows Cap hides only **its own** windows with `WDA_EXCLUDEFROMCAPTURE` (`platform/windows.rs:180-217`), from build 19041, and turns it off on remote/virtual displays, where the window would vanish (`capture_exclusion.rs:7-16, 59-86, 147-153`).
- **[inferred]** No studied project excludes third-party windows from a Windows display capture, and `SetWindowDisplayAffinity` applies only to a process's own windows. The equivalent of ScreenCaptureKit's exclusion list is **per-window WGC capture of permitted windows**. `CreateForWindow` is used by mygo (`capture_windows.go:274`) and Wox (`window_capture_windows.cpp:187`).

Yellow border: Cap sets `IsBorderRequired=false` when the property exists (654-655). WindowsAgent first calls `GraphicsCaptureAccess.RequestAccessAsync(Borderless)`, then sets the property and **reads it back** (`borderless_windows.go:31-112`). **Not verified:** whether an unpackaged app is granted this without a prompt on each Windows version.

Idle desktop: WGC can send no frame when nothing changes, so waiting on a long-lived pool timed out; WindowsAgent keeps item and device but makes a new pool and session per request (`docs/design/persistent-wgc-worker-runtime.md`) **[doc]**. Relevant to Amai's low-rate sampling.

HDR: WindowsAgent requests `R16G16B16A16_FLOAT` on HDR displays and tone-maps in a compute shader (`capture_windows.go:46, 165-207, 372-377`); divemakeup reads the SDR white level (`windows_hdr_cloak.go`). Cap and mygo do not handle it.

DPI: Cap assumes per-monitor-aware (`scap-targets/src/platform/win.rs:77-80`); window bounds from `DWMWA_EXTENDED_FRAME_BOUNDS`, cloaked windows dropped with `DWMWA_CLOAKED` (1127, 1164, 1259); mygo the same.

### 5.2 OCR (`Windows.Media.Ocr`)
- **One engine = one language.** Alma picks a non-Latin recogniser when present (`ocr_lang.go:146-163, 218-226`); Wox runs several languages and removes duplicate lines (`media_ocr_windows.cpp`, `recognizeLanguages`; `ocr_windows.go:182-195`).
- **Language packs may be missing**; the engine is then null and the user must be told (alma `ocr_windows.go:515`; Cap `engine_windows.rs:61-62`).
- **Size limit**: `MaxImageDimension`; alma (648-653) and Cap (64-75) downscale; Wox also caps at 2.6 M pixels (`media_ocr_windows.cpp:172, 208-227`); Windrecorder tiles above 4,000 px (`ocr_manager.py:383-417`). Downscaling a 4K window loses small text; tiling is the better fit **[inferred]**.
- **CJK text comes back one character per word**, so line text has spaces ("活 动 记 录"), which breaks trigram/LIKE search; alma re-joins (`ocr_lang.go:259-298`). Cap uses `Line.Text` as is (95).
- Quality: Windrecorder's table (1080p, 5900X): Windows OCR zh 0.26 s / 90.2 %, en 0.34 s / 83.0 %, **ja not tested**; Tesseract zh 94.1 % / 1.58 s; WeChat OCR zh 96.7 %. The metric is only character-set overlap (`ocr_manager.py:659-680`), so treat as weak. Complaints: #18 (low Chinese accuracy, partly low-resolution recording), #186 (no mixed languages).
- neru **left** the platform engines: different words and boxes per platform, and on Windows only the account's first language, so accents were lost. It now uses its own pure-Go model (`docs/adr/0016`) **[doc]**.
- **Do not spawn PowerShell or a CLI per image.** Windrecorder does (`ocr_manager.py:540-559`). Wox did until security software blocked it as "suspicious PowerShell script" (Wox#4721) and moved to native calls. Alma dropped PowerShell for focus because it timed out on busy machines (`focus_windows.go:21-26`).
- Wox runs WinRT OCR in a **short-lived helper process** so its memory is returned (`util/ocr/README.md`, `helper_windows.go`) **[doc]**. Whether memory really grows in a long-lived process is **unverified** and worth a PoC.

### 5.3 UI Automation
- **Best pattern is Cap's Rust reader**, 402 lines (`apps/desktop-gpui/meeting-platform/src/windows/uia.rs`) **[code]**: one dedicated MTA thread, `IUIAutomation2` connection/transaction timeouts 400/200 ms (43-45, 80-85), caller waits 250–1500 ms, one job at a time and "busy" reported as incomplete (52-67, 93-106), a single `FindAllBuildCache` with conditions so cost follows matches rather than tree size (129-197).
- dagu (Go) does the same shape: locked thread, cache requests, 5 s deadline, a UIA transaction timeout on its action clients (481-489), and it abandons the thread if the app hangs (`elements_windows.go:138-170, 349-420, 520-543`).
- neru (Go): one round trip with `FindAllBuildCache`; a depth-limited walk costs one round trip per element (`automation.go:375-420`). It does not set UIA timeouts.
- Password fields: neru and dagu read `CachedIsPassword` (`automation.go:761`; `elements_windows.go:802`).
- **None of the projects registers UIA event handlers**; change detection is `SetWinEventHook` (neru `foreground_watcher.go`, `ui_change_watcher.go`; Wox `monitor_windows.c:903-940`).
- Windrecorder reads browser URLs through fixed UIA paths for Edge/Firefox (`record_wintitle.py:73-108`): brittle.

### 5.4 Images
Windrecorder PNG then mp4; alma JPEG; WindowsAgent JPEG through WIC. I found no HEIC/AVIF use on Windows in these projects.

### 5.5 Cap's shell
Cap **dropped Tauri** for a native GPU UI in Rust (gpui): "No Tauri, no webview", shipping since 0.6.1 (`apps/desktop-gpui/README.md:1-8, 153-175`) **[doc]**. The reason is not stated where I read. Cap is a capture-heavy UI, so this is a caution, not proof against a webview for Amai.

---

## 6. Go evidence

**I expected to find almost nothing; that was wrong.** Search method: `gh search code --language go`, limit 60 per term, for `RoGetActivationFactory`, `Windows.Graphics.Capture.GraphicsCaptureItem`, `Windows.Media.Ocr.OcrEngine`, `IUIAutomation`, `org.freedesktop.portal.ScreenCast`, `org.a11y.atspi`, `WDA_EXCLUDEFROMCAPTURE`, `IsBorderRequired`, `ext_foreign_toplevel`. Hits: OCR ~50 repos, UIA ~45, portal ~50, `WDA_` ~35, AT-SPI ~25, borderless ~18. Many are tiny, new or vendored copies; counts are lower bounds.

| Project (stars, created) | Touches | Binding | cgo on Windows |
|---|---|---|---|
| **Wox** (27.9k, 2013) | WGC, OCR, UIA | **cgo C++ shims** for WGC (271 lines) and OCR (411), C for UIA dialogs; hand-written vtables for UIA text selection (607) | yes, MinGW |
| **mygo** (8.9k, 2026-09) | WGC, D3D11, WebView2; PipeWire; ScreenCaptureKit | hand-written vtables, WGC 530 lines; `purego` for PipeWire (323) and macOS (554) | no |
| **alma** (5.9k, public repo 2026-12-24, ~15k commits) | OCR, focus | hand-written vtables, OCR 859 lines | no |
| **dagu** (4.9k, 2022) | UIA; AT-SPI | hand-written vtables, ~2,000 lines UIA/COM; Linux 830 | no |
| **neru** (1.05k, 2025-10) | UIA, WinEvent hooks; AT-SPI, portal, PipeWire | hand-written vtables (838); AT-SPI over D-Bus; **PipeWire in cgo C** (470) | no |
| divemakeup (1.5k, 2026-12-17) | DXGI; portal + PipeWire | hand-written; `purego` for PipeWire (795 + 455 SPA). Its "AX" on Windows is Win32 child windows, **not UIA** (`ax_windows.go:195-199`) | no |
| WindowsAgent (1, 2026-07) | WGC + HDR, borderless | go-ole + vtables, 1,667 + 473 lines, **in a separate worker process**; OCR in a **C# DirectML sidecar** | no |
| magpie, glint | OCR | hand-written vtables, 430 (magpie) and 462 lines (glint) | no |
| perfuncted (10) | portal | starts `gst-launch-1.0` | – |
| go-bindings-winrt (1, 2026-07) | whole WinRT surface incl. WGC and OCR | **generated**, 282 packages, delegates and `Await`; Windows CI; "preview"; acceptance tests list no capture or OCR test | no |
| winrt-go (51, 2022) | subset, mainly Bluetooth | generated | no |
| go-winrtapi (12) | broad incl. capture | generated, last commit 2023-10 | no |

What the code shows **[code]**:
1. **Capability is not the problem.** OCR, WGC (display and window), D3D11 readback, UIA with cache requests, WinEvent hooks, AT-SPI and PipeWire all exist in Go; most without cgo.
2. **They avoid the hardest part, COM callbacks.** Frames are polled with `TryGetNextFrame` (mygo `run`; Wox) and async operations by polling `IAsyncInfo` (alma `ocr_windows.go:757-794`; WindowsAgent). No Go application handles `FrameArrived` or UIA events (only the generated bindings expose them); Cap, in Rust, registers `FrameArrived` (`scap-direct3d/src/lib.rs:690`). For Amai's low-rate sampling, polling is acceptable **[inferred]**.
3. **Every project writes the same unsafe layer again**: interface IDs, slot numbers, struct layouts, `//go:uintptrescapes`, `LockOSThread`. The compiler checks none of it. Examples: Wox read an integer property as a string pointer and guards against the crash it causes (`selection_windows.go:283-285`); callback slots are never freed and limited to 2000 (neru `keyboard_hook.go:89`); on ARM64 `syscall` does not pass floating-point arguments, so mygo uses `purego` for those (`internal/windows/com.go`).
4. **Native faults hit the whole process.** Wox needed an assembly SEH trampoline because `GraphicsCapture.dll` can throw MSVC C++ exceptions through the interface, plus pinning the DLL (`window_capture_windows.cpp:84-128, 183-186`). WindowsAgent isolates WGC in a worker as a "crash boundary" **[doc]**. Cap reports an uncatchable failure in the same area in Rust, so **this risk is not specific to Go**.
5. **Maturity is thin.** The long-lived one (Wox) chose C++ shims. The cgo-free ones are mostly weeks to months old. Alma's public CI runs only on macOS/Ubuntu and its Windows OCR tests skip without a language pack (`tests.yml`; `ocr_windows_test.go:155`). mygo, neru and divemakeup do have Windows CI.
6. No official or widely used generated binding exists for Go. Rust has Microsoft's `windows` crate, used by Cap for WGC, OCR and UIA.

Same task, both languages:
| Task | Rust (Cap) | Go |
|---|---|---|
| OCR | **133 lines**, no binding code | 859 (alma), 430 (magpie), 197 + 411 C++ (Wox) |
| UIA read | **402** | 838 (neru), ~2,000 with COM layer and actions (dagu) |
| WGC | 1,159 (more features: WARP, probing) | 530 (mygo), 1,667 (WindowsAgent, with HDR) |

Features differ, so this shows direction, not a ratio.

**Verdict from this evidence alone [inferred]:** Go is feasible and cannot be dismissed as "impossible". It means owning an estimated 1.5–3k lines of unsafe, compiler-unchecked binding code for WGC + OCR + UIA, or a C++ shim (MinGW in the build), or a preview binding. Rust gets those bindings generated and typed. Against that stands sharing code and contracts with the Go Hub, which this study does not weigh.

Also relevant: **mygo** is a cgo-free Go shell using the system webview with a generated TypeScript client, tray and global shortcuts: a Go counterpart to Tauri. Still beta (1.0.0-beta.16) and three months old **[doc]**; too young to depend on, worth tracking.

---

## 7. Lessons for Amai

### Adopt
1. **One Node process with in-process watchers** (awatcher bundle). Add a child process only for a measured reason (crash isolation or memory of WGC/OCR); then use a Windows Job Object.
2. Small internal backend interface with **runtime probing, first that works**, plus a visible "not available here" state.
3. Durable outbox with pre-merge on the client. Exclusions must break merging.
4. Windows focus: `SetWinEventHook` + slow reconcile poll; `PROCESS_QUERY_LIMITED_INFORMATION`; resolve `ApplicationFrameHost` children with a retry; treat hwnd 0 as secure desktop. Implement lock detection properly (session notifications), which ActivityWatch never did.
5. Capture **per permitted window** with WGC; probe properties; read back `IsBorderRequired`; rebuild on size change and device loss; do not read "no frame" as failure.
6. OCR: choose language deliberately, join CJK, tile rather than shrink, report missing packs.
7. UIA: dedicated thread, UIA timeouts, bounded wait, cached conditional queries, skip password fields.
8. Webview: **create on demand and destroy on close**; keep tray and capture independent of it.
9. Local UI channel: authenticated from day one, Host check, no fixed port, no token in argv or logs. Prefer the shell's own IPC or a named pipe where possible.
10. Sign Windows binaries from the first release.

### Avoid
1. A process per watcher: ActivityWatch still pays for it in orphans, lost data and ~2.3k lines of supervision.
2. Rules split across languages or processes (the macOS `privacy_filter` case). Redaction and exclusion belong in one shared core.
3. PowerShell/CLI per sample; WMI polling.
4. Treating `WDA_EXCLUDEFROMCAPTURE` as general exclusion.
5. A hidden webview kept alive.
6. Promising Linux parity: GNOME needs an extension for window titles; pixels need portal consent; tray is not guaranteed.

### Still open (needs a Windows machine)
- `Windows.Media.Ocr` accuracy for Chinese, Japanese and mixed text against Apple Vision. No project measured Japanese.
- Memory of WGC/OCR over days in one process.
- Borderless access for an unpackaged app; per-window WGC for minimised, occluded and protected windows.
- UIA cost on Chrome, Edge, Electron and Office trees.
- WebView2 memory, hidden versus destroyed.

### Limits of this study
Static reading only. Several Go repos are days or weeks old and their star counts say little about use. Issue reports are user claims. Cap's and WindowsAgent's design statements were not checked at runtime.
