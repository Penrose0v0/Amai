# Amai Node

每台设备上的那一半：采集、脱敏、本地缓冲、界面，与 Hub 只经契约（`src/proto`）通信。

| 目录 | 内容 |
|---|---|
| `contract` | 由契约生成的 Rust 类型、客户端与服务接口 |
| `core` | 与平台无关的全部逻辑：采集调度、脱敏与 L4、去重、封装、发件箱、到 Hub 的连接、监管同机的 Hub、给界面的服务。不调用系统 API |
| `platform` | `core` 的接口在 macOS 与 Windows 上的实现：截图、识别、辅助功能、系统事件、密钥、编码 |
| `app` | 外壳（Tauri v2）：窗口、托盘、快捷键、助手面板、登录启动、升级。产出 `Amai` |
| `mcp` | 外部 Agent 以 stdio 启动的只读入口。产出 `amai-mcp` |
| `ui` | 两个平台共用的界面（[README](ui/README.md)） |
| `probe` | 开发与验证工具：没有外壳的完整 Node、合成的采集、评测用的子进程（用法见 `probe/src/main.rs` 的开头）。不分发 |
| `macos` | 现在发布的 Swift 版，新版能完整替代它之后删除（[迁移步骤](../../docs/node-migration.md)） |
| `ios-poc` | iOS 屏幕感知原型，与上面的没有关系 |

架构与各项设计的理由：[docs/node-architecture.md](../../docs/node-architecture.md)；与 Swift 版逐项对照的进度：[docs/node-parity.md](../../docs/node-parity.md)。

## 准备

- Rust 1.90 以上，Node.js 22 或 24，Go（构建 Hub）。不需要 protoc 或 buf，除非要改契约。
- macOS：Apple Silicon，Xcode 命令行工具。
- Windows：x64，Visual Studio 的「使用 C++ 的桌面开发」（MSVC 与 Windows SDK）。没有 Go 时可以在别的机器上编好 Hub（`scripts/node/bundle-windows.mjs` 的开头）。

以下命令都在仓库根目录运行。

## 开发

**只改界面**：`cd src/node/ui && npm ci && npm run dev`，在浏览器里用模拟数据。

**整个 Node，屏幕是合成的**：四个应用轮流出现在一个不存在的桌面上，其余都是正式代码。不看真正的屏幕，不需要授权，也不碰已经安装的 Amai，多数改动用它就能看到效果：

```sh
(cd src/hub && go build -o ../../.build/amai-hub ./cmd/amai-hub)      # Windows 上是 amai-hub.exe
cargo run --manifest-path src/node/Cargo.toml -p amai-node-probe -- \
  serve --dir <空目录> --hub-bin "$PWD/.build/amai-hub" --record --origin http://localhost:5173
```

它输出一行 `{"address", "token", "url"}`。界面用开发服务打开：`http://localhost:5173/index.html?node=<address>#token=<token>`。

**真正的应用**：界面编在程序里，先构建它。

```sh
(cd src/node/ui && npm ci && npm run build)
AMAI_INSTANCE=test-mine AMAI_HUB_BIN="$PWD/.build/amai-hub" cargo run --manifest-path src/node/Cargo.toml -p amai-node-app
```

- `AMAI_INSTANCE=test-<名字>` 是隔离的实例，数据、偏好与凭据都是自己的。不写时是开发实例，在 macOS 上与 Swift 版的 Amai Dev 共用数据。正式的数据只有正式的包会用。
- 它和正式的应用一样会请求权限、记录你的屏幕，直到选择暂停。
- 日志在数据目录的 `logs/node.log`。`AMAI_LOG=warn,amai_node_core=debug` 让它写得更细（写法同 `RUST_LOG`）。只调我们自己的几个包：
  窗口与网页视图的库会把标题与地址写进日志。我们写的日志里不能有内容，标题、文字、地址都不行。

## 测试

| 命令 | 内容 |
|---|---|
| `scripts/test.sh rust [cargo test 的参数]` | 契约是否过期、clippy、测试（含连真实 Hub 的）。编译过之后约 2 分钟 |
| `scripts/test.sh ui` | 类型检查、lint、组件测试、译文是否过期。约半分钟 |
| `npm run e2e`、`npm run e2e:node` | 浏览器里的界面；界面、Node 与 Hub 合在一起（[ui/README.md](ui/README.md)）。各约 3 分钟 |
| `cargo test -p amai-node-platform --test <名字> -- --ignored --test-threads=1` | 真机：截图、识别、控件树、系统事件。要解锁的桌面（Windows 上要在桌面会话里运行，SSH 里不算数），会打开几个合成内容的窗口 |
| `cargo run -p amai-node-app --features demo --bin amai-shell-demo -- --check` | 真机：窗口、托盘、面板、快捷键、菜单、退出，用假的 Node。同样要桌面 |

平台的代码要在那个平台上编译才检查得到：改了 `platform` 或 `app` 之后，两个平台都要跑一遍 clippy。

## 打包与检查

发布之前逐个运行，每个脚本的开头写着用法与检查的内容。会启动应用的几个只接受测试的变体（`AMAI_VARIANT=test-<名字>`）：程序与要发布的相同，
数据、偏好与凭据是自己的，内容都是合成的，全程不记录屏幕。

| | macOS | Windows |
|---|---|---|
| 打包（`AMAI_VARIANT`：`dev`、`official`、`test-<名字>`） | `scripts/node/bundle-macos.sh [debug\|release]` | `node scripts\node\bundle-windows.mjs [debug\|release]` |
| 包里的内容、签名、安装与卸载 | `scripts/node/verify-bundle-macos.sh` | `scripts/node/verify-bundle-windows.mjs` |
| 第一次打开、各个窗口、重新打开、退出 | `scripts/node/verify-instance.mjs` | 同左 |
| 两份应用真的配对：确认的窗口、换 Hub、换回来、移除 | `scripts/node/verify-pairing.mjs` | 同左 |
| 每一页的样子，三种语言，给人看 | `scripts/node/tour-instance.mjs` | 同左 |
| 大小、启动时间、内存与 CPU | `scripts/node/measure-instance.mjs` | 同左 |
| 升级 | Homebrew 换掉整个应用，没有另外的机制 | `scripts/node/verify-update-windows.mjs`（应用内升级） |
| 原地接手 Swift 版，再换回去 | `scripts/node/verify-takeover.mjs` | – |
| 只有 v0.2 的记忆：不接管、不改动，说明怎样先迁移 | `scripts/node/verify-legacy-data.mjs` | – |

版本号用 `scripts/set-version.sh` 改，发布的步骤见 [docs/release.md](../../docs/release.md)「跨平台 Node 的发布」。

## 由脚本生成、不手改的

| 文件 | 来源 | 重新生成 |
|---|---|---|
| `contract/contract.binpb`、`ui/src/gen` | `src/proto` | `scripts/generate-node-protos.sh` |
| `ui/src/locales/zh-Hans.json` 等 | `macos/Resources/Localizable.xcstrings` | `npm run strings`（在 `ui` 里） |
| `app/strings/{en,ja,zh-Hans}.json` | `app/strings/source.json` | `node scripts/node/export-shell-strings.mjs` |
| `app/icons` | `scripts/node/icons.py` | 同左 |
