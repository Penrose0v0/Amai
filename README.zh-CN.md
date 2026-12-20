<div align="center">

<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/amai-wordmark-dark.svg">
    <img src="docs/assets/amai-wordmark.svg" alt="Amai" width="240">
  </picture>
</h1>

**Ambient Personal AI**

每次用 AI，都要先把自己的情况再解释一遍。<br>
Amai 在后台持续理解你的日常活动，积累属于你的个人上下文，<br>
供内置助手和你常用的其他 AI Agent 使用。本地优先，开源，隐私由你掌控。

[![Release](https://img.shields.io/github/v/release/Penrose0v0/Amai?label=release&color=2f6feb)](https://github.com/Penrose0v0/Amai/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](#系统要求)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555)](#系统要求)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](src/node/macos/Package.swift)
[![MCP](https://img.shields.io/badge/MCP-read--only-6e40c9)](docs/mcp.md)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

[English](README.md) · **简体中文** · [日本語](README.ja.md)

https://github.com/user-attachments/assets/42379ed5-3f69-4cca-ab0e-18166f47e6ea

<sub>视频和截图使用 <a href="eval/samples/">eval/samples/</a> 中的合成示例数据，并非真实用户的活动。</sub>

</div>

---

## 快速开始

```bash
brew install --cask Penrose0v0/tap/amai
```

也可以从 [GitHub Releases](https://github.com/Penrose0v0/Amai/releases/latest) 下载 zip。需要 Apple Silicon Mac 和 macOS 15 或更新版本，详见[安装](#安装)。

## 为什么是 Amai

大多数 AI 助手只知道你输入给它的内容。每开一个新对话、每换一个工具，都要把同一段话再说一遍：你在做什么，上周定了什么，现在屏幕上是什么。

Amai 是一个 Ambient Personal AI，替你积累这些上下文。它跟上你在做的事，整理成活动记录和长期记忆，并在你需要的地方用上这些记忆：它自己的助手里，以及你已经在用的 Agent 里。

| | |
|---|---|
| 🌙 **环境式** | 不用写日记，也不用回答提问。Amai 记下屏幕上的内容，自己写活动记录。 |
| 🧠 **持续的上下文** | 每天的活动沉淀为长期记忆：你的项目、决策、习惯、目标，以及与你共事的人。上下文可以一天天延续下去。 |
| 💬 **内置助手** | 按一个快捷键打开对话。它已经知道你屏幕上是什么，能根据你的记忆回答，并给出来源。 |
| 🤖 **面向 Agent** | 只读的 MCP Server 让 Claude Desktop、Claude Code 等 Agent 在你给每个客户端的授权范围内检索记忆。 |
| 🔒 **本地优先** | Amai 记录的一切都保存在这台 Mac 的数据库里。用哪个模型把它整理成记忆由你选择：在你自己的 Mac 上运行的模型，或者在你确认发送范围之后使用的云端服务。 |
| 📝 **可读、可导出** | 在 App 里查看、修改和删除记忆。`~/.amai/memory` 里有一份每 10 分钟更新的 Markdown 副本，也可以随时导出 Markdown 或 JSON。 |
| 🔍 **可追溯** | 每条记忆都能追溯到它所依据的活动和屏幕记录。 |

## 功能

以下是当前发布版本 **v0.3.0** 的功能。正在开发的下一个版本删除了内置的本地模型：模型经订阅、API Key 或你自己运行的模型服务接入。与 v0.3.0 不同的地方会单独说明。

主窗口有三个页面，对应 Amai 保存的三层信息：**活动**（你做了什么）、**记忆**（Amai 从中了解到了什么）、**屏幕记录**（Amai 实际看到了什么）。

### 活动

大约每 20 分钟，记忆模型把新的屏幕记录整理成活动，每条有时间范围、标题、摘要、用到的应用和一张当时的截图。「活动」页一天一页；点开一条活动可以看到它的证据，也可以编辑或删除。离开电脑和暂停记录的时段只显示很轻的一行。

<p align="center"><img src="docs/assets/screenshots/activity.png" alt="Amai 截图：一天的活动" width="860"></p>

<table>
  <tr>
    <td width="50%"><img src="docs/assets/screenshots/activity-evidence.png" alt="Amai 截图：一条活动和它的证据"></td>
    <td width="50%"><img src="docs/assets/screenshots/activity-search.png" alt="Amai 截图：搜索活动"></td>
  </tr>
  <tr>
    <td align="center"><sub>一条活动和它的证据</sub></td>
    <td align="center"><sub>搜索</sub></td>
  </tr>
</table>

### 长期记忆

每天结束后，Amai 更新六个分类的长期记忆：**综合**、**工作**、**社交**、**目标**、**健康**、**财务**。

- 每条记忆都必须有证据。点开一条记忆可以看到它的由来，并跳到背后的活动或屏幕记录。
- 你可以新建、编辑、确认、撤下、删除记忆，也可以调整每一条的隐私等级。你写的、改过的或确认过的记忆受保护：Amai 不会改写或移除它们。
- 一条记忆之前的版本作为历史保留。
- 社交记忆按人物组织。Amai 不会自行合并两个人；它可以提出合并建议，由你决定，合并可以撤销。
- 每 10 分钟向 `~/.amai/memory` 写一份 Markdown 副本。它是导出：直接改这些文件不会改变记忆，你改过的文件也不会被覆盖。

<table>
  <tr>
    <td width="50%"><img src="docs/assets/screenshots/memory-work.png" alt="Amai 截图：按项目分组的工作记忆"></td>
    <td width="50%"><img src="docs/assets/screenshots/memory-evidence.png" alt="Amai 截图：一条记忆的由来"></td>
  </tr>
  <tr>
    <td align="center"><sub>工作记忆，按项目分组</sub></td>
    <td align="center"><sub>每条记忆都能追溯到它的由来</sub></td>
  </tr>
</table>

### 屏幕记录

Amai 把看到的内容保存成可以检索的记录：每个窗口的应用名、窗口标题和窗口里的文字，外加一张涂掉敏感内容的截图。可以按时间和应用浏览、搜索文字、删除任意时间段。删除一个时间段时，没有其他证据的活动和记忆会一并删除；确认之前会先列出将被删除的内容。

<p align="center"><img src="docs/assets/screenshots/screen-history.png" alt="Amai 截图：屏幕记录" width="860"></p>

屏幕记录不依赖任何模型。没有设置记忆模型、或者模型出错时，记录和检索照常工作。

### 内置助手

在任意应用里按 **⌘⇧Space** 打开对话面板。快捷键可以在设置中更换。

- **知道你正在看什么**：每个问题都带上当前的应用、窗口标题、选中的文字和屏幕上的文字。输入框旁的开关可以再附上一张截图。
- **根据你的记忆回答**：Amai 在调用模型之前就把相关的活动和记忆检索好，所以较小的模型也能回答"我上周二在做什么"。回答下方列出用到的记忆，点击来源可以在主窗口中打开。
- **语义检索可选**：配置好向量模型后，问法与记录的措辞不同、甚至语言不同，也能找到。没有配置或暂时不可用时退回关键词检索。v0.3.0 用的是在设置中下载的小型本地模型（Qwen3-Embedding-0.6B，约 330 MB）；下一个版本起改为任何提供 OpenAI 兼容 `/embeddings` 接口的服务，例如本机的 Ollama、llama.cpp、LM Studio，或 OpenAI。引导中可以跳过；换了模型会自动重建索引；外部 Agent 的 `search_memory` 也使用同一套检索。
- **跨应用处理选中的文字**：在任意应用里选中文字再打开面板，翻译、润色、解释、概括会作为建议出现，一键发送；也可以带着这段文字自己提问。回答可以复制，也可以重新生成。
- **提前做好准备**：面板一打开，Amai 就开始读屏幕、准备记忆检索，把你打字的时间用起来。v0.3.0 还会预热本地模型：在 M5 Pro 上用 Gemma 4 E4B 实测，提交后约 0.2 秒出现第一个字；不做这些准备时约 2 秒。
- **模型由你选择**：没有默认值。可以用你自己的 API Key 或模型服务（Anthropic，或任何 OpenAI 兼容接口）、ChatGPT 订阅或 Claude 订阅；v0.3.0 还可以用内置的本地模型。选定之前助手不可用。助手能读哪些记忆分区也由你决定，健康和财务默认不开放。
- **只读**：助手不修改你的记忆，也不替你操作其他应用。对话记录保存在本机，可以在设置中删除。

### 模型

采集屏幕、读出屏幕上的文字不需要任何模型。模型用在两处，各自单独选择。

**记忆模型**把屏幕记录整理成活动和长期记忆，并给内容划分隐私等级。Amai 不预选任何来源。下一个版本起有三种：

- **API Key 或模型服务**：你自己的 Anthropic 或 OpenAI API Key，或任何 OpenAI 兼容接口，包括你自己运行的模型服务，例如 Ollama、llama.cpp、LM Studio。自定义地址可以不填 API Key。
- **ChatGPT 订阅**：通过官方的 *Sign in with ChatGPT*。
- **Claude 订阅**：通过本机已登录的 Claude Code。

模型服务的地址是 `localhost` 或其他回环地址时算作在这台 Mac 上：没有内容离开你的电脑，也不需要确认。其他地址（包括局域网里的）与云端服务同样对待。使用云端来源时，记忆模型会直接读取你的屏幕记录，所以在第一次调用之前，Amai 会说明将要发送的内容并请你确认（见[隐私](#隐私)）。也可以选**稍后设置**：这时 Amai 只保存屏幕记录，不生成记忆，直到你在设置里选好模型。

验证范围：截至 v0.3.0，记忆生成在真实数据上长期运行过的只有 Claude 订阅（Claude Code，Sonnet）。本地模型和 ChatGPT 订阅在合成测试数据上运行过。API Key 这条路径（模型服务也经过它）还没有在真实服务上测试过记忆生成。

**v0.3.0 的本地模型**：v0.3.0 还有第四种来源：用 [MLX](https://github.com/ml-explore/mlx-swift) 在这台 Mac 上运行的 Gemma 模型，在设置中下载。下一个版本删除了这套内置推理；想让一切留在这台 Mac 上，可以自己运行模型服务，把它选为模型服务。用过本地模型的话，升级之后记忆模型和助手都处于未选择状态，直到你选好来源；这期间屏幕记录照常保存。

| 模型 | 下载 | 内存 |
|---|---|---|
| Gemma 4 E2B | 约 2 GB | 约 3 GB |
| Gemma 4 E4B | 约 5 GB | 约 8 GB |
| Gemma 3 12B | 约 8 GB | 约 10 GB |
| Gemma 4 26B | 约 16 GB | 约 18 GB |

<p align="center"><img src="docs/assets/screenshots/memory-model.png" alt="Amai 截图：选择记忆模型" width="520"></p>

**助手的模型**从同样的来源里单独选择。在 v0.3.0 中，如果它和记忆模型是同一个本地模型，两者在内存中共用一份；助手的本地模型在 Amai 运行期间一直保持加载，这样面板一打开就能响应，所以它占用的内存要按常驻来算。

### 其他

- **首次使用引导**：设置语言，说明会记录什么、数据去哪里，申请权限（屏幕录制必需，辅助功能可选），选择记忆模型，设置助手（可以跳过）。完成引导之前不会记录任何内容。
- **从 0.2.x 应用内升级**（v0.3.x）：升级后第一次启动时，先备份并把已有的记忆迁入数据库，之后才启动其他流程（见[从 0.2.x 升级](#从-02x-升级)）。下一个版本起需要先升级到 0.3.x。
- **菜单栏应用**：随时暂停或继续记录，图标始终显示当前状态；有新版本时图标变蓝。通过 Homebrew 安装时，点菜单中的**更新到 vX** 即可升级并自动重新打开。
- **所有显示器**都会采集。
- **三种界面语言**（简体中文、English、日本語），与记忆的书写语言分开设置。

## 工作原理

```mermaid
flowchart LR
    A["感知<br/>窗口级采集<br/>文字识别 · 辅助功能文字"] --> B["Bridge<br/>凭据脱敏<br/>去重"]
    B --> C[("主数据库<br/>屏幕记录<br/>活动 · 记忆")]
    G["记忆生成<br/>你选的记忆模型"] <--> C
    C --> H["Markdown 导出<br/>每 10 分钟"]
    C --> D["内置助手<br/>记忆检索<br/>+ 当前屏幕"]
    C --> E["外部 Agent<br/>只读 MCP<br/>按客户端授权"]
    C --> F["你<br/>活动 · 记忆<br/>屏幕记录"]
    A -. "实时读取屏幕" .-> D
```

1. **感知**：有事发生时截图（点击、输入停顿、滚动停止、切换应用），没有事件时每 10 秒一次（使用电池时间隔更长）。对每个可见的窗口，用 Apple Vision 识别文字；授予辅助功能权限后还会直接读取窗口里的文字。没有变化的窗口不重复读取。这一步不经过任何模型。
2. **Bridge**：涂掉凭据，标出绝不能发给云端模型的内容，去掉重复，然后写入主数据库。截图要先涂掉敏感区域才会保存。这是数据入库的唯一路径，有没有记忆模型都照常工作。
3. **主数据库**（SQLite，在你的 Mac 上）：保存屏幕记录、活动、长期记忆、人物、它们之间的关联，以及每一份内容的隐私等级。每次读取都要说明是谁在读：你本人、Amai 自己的模型，还是有授权的外部 Agent。
4. **记忆生成**：你选的记忆模型作为 Agent 运行，只能使用一组固定的工具。大约每 20 分钟写一次活动；每天结束后更新长期记忆。每次写入都先经过代码校验（必须有证据、不含凭据、不改写你编辑过的内容）才会保存。
5. **Markdown 导出**：每 10 分钟把记忆和活动写到 `~/.amai/memory`。
6. **内置助手**：按固定的一趟流程回答：读取当前屏幕，检索记忆（问题提到某一天时取当天的活动，再加上关键词检索和可选的语义检索），然后调用模型一次。它只读。
7. **外部 Agent**：通过只读的 MCP Server 读取，范围限于你给每个客户端的授权。

下一个版本起，主数据库以及在它上面工作的部分（记忆生成、助手的检索、MCP Server、Markdown 导出）运行在一个单独的后台进程里，即 **Amai Hub**（`amai-hub`，随 App 打包并由 App 启动）。App 本身是一个 **Node**：采集屏幕、涂掉凭据、标出绝不能发给云端模型的内容，再把结果交给 Hub。在 App 里，Hub 运行在同一台 Mac 上。

更多细节：[架构](docs/architecture.md) · [记忆系统](docs/memory.md)。

## 隐私

Amai 能看到你的屏幕，因此隐私是设计的一部分，而不是事后加上的一个开关。

- **保存什么、保存多久**：屏幕文字保存在这台 Mac 上，直到你删除（可以在「设置 → 隐私」里设保留期限）。截图默认保留 30 天，保存之前先涂掉敏感内容。未脱敏的原始屏幕缓冲只是临时的：最多 72 小时或 2 GB，先到者为准。
- **敏感时刻自动跳过**：在密码框中输入时不采集。密码管理器（1Password、Bitwarden、KeePassXC、钥匙串访问）、你排除的其他应用，以及浏览器的无痕窗口会被涂黑。无法确认排除规则已生效时，直接丢弃这一帧。
- **从不记录按键内容**：只记录"有操作"这件事、应用切换和空闲时长。
- **凭据脱敏**：屏幕文字保存前先涂掉凭据。日志只记录计数和耗时，不记录屏幕内容。
- **记忆模型在这台 Mac 上运行时，没有内容离开这台 Mac。** v0.3.0 指内置的本地模型；下一个版本起指地址为 `localhost` 或其他回环地址的模型服务。
- **记忆模型用云端模型时，屏幕文字会发送给你选的服务**：下一个版本起，这也包括地址不在本机的模型服务，即使它在局域网里。为了生成记忆，模型会检索并读取你的屏幕记录——屏幕上的文字、窗口标题和应用名，以及已有的活动和记忆，都可能发送给该服务。不会发送：密码、密钥、令牌等凭据，以及密码管理器里的内容。截图只有在「设置 → 隐私」里允许把图像发给云端模型时才会发送，默认关闭。每个模型确认一次，换了模型要重新确认。云端调用失败时，Amai 不会改用其他模型。
- **隐私等级**：绝不能发给云端模型的内容（凭据、密码管理器）在保存之前由本地规则检测。其余内容各有一个等级，决定它最多能对外部 Agent 开放到什么程度；还没有分类的内容完全不对外部 Agent 开放。任何等级你都可以调整。
- **云端助手只发送对话需要的内容**：如果你为助手选了云端模型，Amai 会列出将要发送的内容并请你确认一次：你的提问与对话、选中的文字、当前应用的名称与屏幕文字、你附上截图时的那张截图，以及从你允许的分区里检索到的记忆。只在你使用助手时发送。模型在这台 Mac 上运行时，这些内容都不离开你的电脑。
- **不在这台 Mac 上的向量服务**（下一个版本）会收到它要计算向量的记忆、活动记录与提问，不会收到凭据和受保护（L4）的内容；你确认之后才会调用。
- **助手只在你打开它时读取屏幕**：它遵守与后台采集相同的排除规则，密码框或被排除的应用在前台时拒绝读取。Amai 不监听键盘，也不监视你的选区。
- **Amai 自己发起的联网**：除了你选的模型服务，Amai 只每 6 小时到 GitHub 检查一次新版本（不发送任何个人数据）。v0.3.0 还会连接 Hugging Face 下载本地模型。
- **一切可查看、可删除**：在「屏幕记录」里查看记录下来的内容，删除任意时间段，编辑或删除任何一条记忆，在设置中删除助手的对话记录，也可以在菜单栏随时暂停。

## 接入 AI Agent（MCP）

App 内附带只读 MCP Server `amai-mcp`，**默认关闭**。打开之后，每个客户端在你授权之前仍然读不到任何内容。

| 工具 | 返回内容 |
|---|---|
| `search_memory` | 匹配的记忆和活动，含分区、日期和来源日期 |
| `get_timeline` | 某一天的活动和笔记（`today`、`yesterday` 或具体日期） |
| `get_memory` | 某个记忆分区，可只取一个小节或项目 |
| `get_evidence` | 一条记忆或活动的依据 |
| `search_observations`、`get_observation` | 屏幕上出现过的文字 |

**1. 打开总开关**：编辑 `~/Library/Application Support/Amai/config.json`：

```json
"mcp": { "enabled": true }
```

下一个版本起，总开关由 Amai Hub 保存。`config.json` 里的设置在第一次启动时带过去；之后要在 Amai 运行时修改：

```bash
/Applications/Amai.app/Contents/MacOS/amai-hub settings --data-dir "$HOME/Library/Application Support/Amai/store" --mcp on
```

**2. 把 Amai 添加到你的 Agent，并给这个连接起一个客户端名称：**

```bash
# Claude Code
claude mcp add amai -- /Applications/Amai.app/Contents/MacOS/amai-mcp --client claude-code
```

```jsonc
// Claude Desktop：~/Library/Application Support/Claude/claude_desktop_config.json
{ "mcpServers": { "amai": { "command": "/Applications/Amai.app/Contents/MacOS/amai-mcp", "args": ["--client", "claude-desktop"] } } }
```

**3. 给这个客户端授权**：在「设置 → 隐私」里选择它能读什么（活动、各个记忆分区、屏幕记录），以及最高到哪个隐私等级。授权立即生效，由数据库强制执行，不依赖 Agent 自觉遵守。下一个版本起，给客户端授权时会同时生成它的 `amai-mcp` 连接所用的访问令牌；Agent 那边的配置不用改。

这个 Server 从不修改你的记忆。但 Agent 读到的内容会发送给它所用的模型服务，所以只授权你愿意分享的范围。完整说明：[docs/mcp.md](docs/mcp.md)。

> 从 0.2.x 升级：0.2.x 的 `mcp.categories` 不会换算成授权。升级之后，外部客户端读不到记忆，直到你在「设置 → 隐私」里给每个客户端授权。

## 使用场景

- **"我这周到底做了什么？"**：看「活动」页，或者直接问助手，不用凭记忆回想。
- **接着上次的进度继续**：项目记忆保存了决策、待解决的问题和进展，每条都连着它的证据。
- **找回看到过的东西**：在「屏幕记录」里搜索上周出现在屏幕上的一句话。
- **提问不用先交代背景**：在手头的工作上直接打开助手。屏幕、选区和你的记忆，它都已经拿到了。
- **就地处理文字**：在任意应用里选中一段话，翻译、润色、解释或概括，不用切换窗口。
- **给 Agent 真实的上下文**：让 Claude 回答前先查一下你当前的项目和目标，不用手动粘贴。
- **掌握自己的历史**：记忆在你自己磁盘上的数据库里，另有一份 Markdown 副本，可以 grep、做版本管理，用你喜欢的方式备份。

## 安装

### Homebrew（推荐）

```bash
brew install --cask Penrose0v0/tap/amai
```

### 手动下载

从 [GitHub Releases](https://github.com/Penrose0v0/Amai/releases/latest) 下载 `Amai-<版本号>.zip`，解压后把 `Amai.app` 移到 `/Applications`，再执行：

```bash
xattr -dr com.apple.quarantine /Applications/Amai.app
```

Amai 已签名但**尚未公证**。Homebrew cask 会自动去掉隔离属性；手动下载需要执行上面的命令。

### 系统要求

- Apple Silicon Mac，macOS 15 Sequoia 或更新版本
- 磁盘空间：屏幕记录（文字保存到你删除为止，截图默认保留 30 天），另需最多 2 GB 的短期原始屏幕缓冲
- 仅 v0.3.0，并且使用内置的本地模型（记忆模型或助手）时：模型的下载空间（约 2 到 16 GB）和运行它所需的内存（约 3 到 18 GB，见[模型](#模型)）。下一个版本起，你自己运行的模型服务有它自己的要求。

### 首次使用

Amai 常驻菜单栏。首次打开会进入引导：说明会记录什么、数据去哪里，申请屏幕录制权限（辅助功能权限是可选的：有了它，Amai 可以直接读取窗口里的文字，助手也能读取你选中的文字），选择记忆模型，或者留到以后再选。在最后一步点击**开始记录**后才会开始记录。助手可以在引导中一并设置，也可以之后在设置里设置。

### 从 0.3.x 升级（下一个版本）

升级后第一次启动时，已有的数据库交给 Amai Hub 接管，不需要你做什么：Amai 先备份数据库，接管失败时恢复原样。外部 Agent 的授权会保留。用过内置本地模型的话，请在设置里重新选择模型来源。

### 从 0.2.x 升级

> 以下说明适用于 v0.3.x。下一个版本起 Amai 不再自己迁移 0.2.x 的数据：请先安装 v0.3.x 完成迁移，再升级。下一个版本遇到只有 0.2.x 数据的安装时不会接管，会提示你先安装 v0.3.x，你的数据原样保留。

0.2.x 的记忆是一组 Markdown 文件。0.3.0 把它放进本机的数据库，所以升级后第一次启动会出现升级窗口，在你走完它之前不做任何别的事：

1. **有什么变化**：屏幕怎样记录、记忆存在哪里、云端记忆模型现在会收到什么。
2. **备份并迁移**：Amai 先备份你的记忆和设置，在临时数据库里演练迁移并逐条核对，然后导入你的记忆和活动历史。迁移提交之前任何一步失败或被中断，数据都会恢复成原来的样子，0.2.x 仍然可以直接读取。
3. **权限**：屏幕录制沿用原来的授权；辅助功能是新增的可选权限。
4. **确认记忆模型**：云端记忆模型现在读取的是屏幕文字，而不只是活动摘要和记忆文本，所以在你确认模型之前记忆生成保持关闭。也可以跳过，只保存屏幕记录。

需要知道的事：

- 迁移完成之前不会记录屏幕。
- 如果有内容无法原样迁入，迁移会停下来而不是丢掉内容，并告诉你是哪个文件的哪一行。
- 不删除任何东西。旧数据和备份留在磁盘上，会多占一些空间，直到你在「设置 → 高级」里删除。
- 默认情况下，屏幕文字现在会一直保留到你删除，脱敏后的截图保留 30 天。0.2.x 的截图只留在 72 小时的缓冲里。
- `~/.amai/memory` 变成导出文件夹。其中不是 Amai 写的文件会在迁移之前列给你看，并且原样保留。
- 外部 MCP 客户端需要重新授权（见[上文](#接入-ai-agentmcp)）。
- 仍然可以回到 0.2.1：它读取导出的 Markdown。它会把设置文件重写成不含新增段落的样子；它对 Markdown 的改动在你再次升级时不会被导入。

### 你的数据

| 位置 | 内容 |
|---|---|
| `~/Library/Application Support/Amai/` | 主数据库（屏幕记录、活动、记忆、人物、访问授权）和脱敏后的截图；设置、短期原始屏幕缓冲、检索索引、助手的对话记录。从 0.2.x 升级后，还有旧数据和升级备份。 |
| `~/.amai/memory/` | 记忆的 Markdown 导出，每 10 分钟更新，位置可修改 |

`brew uninstall --cask amai` 只删除 App。`brew uninstall --zap --cask amai` 还会删除 `~/Library/Application Support/Amai`，**包括主数据库**：屏幕记录、活动和记忆。`~/.amai/memory` 里的 Markdown 导出不会被删除，以后重新安装 v0.3.x 时会经升级流程重新导入；屏幕记录、证据关联、隐私等级和人物不在 Markdown 里，无法从中恢复。

## 状态与路线图

Amai 目前是 **v0.3.0**，作者本人每天都在使用的早期版本，难免有不完善之处。它运行在 Apple Silicon Mac 上。

**已发布**

- **v0.1.0**：屏幕采集、时间线与每日总结、Markdown 长期记忆、本地模型、记忆整理的云端与订阅来源、只读 MCP Server、首次使用引导、三种界面语言。
- **v0.2.0**：内置助手（对话面板、带来源的记忆问答、关键词与语义检索、跨应用选中文字的建议操作），Homebrew 安装的应用内更新，新的 Logo 与图标。
- **v0.2.1**：修复界面语言切换的问题。
- **v0.3.0**：新的架构。窗口级采集，屏幕记录作为可检索的数据保存；本机数据库保存屏幕记录、活动和记忆，Markdown 改为导出；记忆由必须引用证据的 Agent 写入；可以在 App 里编辑记忆；隐私等级与按客户端的外部 Agent 授权；人物成为社交记忆的一部分；重新设计的主窗口（活动、记忆、屏幕记录）；从 0.2.x 的应用内迁移。另外：助手的记忆检索改为按 token 预算选取，不再固定取前 6 条，能认出更多日期写法，对话面板关闭超过三分钟后再打开会开始一段新对话。

**已知限制**

- 尚未公证。
- 记忆生成目前只用一种模型来源（Claude 订阅）在真实数据上验证过（见[模型](#模型)）。
- 实时识别文字要占用 CPU：作者实测，识别时采集占用约 41% 的单核，推迟识别时约 1%。电量低、低电量模式和你使用助手时会推迟识别，之后补上。
- 从 0.2.x 导入的记忆没有证据关联，大多还没有隐私等级，所以在分类之前外部 Agent 读不到它们。
- 你在 0.2.x 的 Markdown 文件里手写的笔记会被导入并显示，但目前不能在 App 里编辑。
- 助手的回答质量取决于检索和所用的模型。作者在 v0.2 上做的评测（31 天的真实记忆，100 道题，本地运行的 Gemma 4 26B）中，总体正确率 61%：可回答的题答对 55%，无法回答的题有 93% 被正确拒答。0.3.0 的助手改为从数据库检索，尚未重新测量。
- 助手的云端来源测试得不如 v0.3.0 的内置本地模型充分。Ollama 等模型服务（下一个版本）还没有在助手上评测过。
- 不是每个应用里的选中文字都能读到（例如表格的单元格），公式显示为 LaTeX 原文，快捷键只能在几个预设组合里选。
- MCP 的总开关需要编辑配置文件来打开（下一个版本起用命令）。按客户端的授权在设置里。

**计划中**

- 系统音频和麦克风转录
- 在设置窗口中开关 MCP
- 公证
- 长时间运行的稳定性与资源占用测量

**探索中，不作承诺**

- 其他平台。仓库中有一份 iOS 屏幕采集的调研和概念验证，尚未在真机上测量。
- 在助手之上增加 Agent 能力。目前它只回答问题，不执行操作，也不写入记忆。

详细进度见 [docs/roadmap.md](docs/roadmap.md)。

## 开发

macOS App 需要 macOS 15+、Xcode 26 和 Swift 6；Hub 需要 Go 1.27。

```bash
swift build --build-system native --package-path src/node/macos --scratch-path .build   # 编译 macOS App（Node）
(cd src/hub && go build ./...)   # 编译 Hub
./scripts/test.sh                # 全部测试；只跑一部分用 `./scripts/test.sh swift <过滤>` 或 `./scripts/test.sh go <包>`
./scripts/bundle.sh              # 组装开发变体 ".build/dev/Amai Dev.app"（含 amai-hub 与 amai-mcp，已签名）
open ".build/dev/Amai Dev.app"   # 运行（菜单栏应用）
./scripts/memory-preview.sh      # 只用合成示例数据打开主窗口
./scripts/verify-instance.sh     # 在隔离的主目录里检查全新安装或升级（见 docs/release.md）
```

如果本机有 "Apple Development" 证书，`bundle.sh` 会用它签名，这样屏幕录制和钥匙串授权在重新打包后依然有效。没有这类证书时，改用 `./scripts/setup-dev-cert.sh` 创建的自签名证书 `Amai Local Dev`。也可以用 `AMAI_SIGN_IDENTITY` 指定签名身份。开发变体有自己的包标识符、数据目录、记忆目录、钥匙串前缀和快捷键，可以与已安装的 Amai 同时运行；`AMAI_VARIANT=official` 打正式身份的包（[docs/switch-to-host.md](docs/switch-to-host.md)）。发布打包流程见 [docs/release.md](docs/release.md)。

### 架构

v0.3.0 是一个单独的 Swift App。下一个版本中，Amai 由一个 **Hub** 和一个或多个 **Node** 组成，两者只经定义好的协议通信：Hub（Go）持有主数据库以及在它上面工作的部分；Node（目前是 macOS App，Swift）负责采集、脱敏和界面。App 启动并监管自己的 Hub，自己不再打开数据库。

```text
src/
├── node/macos/               macOS App（Node），一个 Swift package
│   ├── Amai/                 菜单栏应用、对话面板、设置、首次使用引导与各层装配
│   ├── AmaiCore/             数据契约、时钟、日志、路径、外发闸门
│   ├── AmaiPerception/       采集触发、窗口级采集、文字识别、辅助功能文字、原始缓冲、隐私策略、交互式屏幕读取
│   ├── AmaiSealing/          数据离开采集设备之前的凭据脱敏、受保护（L4）内容判定与图像脱敏
│   ├── AmaiHubIngest/        持久化的发件箱与向 Hub 的上传
│   ├── AmaiHubClient/        Hub 的协议客户端
│   ├── AmaiHubReadPath/      主窗口的数据，经 Hub 读写
│   ├── AmaiHubSupervisor/    启动并监管包里的 amai-hub，包括接管 0.3.x 的数据库
│   ├── AmaiModels/           界面与 Hub 客户端共用的值类型
│   ├── AmaiMemoryUI/         主窗口界面：活动、记忆、屏幕记录；隐私设置
│   ├── AmaiPreviewStore/     隔离预览与界面测试用的内存合成数据
│   ├── AmaiUpgrade/          旧版本留下的数据，在设置里列出供删除
│   ├── AmaiMCP/、AmaiMCPServer/   amai-mcp：把外部 Agent 的 stdio 转发给 Hub 的 MCP Server
│   └── AmaiBenchmark/、AmaiBenchmarkCLI/   评测（amai-bench，仅开发时使用）
├── hub/                      Amai Hub（Go，amai-hub）：摄入、主数据库（SQLite）、记忆生成、隐私分类、
│                             检索、助手、MCP Server、导出、备份
├── proto/                    Hub 与 Node 之间的协议，以及两侧共用的一致性向量
└── agent/                    留给未来独立的 Agent（目前只有 README）
```

| 文档 | 内容 |
|---|---|
| [docs/product.md](docs/product.md) | 产品定义与范围 |
| [docs/architecture.md](docs/architecture.md) | 模块、数据流与存储布局 |
| [docs/memory.md](docs/memory.md) | 记忆系统：生成规则、Markdown 导出格式、迁移 |
| [docs/mcp.md](docs/mcp.md) | MCP Server 的配置与授权 |
| [docs/benchmark.md](docs/benchmark.md)、[docs/qa-eval.md](docs/qa-eval.md) | 评测 |
| [docs/release.md](docs/release.md) | 打包、分发、安装与升级的验证 |
| [docs/decisions/](docs/decisions/) | 架构决策记录 |
| [AGENTS.md](AGENTS.md) | 面向贡献者和 Coding Agent 的工程规范 |

## 致谢

Amai 的设计受到了 [Dayflow](https://github.com/JerryZLiu/Dayflow)、[Screenpipe](https://github.com/mediar-ai/screenpipe)、[OpenClaw](https://github.com/openclaw/openclaw) 和 [Hermes Agent](https://github.com/NousResearch/hermes-agent) 等开源项目的启发。

感谢这些项目及其贡献者对开源生态的支持。

## 许可证

[MIT](LICENSE)
