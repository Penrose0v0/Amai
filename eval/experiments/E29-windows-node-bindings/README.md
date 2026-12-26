# E29：Windows Node 的后端用 Go 还是 Rust

2026-12-26，分支 `research/cross-platform-node`。结论用在[跨平台 Node 技术报告](../../../docs/cross-platform-node-plan.md) §4。全部内容是合成的，没有用真实数据，没有改生产代码。

**两份 Windows 探针都没有在 Windows 上运行过。** 下面的结果只说明"能编译、代码量多少、绑定有什么缺陷"，以及在 macOS 上能测的部分。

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
| 绑定的缺陷 | 没有遇到 | 生成器两处：一处缺 import，编译报错；一处把 8 字节的 `SizeInt32` 按指针传，**编译与 `go vet` 都不报错**，按调用约定读代码判断是错的，后果没有在 Windows 上看过 |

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

## 怎样在 Windows 上运行

需要一台 Windows 10 2004 以上或 Windows 11 的机器，已登录桌面；只读合成窗口的文字，整屏画面只在内存里，不落盘。

```sh
# 在 Mac 上编译（amd64 或 arm64）
cd go && ./generate.sh && GOOS=windows GOARCH=amd64 go build -ldflags '-s -w' -o fixture.exe ./fixture && GOOS=windows GOARCH=amd64 go build -ldflags '-s -w' -o winprobe-go.exe ./winprobe
cd ../rust && cargo build --release --target x86_64-pc-windows-gnullvm   # 需要 llvm-mingw
```

在 Windows 上先运行 `fixture.exe 180`，窗口出现后依次运行两份探针，保存输出。探针会发送一次鼠标右移一像素与一次 F15 按键。`AMAI_KEEP_SIZE_BUG=1 ./generate.sh` 可以保留上面的参数缺陷做对照。

要看的结果：`secret_readable_after` 为 false、`secret_leaked` 为 false、`affinity_magenta_pixels` 为 0、`hung` 在时限内返回、三种语言 OCR 的文字、100 轮前后的内存与句柄。

## 局限

- Windows 上的行为、耗时、内存、识别质量都没有数据。
- 代码量只比较这一个探针，两边都由同一作者先后写成；生产代码的比例会不同。
- Rust 探针用的是 `gnullvm` 目标，正式构建应当用 MSVC 目标，没有试过。
- 嵌入实验只有一个函数，不代表整个共享核心的体积与内存。
