# E29：Windows Node 的后端用 Go 还是 Rust

2026-12-26，分支 `research/cross-platform-node`。结论用在[跨平台 Node 技术报告](../../../docs/cross-platform-node-plan.md) §4。全部内容是合成的，没有用真实数据，没有改生产代码。

同日经用户同意，在用户的 Windows 台式机上、已登录的桌面会话里运行了两轮，见「Windows 真机结果」。

## 做了什么

| 目录 | 内容 |
|---|---|
| `rust/`、`go/winprobe/` | 同一个 Windows 感知探针的两份实现，步骤与 JSON 输出相同：窗口清单、整屏截取、涂黑前后 OCR、三种语言的 OCR、逐窗口截取、UI Automation（含卡死的窗口）、前台与输入事件、100 轮循环后的内存与句柄 |
| `go/fixture/` | 探针读取的合成窗口：Public、盖在上面的 Secret、设了防截屏的 Affinity、不处理消息的 Hung |
| `go/generate.sh` | 用 `winrt-go` 的生成器生成截屏与 OCR 的绑定，并修补两处缺陷（产物不入库） |
| `rust-hub-client/`、`run-hub-client.sh` | 用未改动的 proto 生成 Rust 客户端，对隔离的真实 `amai-hub` 配对、登录、提交、重放 |
| `rules-rs/` | 凭据脱敏与 L4 文字规则的 Rust 移植，逐条对照仓库里的一致性向量 |
| `embed/` | 同一套规则的 Go 与 Rust 实现分别链接进 Swift 进程 |
| `webview/` | WKWebView 打开、隐藏、销毁时各进程的内存；HEIC 能否显示 |

## 结果

环境：M5 Pro、macOS 27、Go 1.27.5、`windows` crate 0.101、`winrt-go` `b298124`、`connectrpc` 0.10。

**绑定**（交叉编译到 Windows x64 与 arm64，都通过）

| | Rust | Go |
|---|---|---|
| 手写代码（总行数） | 615 | 1,010，其中 `unsafe.Pointer` 59 处 |
| 生成并要自己维护的绑定 | 0（微软维护的 crate） | 约 1,800 行 |
| 探针体积 x64 / arm64 | 0.66 / 0.55 MB | 3.15 / 2.92 MB |
| 绑定的缺陷 | 没有遇到 | 生成器两处：一处缺 import，编译报错；一处把 8 字节的 `SizeInt32` 按指针传，**编译与 `go vet` 都不报错**，真机上所有截图都以"参数错误"失败 |

**协议**：Rust 客户端遇到错误的证书指纹拒绝连接；Hello、配对、登录成功；提交 3 条都是 `STORED`、ack=3；重放 3 条都是 `DUPLICATE`；主数据库里查到 3 条。Hub 没有改动。同一客户端也能交叉编译到 Windows（没有运行）。

**规则**：移植后的文件 157 行，20,153 条向量 0 差异（比对文字、次数、L4；**没有比对 `mask`**，Go 的现有测试也不读它）。约 11 KB 文字脱敏一次：Rust 1.4 ms，Go 5.8 ms。

**嵌入 Swift 进程**（3 次，`embed/run.sh`）

| | 不带核心 | Rust | Go |
|---|---|---|---|
| 可执行文件 | 52 KB | 3.0 MB | 1.7 MB |
| 用过之后的 footprint | 1.8 MB | 3.4–3.6 MB | 10.4–13.3 MB |
| 线程数 | 1 | 1 | 12 |
| 极短的一次调用 | – | 约 0.3 µs | 约 0.14 µs |

Go 运行时在进程启动时就开始运行，不等第一次调用。两者都能编译成 iOS 的静态库（没有在设备上运行）。

**网页视图**（合成页面：400 行、40 张图像；一次运行）

| 状态 | 合计 | 组成 |
|---|---|---|
| 没有网页视图 | 8 MB | 宿主 |
| 打开 | 88 MB | 宿主 23、WebContent 44、GPU 18、Networking 4 |
| 只隐藏窗口 8 秒 | 80 MB | 几乎不释放 |
| 销毁 8 秒 | 35 MB | 宿主 22、GPU 14 |

从创建到加载完成 418 ms，再次打开 187 ms。真实页面有 React 与更多图像，会更大。

**HEIC**：Chrome 159 显示失败，WKWebView 能显示；JPEG 两边都能显示。WebView2 与 Chrome 同一内核，但没有直接测。

## Windows 真机结果

环境：Windows 11 Home（10.0.26300）、i9-14900KF、RTX 4090、一块 2560×1440 屏幕、100% 缩放，不是远程桌面。原始输出在 `results-windows/`。

| 项目 | Rust（两轮） | Go（两轮） |
|---|---|---|
| 整屏截取 | 成功；每次新建会话，中位 38 / 51 ms | **两轮都崩溃**，见下 |
| 盖住的 Secret 窗口：涂黑前 / 涂黑后能否读到 | 能 / 不能 | 能 / 不能 |
| 逐窗口截取 | 中位 67 / 83 ms，没有混进 Secret | 中位 85 / 84 ms，没有混进 Secret |
| 防截屏窗口（Affinity） | 没有出现在画面里 | 没有数据（所在步骤崩溃） |
| 去掉截屏边框 | 接口接受 | 没有数据（所在步骤崩溃） |
| UIA 读 Public（8 个节点） | 371–376 ms，文字完全正确 | 380–381 ms，相同 |
| UIA 读卡死的窗口（时限 250 ms） | 252–255 ms 返回错误 | 261–265 ms 返回错误 |
| 前台切换、键盘与鼠标计数 | 都收到 | 都收到 |
| 100 轮截屏加识别：句柄 | 429 → 739，423 → 737 | 485 → 798，640 → 964 |
| 100 轮截屏加识别：私有内存 | 97.6 → 97.8 MB，112 → 137 MB | 145 → 133 MB，182 → 193 MB |

**Go 的崩溃**：我手写的调用函数漏了 `//go:uintptrescapes`。参数里的地址指向 Go 的栈，调用途中栈被搬动，系统就写进了旧地址。两轮崩在同一步骤，报错不同（`unsafe.Slice: len out of range`、空指针），编译与 `go vet` 都不报。这是我的错误，不是 Go 做不到；已经修正，**修正版没有在 Windows 上运行过**。所以上表 Go 的数字只供参考，不用来比较性能。Rust 没有这一类错误，因为它的栈不会搬动。

**识别质量**（同一张 626×373 的窗口图，两种语言实现、各轮的文字完全相同）

| 引擎 | 耗时 | 英文 | 中文行 | 日文行 | 金额 `1,250.75` |
|---|---|---|---|---|---|
| en-US | 10–17 ms | 全对 | 没有输出 | 没有输出 | 对 |
| zh-Hans-CN | 64–90 ms | `Invoice` 错成 `lnvoice` 等 | 全对，字间带空格 | 基本不可用 | 变成全角标点 |
| ja | 58–69 ms | 多处错 | 13 个字错 4 个 | 只错一个字，字间带空格 | **小数点丢失，变成 `25075`** |

一种引擎不能应付混排的画面；要按行选引擎，并优先用 UIA 的文字。

**没有达标或说不清的**

- **句柄每轮增加约 3 个**，两种实现一样，所以与语言无关。探针每轮都新建 D3D 设备与会话，是接口的泄漏、延迟释放还是用法问题，当时没有查清。**后来解决**（2026-12-27）：正式的实现只建一次 D3D 设备并一直复用，1,735 轮截屏加识别之后句柄与内存都不增长。
- UIA 读 8 个节点用了约 0.38 秒，偏慢。**后来查明**（2026-12-27）：是合成窗口自己的消息循环 `PeekMessage + Sleep(5 ms)` 造成的，每一次跨进程询问都要等它醒来；换成 `GetMessage` 后是 6.5–8 ms。真实应用的数字见 [node-architecture.md](../../../docs/node-architecture.md) §3.6。
- 机器上的 ReasonLabs（RAV）在启动时挂起了 PowerShell，用户放行后才继续。被拦的是"计划任务用绕过执行策略的方式运行脚本"，探针程序本身没有被拦，不能据此推断正式产品会不会被拦。

## 怎样在 Windows 上运行

需要一台 Windows 10 2004 以上或 Windows 11 的机器，已登录桌面；只读合成窗口的文字，整屏画面只在内存里，不落盘。

```sh
# 在 Mac 上编译（amd64 或 arm64）
cd go && ./generate.sh && GOOS=windows GOARCH=amd64 go build -ldflags '-s -w' -o fixture.exe ./fixture && GOOS=windows GOARCH=amd64 go build -ldflags '-s -w' -o winprobe-go.exe ./winprobe
cd ../rust && cargo build --release --target x86_64-pc-windows-gnullvm   # 需要 llvm-mingw
```

把 `fixture.exe`、`winprobe-rs.exe`、`winprobe-go.exe`、`winprobe-go-sizebug.exe` 与 `run-windows.ps1`、`run.cmd` 放在同一个文件夹，在登录的桌面上双击 `run.cmd`，约 3 分钟。经 SSH 直接运行会被脚本拒绝：后台会话截不到桌面。探针会发送一次鼠标右移一像素与一次 F15 按键。`AMAI_KEEP_SIZE_BUG=1 ./generate.sh` 可以保留上面的参数缺陷，编出 `winprobe-go-sizebug.exe`。

要看的结果：`secret_readable_after` 为 false、`secret_leaked` 为 false、`affinity_magenta_pixels` 为 0、`hung` 在时限内返回、三种语言 OCR 的文字、100 轮前后的内存与句柄。

## 局限

- Windows 上只有一台高配机器、一块屏幕、100% 缩放、两轮；没有测真实应用、多屏、混合缩放、锁屏与长时间运行。
- 识别质量只有 5 行合成文字，不是错误率。
- 代码量只比较这一个探针，两边都由同一作者先后写成；生产代码的比例会不同。
- Rust 探针用的是 `gnullvm` 目标，正式构建应当用 MSVC 目标，没有试过。
- 嵌入实验只有一个函数，不代表整个共享核心的体积与内存。
