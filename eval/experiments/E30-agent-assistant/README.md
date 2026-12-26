# E30 · 助手由 Amai Agent 驱动（隔离的端到端验收）

日期：2026-12-27。分支 `feat/agent-assistant`，与 amai-agent 的分支 `feat/app-integration` 一起。决定见 [ADR-0030](../../../docs/decisions/0030-assistant-runs-on-amai-agent.md)、[ADR-0031](../../../docs/decisions/0031-device-control.md)。

## 问题

助手的对话与执行换成 Amai Agent 之后，真实的 App 包、Hub 与 Agent 连在一起是否按设计工作：安装、对话、批准、两套记忆、设备操控，
以及崩溃、离线、停用、移除和被远程撤销。不评价回答的质量：执行层是模拟的，不调用模型。

## 做法

一台 Apple Silicon 的 MacBook（macOS 27）。三条流程同时进行，各用一个 App 的副本，换成隔离的标识符 `com.amai.app.verify.e30-…`：
自己的偏好、替身主目录、自己的 Hub 与 Agent，不碰日常实例。

| 流程 | Agent 在哪里 | 看什么 |
|---|---|---|
| conversation | 由 App 装在这台 Mac 上，launchd 运行 | 对话、历史、中断、批准、两套记忆 |
| control | 同上 | 设备操控、Agent 崩溃、App 重新启动、停用、移除 |
| remote | 另一个数据目录里的进程，只经 TLS 与配对访问 | 配对、远程对话、离线与恢复、被撤销 |

按钮由包里的 `VerifyControl` 来按（只在 `com.amai.app.verify…` 的包里生效），调用的是界面按钮调用的同一批方法。
App、Hub、`amai-agent`、ACPX、launchd 服务、钥匙串、TLS、`amai-mcp`、设备命令的执行都是真的；屏幕内容是合成的，执行层是 amai-agent 的模拟 Agent
（按提问里的固定写法调用工具、请求批准）。

```bash
# amai-agent 里先跑过一次 make e2e（执行层用它装好的 ACPX）
export AMAI_AGENT_SOURCE=<amai-agent 的检出>
AMAI_VARIANT=official AMAI_APP_DIR=.build/preview/Amai.app AMAI_SWIFT_FLAGS="--build-system native" ./scripts/bundle.sh
python3 eval/experiments/E30-agent-assistant/run.py --app .build/preview/Amai.app [--flow control] [--shots <目录>] [--out results.json]
```

约 1 分钟。结束时退出 App，停掉并注销 Agent 的后台服务，删掉这次的数据、偏好与钥匙串条目。
`--shots` 另外画出面板、设置、引导与配对窗口（设置类的画中英日三种语言）；锁着屏幕时也能画，但没有毛玻璃效果。

## 结果

56/56，见 [results.json](results.json)。

| 场景 | 结果 |
|---|---|
| 没有启用 Agent | App 照常记录与检索，面板说明怎样启用 |
| 安装 | 一次点击后由 launchd 运行，App 自动连上，约 1 秒（执行层事先装好；第一次使用还要下载它） |
| 对话 | 流式回答；接着问是同一段对话；历史里切换与恢复；实时上下文随问题交出；中断 |
| 批准 | 面板自己出现，说明在哪台机器上做什么；拒绝就不执行；"允许一次"下次再问；"本次对话都允许"只管一模一样的命令 |
| 记忆 | 授权后读到 Amai 的个人记录，写进、找回 Agent 自己的记忆；收回授权马上读不到 |
| 设备操控 | 没有打开、没有授权都直接拒绝；"先问我"显示设备与命令全文，命令没有长期选项；允许一次后结果回到对话；关掉总开关马上失效 |
| 恢复 | Agent 被杀掉后 1 秒内恢复；另一台机器上的重新上线后约 2 秒恢复；中断的一轮说明了结果；App 退出时 Agent 继续运行 |
| 停用与移除 | 停用后服务停下，记录与检索照常；移除时两种授权都收回，它的数据留在原处；被远程撤销后说明需要重新配对 |

## 验收中发现并修复的

- 要批准的内容出现时面板从 580 撑到 1146 点高：托管视图把内容的最小高度变成了窗口大小。
- 批准卡片里放不下的内容被直接截掉，没有办法看全。现在可以滚动，并且说明还有。
- 打开历史里的长对话时停在开头：首次出现时那次带动画的滚动取消了"从末尾开始"。
- 设置里的版本号多一个 v。
- 隔离实例的 `amai-mcp` 会去看真实的主目录（那里没有令牌，所以只是连不上，没有读到什么）。只影响验证用的包。

## 没有验证的

- 真实的模型：什么时候该检索、会不会自己去看屏幕，由真机验收检查。
- 真实的屏幕截图、点击与键盘输入：隔离的包没有屏幕录制与辅助功能授权。权限不足时的说明在设置截图里看过。
- 两台真实的机器：这里"另一台机器"是同一台上的另一个进程。
