<div align="center">

<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/amai-wordmark-dark.svg">
    <img src="docs/assets/amai-wordmark.svg" alt="Amai" width="240">
  </picture>
</h1>

**Ambient Personal AI**

一款开源应用，通过持续的环境感知，积累和组织个人记忆，为不同的 AI 提供理解用户所需的上下文

[![Release](https://img.shields.io/github/v/release/Penrose0v0/Amai?label=release&color=2f6feb)](https://github.com/Penrose0v0/Amai/releases/latest)
[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](#系统要求)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-555555)](#系统要求)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](src/node/macos/Package.swift)
[![MCP](https://img.shields.io/badge/MCP-server-6e40c9)](docs/mcp.md)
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

随着 AI 逐渐融入日常生活，它对用户的理解不应仅仅来自用户主动提供的信息，而应该能够从日常活动中自然积累。用户使用的设备、应用，以及在其中产生的知识、经历和决策，都可以成为 AI 理解用户的基础。

与此同时，个人数据分散在不同的设备、应用和服务中，难以由用户统一管理和自由利用。AI 对用户积累的理解，也往往与特定的平台绑定。

Amai 希望通过持续的环境感知，构建一个独立于具体应用和 AI 服务的个人数据层。用户可以自主积累、管理和利用自己的数据，并决定向哪些 AI 和应用共享哪些信息。

我们希望 AI 对个人的理解能够持续积累，而这种理解不应成为任何单一平台的专属资产。

## 功能

以下是当前版本 **v0.6.0** 的功能。

主窗口有三个页面，对应 Amai 保存的三层信息：**活动**（你做了什么）、**记忆**（Amai 从中了解到了什么）、**屏幕记录**（Amai 实际看到了什么）。这些记忆由[助手](#助手)使用，也可以通过 MCP Server 提供给[其他 AI Agent](#接入-ai-agentmcp)。

### 活动

大约每 20 分钟，记忆模型把新的屏幕记录整理成活动，每条有时间范围、标题、摘要、用到的应用和一张当时的截图。「活动」页一天一页；点开一条活动可以看到它的证据，也可以编辑或删除。同时做的两件事（例如一边看视频一边写代码）是并列的两条活动，重叠的时间在合计里只算一次。离开电脑和暂停记录的时段只显示很轻的一行。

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
- 每 10 分钟向 `~/.amai/memory` 写一份 Markdown 副本。它是导出：直接改这些文件不会改变记忆，你改过的文件也不会被覆盖。也可以随时导出 Markdown 或 JSON。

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

### 助手

在任意应用里按 **⌘⇧Space** 打开对话面板。快捷键可以在设置中更换。助手是可选的，启用之前不工作。

它由 [Amai Agent](https://github.com/Penrose0v0/amai-agent) 驱动：一个独立的开源项目，用自己的登录运行 Claude Code 或 Codex。可以在设置或引导里把它装在这台 Mac 上，不需要终端；也可以填写地址和一次性的验证码，连接另一台 Mac 上的。

- **知道你正在看什么**：每个问题都带上当前的应用、窗口标题、选中的文字和屏幕上的文字，在面板拿到焦点之前读取。输入框旁的开关可以再附上一张截图。
- **使用你的记忆**：Agent 在你允许的分区里查找 Amai 的活动和记忆，另外还有它自己的长期记忆。回答下方列出用到的来源。
- **替你完成任务**：它可以在自己所在的 Mac 上处理文件、运行命令。默认情况下，除了读取自己工作目录里的内容，其他操作都先问你：面板显示完整的命令或路径，由你允许或拒绝。随时可以中断。
- **经你允许后可以操作你的 Mac**：查看屏幕、打开应用和文件、运行命令、点击与输入，是每台设备各自的四项权限，默认全部关闭。见[设备操控](#设备操控)。
- **跨应用处理选中的文字**：在任意应用里选中文字再打开面板，翻译、润色、解释、概括会作为建议出现，一键发送；也可以带着这段文字自己提问。
- **对话可以接着进行**：关掉面板不会停止任务；连接断开后会自动重连并补上错过的部分；以前的对话可以重新打开或删除。
- **语义检索可选**：配置好向量服务后，问法与记录的措辞不同、甚至语言不同，也能找到；没有时按关键词检索。可以是任何提供 OpenAI 兼容 `/embeddings` 接口的服务，例如本机的 Ollama、llama.cpp、LM Studio，或 OpenAI。

不启用 Agent 时，记录、活动、记忆和 MCP Server 都照常工作。

### 设备操控

任何一台机器上的 Agent 都可以经 Amai 操作一台 Mac，不用 SSH，那台 Mac 也不开放端口。需要同时满足三个条件，配对设备不会带来其中任何一个：

1. **那台 Mac 允许**：在它自己的设置里打开，默认关闭。
2. **Agent 有权限**：按设备、按操作的种类授权，可以是「先问我」或直接允许。运行命令每次都要问。
3. **你批准这次操作**：面板显示哪台设备、具体要做什么。两分钟没有答复、连接断开或授权有变化，都算拒绝。

读取屏幕时遵守与记录相同的隐私规则。它不能读取或操作锁着的屏幕，不能点击 Amai 自己的窗口，也不能往终端里输入。批准的命令以你的用户身份运行，没有沙箱。

### 多台 Mac

一台 Mac 可以为其他 Mac 保存记忆。在「设置 → 设备」里允许其他设备连接，再在第二台上选择连接另一台 Mac，输入一次性的验证码。屏幕文字在记录它的那台 Mac 上先脱敏，再经加密的连接发送；第一台连不上时，记录留在本机，之后补传。任何一台配对的 Mac 都可以随时移除。

### 模型

采集屏幕、读出屏幕上的文字不需要任何模型。记忆需要一个模型，助手用它自己的。

**记忆模型**把屏幕记录整理成活动和长期记忆，并给内容划分隐私等级。Amai 不预选任何来源。可选的来源有三种：

- **API Key 或模型服务**：你自己的 Anthropic 或 OpenAI API Key，或任何 OpenAI 兼容接口，包括你自己运行的模型服务，例如 Ollama、llama.cpp、LM Studio。自定义地址可以不填 API Key。
- **ChatGPT 订阅**：通过官方的 *Sign in with ChatGPT*。
- **Claude 订阅**：通过本机已登录的 Claude Code。

模型服务的地址是 `localhost` 或其他回环地址时算作在这台 Mac 上：没有内容离开你的电脑，也不需要确认。其他地址（包括局域网里的）与云端服务同样对待。使用云端来源时，记忆模型会直接读取你的屏幕记录，所以在第一次调用之前，Amai 会说明将要发送的内容并请你确认（见[隐私与数据控制](#隐私与数据控制)）。也可以选**稍后设置**：这时 Amai 只保存屏幕记录，不生成记忆，直到你在设置里选好模型。

验证范围：到目前为止，记忆生成在真实数据上长期运行过的只有 Claude 订阅（Claude Code，Sonnet）。ChatGPT 订阅在合成测试数据上运行过。API Key 这条路径（模型服务也经过它）还没有在真实服务上测试过记忆生成。

Amai 不再内置本地模型（v0.3.0 有）。想让一切留在这台 Mac 上，可以自己运行模型服务，把它选为模型服务。

<p align="center"><img src="docs/assets/screenshots/memory-model.png" alt="Amai 截图：选择记忆模型" width="520"></p>

**助手**不使用记忆模型。Amai Agent 用自己的登录运行 Claude Code 或 Codex，不影响你平时在终端里用的登录。

### 其他

- **首次使用引导**：设置语言，说明会记录什么、数据去哪里，申请权限（屏幕录制必需，辅助功能可选），选择记忆模型，启用助手（可选）。完成引导之前不会记录任何内容。
- **菜单栏应用**：随时暂停或继续记录，图标始终显示当前状态；有新版本时图标变蓝。通过 Homebrew 安装时，点菜单中的**更新到 vX** 即可升级并自动重新打开。
- **所有显示器**都会采集。
- **登录时打开**：设置里的选项，默认关闭。
- **三种界面语言**（简体中文、English、日本語），与记忆的书写语言分开设置。

## 工作原理

```mermaid
flowchart LR
    A["感知<br/>窗口级采集<br/>文字识别 · 辅助功能文字"] --> B["Bridge<br/>凭据脱敏<br/>去重"]
    B --> C[("主数据库<br/>屏幕记录<br/>活动 · 记忆")]
    G["记忆生成<br/>你选的记忆模型"] <--> C
    C --> H["Markdown 导出<br/>每 10 分钟"]
    C --> E["经 MCP 的 AI Agent<br/>按客户端授权"]
    E <--> D["助手<br/>Amai Agent，在这台<br/>或另一台 Mac 上"]
    C --> F["你<br/>活动 · 记忆<br/>屏幕记录"]
    A -. "实时读取屏幕" .-> D
```

1. **感知**：有事发生时截图（点击、输入停顿、滚动停止、切换应用），没有事件时每 10 秒一次（使用电池时间隔更长）。对每个可见的窗口，用 Apple Vision 识别文字；授予辅助功能权限后还会直接读取窗口里的文字。没有变化的窗口不重复读取。这一步不经过任何模型。
2. **Bridge**：涂掉凭据，标出绝不能发给云端模型的内容，去掉重复，然后写入主数据库。截图要先涂掉敏感区域才会保存。这是数据入库的唯一路径，有没有记忆模型都照常工作。
3. **主数据库**（SQLite，在你的 Mac 上）：保存屏幕记录、活动、长期记忆、人物、它们之间的关联，以及每一份内容的隐私等级。每次读取都要说明是谁在读：你本人、Amai 自己的模型，还是有授权的外部 Agent。
4. **记忆生成**：你选的记忆模型作为 Agent 运行，只能使用一组固定的工具。大约每 20 分钟写一次活动；每天结束后更新长期记忆。每次写入都先经过代码校验（必须有证据、不含凭据、不改写你编辑过的内容）才会保存。
5. **Markdown 导出**：每 10 分钟把记忆和活动写到 `~/.amai/memory`。
6. **助手**：对话面板直接连接 Amai Agent。面板把问题和当前屏幕一起送出，屏幕内容先经过与记录相同的隐私过滤；Agent 与其他外部 Agent 一样，经 MCP Server 读取你的记忆。
7. **外部 Agent**：通过 MCP Server 读取记忆，范围限于你给每个客户端的授权。另外得到允许、可以操作某台设备的，经 Hub 到达那台设备，由 Hub 检查权限并询问你。

主数据库以及在它上面工作的部分（记忆生成、检索、MCP Server、Markdown 导出）运行在一个单独的后台进程里，即 **Amai Hub**（`amai-hub`，随 App 打包并由 App 启动）。App 本身是一个 **Node**：采集屏幕、涂掉凭据、标出绝不能发给云端模型的内容，再把结果交给 Hub。Hub 通常运行在同一台 Mac 上，其他 Mac 也可以连接它。

更多细节：[架构](docs/architecture.md) · [记忆系统](docs/memory.md)。

## 隐私与数据控制

Amai 能看到你的屏幕，因此隐私是设计的一部分，而不是事后加上的一个开关。设计分三个方面：高风险内容不进入记录；未经你确认，不把数据发出这台 Mac；保存什么、谁能读取，由你掌控。

### 记录什么

- **保存什么、保存多久**：屏幕文字保存在这台 Mac 上，直到你删除（可以在「设置 → 隐私」里设保留期限）。截图默认保留 30 天，保存之前先涂掉敏感内容。未脱敏的原始屏幕缓冲只是临时的：最多 72 小时或 2 GB，先到者为准。
- **敏感时刻自动跳过**：在密码框中输入时不采集。密码管理器（1Password、Bitwarden、KeePassXC、钥匙串访问）、你排除的其他应用，以及浏览器的无痕窗口会被涂黑。无法确认排除规则已生效时，直接丢弃这一帧。
- **从不记录按键内容**：只记录"有操作"这件事、应用切换和空闲时长。
- **凭据脱敏**：屏幕文字保存前先涂掉凭据。日志只记录计数和耗时，不记录屏幕内容。
- **助手只在你打开它时读取屏幕**，或者在你允许它查看某台设备时。它遵守与后台采集相同的排除规则，密码框或被排除的应用在前台时拒绝读取。Amai 不监听键盘，也不监视你的选区。

### 什么会离开这台 Mac

- **记忆模型在这台 Mac 上运行时，没有内容离开这台 Mac。** 指地址为 `localhost` 或其他回环地址的模型服务。
- **记忆模型用云端模型时，屏幕文字会发送给你选的服务**：这也包括地址不在本机的模型服务，即使它在局域网里。为了生成记忆，模型会检索并读取你的屏幕记录——屏幕上的文字、窗口标题和应用名，以及已有的活动和记忆，都可能发送给该服务。不会发送：密码、密钥、令牌等凭据，以及密码管理器里的内容。截图只有在「设置 → 隐私」里允许把图像发给云端模型时才会发送，默认关闭。每个模型确认一次，换了模型要重新确认。云端调用失败时，Amai 不会改用其他模型。
- **助手把对话需要的内容发送给 Agent 所用的模型服务**（Anthropic 或 OpenAI）：你的提问与对话、选中的文字、当前应用的名称与屏幕文字、你附上或允许它查看屏幕时的截图，以及它从你允许的分区里读到的记忆。凭据会先被替换。Agent 在另一台机器上时，对话保存在那里，连接是加密的。
- **不在这台 Mac 上的向量服务**会收到它要计算向量的记忆、活动记录与提问，不会收到凭据和受保护（L4）的内容；你确认之后才会调用。
- **外部 Agent 只读取你授权的内容**：Agent 通过 MCP 读到的内容会发送给该 Agent 所用的模型服务商，见[接入 AI Agent](#接入-ai-agentmcp)。
- **Amai 自己发起的联网**：除了你选的模型服务，以及你自己连接的其他设备或 Agent，Amai 只每 6 小时到 GitHub 检查一次新版本（不发送任何个人数据）。安装 Amai Agent 时会下载你为它选的工具。

### 由你掌控

- **是否记录**：完成首次使用引导之前不记录任何内容；菜单栏图标始终显示是否正在记录，你可以随时暂停。
- **哪个模型能看到你的数据**：记忆和助手都不预选任何模型来源，助手在你启用之前不工作。没有记忆模型时，Amai 只保存屏幕记录。
- **隐私等级**：绝不能发给云端模型的内容（凭据、密码管理器）在保存之前由本地规则检测。其余内容各有一个等级，决定它最多能对外部 Agent 开放到什么程度；还没有分类的内容完全不对外部 Agent 开放。任何等级你都可以调整。
- **谁能读取什么**：每个外部 Agent 只能读取你授权的分区和隐私等级，由数据库强制执行，而不是依赖 Agent 自觉。助手遵守同样的规则。操作设备的权限是另外一项，不会因为能读取记忆而得到。
- **修改与删除**：在「屏幕记录」里查看记录下来的内容并删除任意时间段，编辑或删除任何一条记忆，在设置中删除助手的对话记录。
- **保留一份副本**：所有数据都在你自己磁盘上的数据库里（见[你的数据](#你的数据)）。记忆还会导出为 Markdown，可以 grep、做版本管理，用你喜欢的方式备份。

## 接入 AI Agent（MCP）

App 内附带 MCP Server `amai-mcp`，**默认关闭**。打开之后，每个客户端在你授权之前仍然读不到任何内容。

| 工具 | 返回内容 |
|---|---|
| `search_memory` | 匹配的记忆和活动，含分区、日期和来源日期 |
| `get_timeline` | 某一天的活动和笔记（`today`、`yesterday` 或具体日期） |
| `get_memory` | 某个记忆分区，可只取一个小节或项目 |
| `get_evidence` | 一条记忆或活动的依据 |
| `search_observations`、`get_observation` | 屏幕上出现过的文字 |

**1. 打开总开关**：在 Amai 运行时执行（从 0.3.x 升级时，原来的设置会带过来）：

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

**3. 给这个客户端授权**：在「设置 → 隐私」里选择它能读什么（活动、各个记忆分区、屏幕记录），以及最高到哪个隐私等级。授权立即生效，由数据库强制执行，不依赖 Agent 自觉遵守。给客户端授权时会同时生成它的 `amai-mcp` 连接所用的访问令牌；Agent 那边的配置不用改。

这个 Server 从不修改你的记忆。但 Agent 读到的内容会发送给它所用的模型服务，所以只授权你愿意分享的范围。另一台 Mac 上的 Agent 可以用自己的令牌经加密端口连接；得到允许、可以操作设备的客户端会多出六个工具。完整说明：[docs/mcp.md](docs/mcp.md)。

> 从 0.2.x 升级：0.2.x 的 `mcp.categories` 不会换算成授权。升级之后，外部客户端读不到记忆，直到你在「设置 → 隐私」里给每个客户端授权。

## 使用场景

- **"我这周到底做了什么？"**：看「活动」页，或者直接问助手，不用凭记忆回想。
- **接着上次的进度继续**：项目记忆保存了决策、待解决的问题和进展，每条都连着它的证据。
- **找回看到过的东西**：在「屏幕记录」里搜索上周出现在屏幕上的一句话。
- **提问不用先交代背景**：在手头的工作上直接打开助手。屏幕、选区和你的记忆，它都已经拿到了。
- **就地处理文字**：在任意应用里选中一段话，翻译、润色、解释或概括，不用切换窗口。
- **把事情交出去**："看看这个报错，在我另一台 Mac 上修好它。"助手到那台机器上去做，每条命令之前先问你。
- **给 Agent 真实的上下文**：让 Claude 回答前先查一下你当前的项目和目标，不用手动粘贴。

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
- 如果自己运行模型服务，它有自己的磁盘和内存要求

### 首次使用

Amai 常驻菜单栏。首次打开会进入引导：说明会记录什么、数据去哪里，申请屏幕录制权限（辅助功能权限是可选的：有了它，Amai 可以直接读取窗口里的文字，助手也能读取你选中的文字），选择记忆模型，或者留到以后再选。在最后一步点击**开始记录**后才会开始记录。助手可以在引导中一并设置，也可以之后在设置里设置。

### 从 0.4.x 升级

- **内置助手换掉了。** 面板和快捷键不变，但现在需要 Amai Agent：在「设置 → 助手」里启用，并选择它能读哪些记忆。以前为助手选的模型不再使用。以前的对话仍然可以查看和删除。
- 第一次启动时更新数据库格式，只要几秒。**之后 0.4.0 打不开这个数据库**；可能要退回的话，先做一份备份。
- 设置、外部 Agent 的授权和令牌保持不变。

### 从 0.3.x 升级

升级后第一次启动时，已有的数据库交给 Amai Hub 接管，并升级数据库格式。不需要你做什么，屏幕记录很多时需要几分钟。Amai 先备份数据库，接管失败时恢复原样。

- 外部 Agent 的授权会保留，但能读到的内容**可能变少**：记忆分区的授权现在也限制活动和屏幕记录。只开放了屏幕记录的 Agent，在你另外开放相应分区之前，只能读到不涉及个人信息的内容。
- 用过内置本地模型的话，记忆模型和助手都处于未选择状态，直到你在设置里选好来源；这期间屏幕记录照常保存。
- 回到 0.3.x 的方法见[发布说明](docs/releases/v0.4.0.md)。

### 从 0.2.x 升级

Amai 不再自己迁移 0.2.x 的数据。请先安装 [v0.3.0](https://github.com/Penrose0v0/Amai/releases/tag/v0.3.0) 并打开一次，在升级窗口里完成迁移（步骤见它的发布说明），再升级到这个版本。如果这个版本只找到 0.2.x 的数据，它不会接管，会提示你先安装 v0.3.x，你的数据原样保留。

### 你的数据

| 位置 | 内容 |
|---|---|
| `~/Library/Application Support/Amai/` | 主数据库（屏幕记录、活动、记忆、人物、访问授权）和脱敏后的截图；设置、短期原始屏幕缓冲、检索索引、0.6.0 之前与助手的对话。从 0.2.x 升级后，还有旧数据和升级备份。 |
| `~/.amai/memory/` | 记忆的 Markdown 导出，每 10 分钟更新，位置可修改 |
| `~/.amai-agent/` | 只在你把 Amai Agent 装在这台 Mac 上时有：它的对话、自己的记忆、登录和所用的工具。在「设置 → 助手」里移除 Agent 会停止它，这个目录仍然保留。卸载 Amai 之前要先移除，否则它会继续运行 |

`brew uninstall --cask amai` 只删除 App。`brew uninstall --zap --cask amai` 还会删除 `~/Library/Application Support/Amai`，**包括主数据库**：屏幕记录、活动和记忆。`~/.amai/memory` 里的 Markdown 导出不会被删除，但以后重新安装时不会再导入：Amai 从空的数据库开始，这些文件原样留着（你改过其中的文件时，要先把这个文件夹移走才能启动）。

## 状态与路线图

Amai 目前是 **v0.6.0**，作者本人每天都在使用的早期版本，难免有不完善之处。它运行在 Apple Silicon Mac 上。

**已发布**

- **v0.1.0**：屏幕采集、时间线与每日总结、Markdown 长期记忆、本地模型、记忆整理的云端与订阅来源、只读 MCP Server、首次使用引导、三种界面语言。
- **v0.2.0**：内置助手（对话面板、带来源的记忆问答、关键词与语义检索、跨应用选中文字的建议操作），Homebrew 安装的应用内更新，新的 Logo 与图标。
- **v0.2.1**：修复界面语言切换的问题。
- **v0.3.0**：新的架构。窗口级采集，屏幕记录作为可检索的数据保存；本机数据库保存屏幕记录、活动和记忆，Markdown 改为导出；记忆由必须引用证据的 Agent 写入；可以在 App 里编辑记忆；隐私等级与按客户端的外部 Agent 授权；人物成为社交记忆的一部分；重新设计的主窗口（活动、记忆、屏幕记录）；从 0.2.x 的应用内迁移。另外：助手的记忆检索改为按 token 预算选取，不再固定取前 6 条，能认出更多日期写法，对话面板关闭超过三分钟后再打开会开始一段新对话。
- **v0.4.0**：存储与记忆引擎移到独立的后台进程 Amai Hub；可以接入你自己运行的模型服务，删除内置的本地模型；可选的向量服务；记忆分区的授权同样限制活动和屏幕记录；更严格的隐私等级；MCP 返回记忆的来源日期。
- **v0.6.0**：助手由 [Amai Agent](https://github.com/Penrose0v0/amai-agent) 驱动，可以执行任务、逐次审批，并有自己的记忆；经 Hub 操控设备；一个 Hub 服务多台 Mac；另一台 Mac 上的 Agent；时间上重叠的活动；登录时打开。（0.5.0 没有发布。）

**已知限制**

- 尚未公证。
- 记忆生成目前只用一种模型来源（Claude 订阅）在真实数据上验证过（见[模型](#模型)）。
- 实时识别文字要占用 CPU：作者实测，识别时采集占用约 41% 的单核，推迟识别时约 1%。电量低、低电量模式和你使用助手时会推迟识别，之后补上。
- 从 0.2.x 导入的记忆没有证据关联，大多还没有隐私等级，所以在分类之前外部 Agent 读不到它们。
- 你在 0.2.x 的 Markdown 文件里手写的笔记会被导入并显示，但目前不能在 App 里编辑。
- 助手的回答质量没有系统地评测过。第一个字约需 1 到 4 秒，需要查记忆的问题约 10 秒。
- 助手做的事是真的。批准是一次确认，不是沙箱：允许一条命令之前先看清楚。
- Hub 运行在 App 里：Amai 退出或 Mac 睡眠时，其他 Mac 和远程的 Agent 连不上它。
- Ollama 等模型服务还没有在记忆生成上评测过。
- 不是每个应用里的选中文字都能读到（例如表格的单元格），公式显示为 LaTeX 原文，快捷键只能在几个预设组合里选。
- MCP 的总开关要用命令打开。按客户端的授权在设置里。
- 隐私等级和内容所属的分区由模型判断，可能出错。需要时可以在 App 里改。

**计划中**

- 系统音频和麦克风转录
- 在设置窗口中开关 MCP
- 公证
- 长时间运行的稳定性与资源占用测量

**探索中，不作承诺**

- 其他平台。仓库中有一份 iOS 屏幕采集的调研和概念验证，尚未在真机上测量。
- 会主动提供帮助的助手。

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

Amai 由一个 **Hub** 和一个或多个 **Node** 组成，两者只经定义好的协议通信：Hub（Go）持有主数据库以及在它上面工作的部分；Node（目前是 macOS App，Swift）负责采集、脱敏和界面。App 启动并监管自己的 Hub，自己不再打开数据库。

```text
src/
├── node/macos/               macOS App（Node），一个 Swift package
│   ├── Amai/                 菜单栏应用、对话面板、设置、首次使用引导与各层装配
│   ├── AmaiCore/             数据契约、时钟、日志、路径、外发闸门
│   ├── AmaiPerception/       采集触发、窗口级采集、文字识别、辅助功能文字、原始缓冲、隐私策略、交互式屏幕读取
│   ├── AmaiSealing/          数据离开采集设备之前的凭据脱敏、受保护（L4）内容判定与图像脱敏
│   ├── AmaiHubIngest/        持久化的发件箱与向 Hub 的上传
│   ├── AmaiHubClient/        Hub 的协议客户端
│   ├── AmaiAgentClient/      Amai Agent 的客户端：配对、对话、审批、重连
│   ├── AmaiDeviceControl/    在这台 Mac 上执行得到允许的 Agent 的操作
│   ├── AmaiHubReadPath/      主窗口的数据，经 Hub 读写
│   ├── AmaiHubSupervisor/    启动并监管包里的 amai-hub，包括接管 0.3.x 的数据库
│   ├── AmaiModels/           界面与 Hub 客户端共用的值类型
│   ├── AmaiMemoryUI/         主窗口界面：活动、记忆、屏幕记录；隐私设置
│   ├── AmaiPreviewStore/     隔离预览与界面测试用的内存合成数据
│   ├── AmaiUpgrade/          旧版本留下的数据，在设置里列出供删除
│   ├── AmaiMCP/、AmaiMCPServer/   amai-mcp：把外部 Agent 的 stdio 转发给 Hub 的 MCP Server
│   └── AmaiBenchmark/、AmaiBenchmarkCLI/   评测（amai-bench，仅开发时使用）
├── hub/                      Amai Hub（Go，amai-hub）：摄入、主数据库（SQLite）、记忆生成、隐私分类、
│                             检索、MCP Server、设备操控、导出、备份
├── proto/                    Hub 与 Node 之间的协议，以及两侧共用的一致性向量
└── agent/                    只有 README：Agent 是另一个项目 Amai Agent
```

| 文档 | 内容 |
|---|---|
| [docs/vision.md](docs/vision.md) | 长期愿景、使命与核心原则 |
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
