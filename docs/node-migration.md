# 替换 Swift 版：条件、次序与退路

跨平台 Node（[ADR-0029](decisions/0029-cross-platform-node.md)）替换 `src/node/macos` 的步骤。**还没有执行**：替换、发布与换掉日常实例都由用户决定何时开始。
逐项的状态见[对齐清单](node-parity.md)，与 Swift 版不同的地方见它的 §4。

## 1. 替换之前

- [对齐清单](node-parity.md) §2 的每一行是"已验证"、"有意不同"（理由经用户同意）或"不适用"；§3 的数字不差于 Swift 版。
- §5 列的 `main` 上的新提交都已同步。
- 本文 §5 要有人在场的检查做完。
- 有一个能退回去的版本（§4）。

## 2. 次序

macOS 先替换；Windows 上还没有做完的检查（§5）不挡 macOS。

1. **换包时 Hub 一起换。** 新的 Node 用 `rules-3` 封装，规则较旧的 Hub（v0.4.0 与 0.6.0，都是 `rules-2`）一条也不收，全部记录留在设备上等它更新（设备页写明原因，更新后自动补传）。
   同一台机器上 Hub 在应用包里，随 Node 一起换，不会出现这种情况；**Hub 在另一台机器上时先更新那一台**。退路用一份带新 Hub 的 Swift 版（§4）。
2. 在隔离的实例上原地换一次再换回：`scripts/node/verify-takeover.mjs <正在用的 Swift 版> <新版> --back <带新 Hub 的 Swift 版>`。
   2026-12-28 用 0.6.0 正式版（`ccd986f`）、新版与集成分支上的 Swift 版（`6406f2d`）跑过，57 项全过。之后产品代码再有改动，替换之前重跑。
3. 用日常数据库的副本换一次再换回。2026-12-28 经用户同意做过，27 项全过（[E32](../eval/experiments/E32-node-switch-daily-copy/README.md)）：新的 Hub 没有新增迁移，
   与 0.6.0 都是第 9 版，两边都能直接打开同一个库，删掉的没有回来。
4. 换掉日常实例：命令见 [switch-to-host.md §3「升级」](switch-to-host.md)。脚本**先让 Swift 版退出**再换包：它不认识新版的 `app.lock`，两个同时开着会同时采集。
5. 用一段时间没有问题之后，合并 `main`、发布（步骤见 [release.md](release.md)「跨平台 Node 的发布」），最后移除 `src/node/macos`。移除之前先搬走 `src/node/core` 的测试用到的
   `src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store`，以及由 `src/node/macos/Resources/Localizable.xcstrings` 导出的译文的来源。

## 3. 接管什么

同一个应用标识、同一个签名身份，数据在原处接着用，不用重新引导、不用重新配对。

| 数据 | 换成新版 | 换回 Swift 版 |
|---|---|---|
| 主数据库与图像 | Hub 照常打开；从 v0.3.x 来时先备份再接管 | 要求换回的那一份 Hub 认得同样新的数据库（§4） |
| 发件箱 | 没有送出的接着送，流标识与序号不变 | 相同；没有送出的 `rules-3` 记录要等认得它的 Hub |
| 换下来的发件箱、远程 Hub 的目录 | 目录名相同，可以恢复 | 相同 |
| 原始缓冲 | 索引与分段都能读，等待识别的接着补 | 相同 |
| 设备密钥（钥匙串 `Amai Host Client`） | 直接可用 | 直接可用 |
| 与 Amai Agent 的连接（偏好 `amai.agent`，远程的令牌在钥匙串 `<应用标识>.agent`），装在本机的 Agent 与它的后台服务 | 直接可用 | 直接可用 |
| 设备操控的开关（偏好 `amai.deviceControl`） | 沿用 | 沿用 |
| 旧的 API Key 与 ChatGPT 凭据 | 交给 Hub，原来的不删 | – |
| `config.json`、偏好 | 原样读出 | 原样读出；上次的设置页停在换版本之前的值 |
| 助手面板的位置 | 沿用 | 沿用 |
| 主窗口与菜单栏图标的位置、上次的设置页 | **不接管**，第一次按缺省的来 | 各记各的 |
| 屏幕录制、辅助功能与登录项 | 签名要求相同，预计继续有效，要在真机上确认（§5） | 同左 |

新版多写三处，Swift 版都不看：`app.lock`、`logs/node.log`（Swift 版写系统日志）、`~/Library/WebKit/<应用标识>`。

## 4. 退路

- 换回去不用转换数据，直接放回 Swift 版的应用。限制只来自包里的 Hub：
  - **数据库的版本**。Hub 拒绝打开比自己新的数据库，文件不动。集成分支、`main` 与 0.6.0（日常实例）都到第 9 版，0.5.0 到第 8 版，**v0.4.0 只到第 6 版**，退回更旧的只能用升级前的备份。
  - **L4 规则的版本**。带 `rules-2` 的 Hub 收不下新版没有送出的记录（留在设备上，再换到新版才送达，满 30 天变成缺口）；它启动时按自己的规则重新判一遍，
    只有 `rules-3` 认得的应用（Windows 的密码管理器）不再是 L4。这些应用缺省不采集，只影响用户自己移出了排除名单的情况。
- 所以回退的目标应当是一个带集成分支这份 Hub 的 Swift 版，两条限制都不存在：`scripts/switch/build-official.sh` 从集成分支打出的就是它
  （Swift 的产品源码与 0.6.0 只差 L4 规则的版本）。

## 5. 要有人在场的检查

以下各项要解锁的屏幕、系统授权、第二块屏幕或者人来听来看，自动的检查做不了。合成的内容就够，不要用真实的内容。

### macOS

**自动的一组**在 2026-12-28 跑过，约三分钟，替代了原来大部分的手工检查。要重跑时，在系统设置里给终端「屏幕录制」与「辅助功能」，解锁屏幕，离开鼠标与键盘：

```sh
scripts/node/check-desktop-macos.sh --wait
```

它用自己打开的合成窗口检查真实的截图与排除（S2、S10、S11、X3）、换应用（T4）、按键与点击（P12）、打开文件与网址（P10）、选区（A3、A9、R7）、Chrome 的无痕窗口（X4）、
快捷键、面板的焦点与全屏（A10–A12、A29）、配对窗口（F13）、选文件夹的对话框（G11）、中文与日文输入法（A16）。经"拷贝"读选区（A4）要剪贴板上是在这台机器上复制的内容，
否则跳过：另一台设备上复制的内容，新版按设计不动它。

剩下的分两组。**试用时顺手看**，不挡开始试用：

| 检查 | 怎样做 | 清单 |
|---|---|---|
| 同一个标识换应用 | 换上之后看设置里的权限：屏幕录制与辅助功能仍是"已授权"，没有再弹出请求 | Z8 |
| 真的按一次快捷键 | 在浏览器与编辑器里选中一段文字，按快捷键，面板上写着那个应用与选中的字数；这时正在记录的画面里没有面板 | A1、S4 |
| 登录、睡眠与显示器 | 打开"登录时启动"后注销再登录；合盖睡眠再唤醒；接上、拔掉第二块屏幕，在上面打开面板 | U4、S1、S3、S7、A13 |
| Safari 的无痕窗口 | 打开一个，在地址栏输入几个字，看时间线里有没有 | X4 |
| 导出 | 在记忆页里导出一次，再按"在访达中显示" | G11 |
| 设备操控 | 允许操作这台设备，请 Agent 截一次屏；锁上屏再试，应当拒绝 | P9 |

**发布给别人之前**要做：

| 检查 | 怎样做 | 清单 |
|---|---|---|
| 权限的引导 | 新的标识从没有授权开始，依次授予，按"重新启动 Amai" | E3、U7 |
| 读屏 | 打开 VoiceOver 走一遍主窗口、设置与助手 | J2 |
| 登录 ChatGPT | 在设置里登录一次并问一个问题（已有的登录随 Hub 沿用，不受替换影响） | F6 |
| Edge、Firefox 的无痕窗口 | 各开一个 | X4 |
| Homebrew | 发布时真的升级一次 | U6 |

### Windows

台式机从 2026-12-27 08:17 起离线，那之后的改动（屏幕截取的超时与换设备、半透明窗口、剪贴板、退出与注销时的收尾、托盘图标、按行增量识别之后的 CPU，以及助手经 Amai Agent 与设备操控的全部代码）只在 Mac 上编译与静态检查过。
**恢复之后先补跑自动的检查**，在解锁的桌面会话里运行；那台机器满载时会死机，构建限制在几个并行、低优先级：

1. `cargo clippy` 与 `cargo test`：`core`、`platform`、`probe`、`mcp`、`app`。
2. `cargo test -p amai-node-platform --test win_screen_desktop --test win_system_desktop --test win_private_browsing -- --ignored --test-threads=1`；`cargo test -p amai-node-probe --test win_secure_input -- --ignored`。
3. `cargo test -p amai-node-platform --lib windows::control`；`cargo test -p amai-node-platform --test win_control_desktop -- --ignored --test-threads 1`（只操作它自己的窗口）。
4. `examples/win_screen_soak --minutes 3.3`（release），看句柄与内存；`amai-node-probe serve --record`（release）记录合成桌面 15 分钟，看 CPU 有没有低于单核 5%。
5. 界面接真 Node：`npm run e2e:node`（助手的几项要一个别的机器上的 `amai-agent`，经 `AMAI_AGENT_AT` 给出）；外壳：`amai-shell-demo --check`。
6. 打 release 安装包，依次 `verify-bundle-windows.mjs`、`measure-instance.mjs`、`verify-instance.mjs --beside`、`verify-pairing.mjs`、`tour-instance.mjs`、`verify-update-windows.mjs`（最后一个要人按两次"更新"）。
   §3 里标"没有量"的数字在这时填上。

然后是要人在场的：

| 检查 | 怎样做 | 清单 |
|---|---|---|
| 锁屏、睡眠、换网络 | 记录进行中锁屏几分钟、合盖或睡眠、断开再连上网络，回来后看有没有空白、有没有自动补传 | B9、O5 |
| 截图与窗口 | 登录的桌面上：`cargo test -p amai-node-platform --test win_screen_desktop -- --ignored --test-threads 1`，其中半透明窗口下面被排除的窗口那一项还没有在真机上跑过 | X3 |
| 第二块屏幕与不同的缩放 | 接上后各开几个窗口，拔掉再接回 | S1、S3、S7、A13 |
| 管理员窗口与 UAC、远程桌面 | 打开一次用户账户控制的提示、连一次远程桌面，看不采集也不报错 | V8、R7 |
| 全屏应用上打开助手 | 全屏的视频与演示 | A11 |
| 设备操控 | 同 macOS；另外确认管理员权限的窗口与用户账户控制的提示上不能点击与输入 | P9、P10、P12 |
| 讲述人 | 走一遍主窗口、设置与助手 | J2 |
| 注销再登录 | 打开"登录时启动"，看有没有自己打开 | U4 |
| 登录 ChatGPT、连接真实的 Claude Code | 各一次 | F6、Z7 |
| 安装包 | 正式的签名证书定下之后，从下载开始装一次，看 SmartScreen 的提示 | U5、U6 |
