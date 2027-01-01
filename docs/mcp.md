# 用 MCP 读取 Amai 的记忆

Amai 带有一个 MCP Server `amai-mcp`（ADR-0008）。Claude Desktop、Atd、Claude Code 等支持 MCP 的 Agent 可以通过它搜索和读取你的记忆、活动与屏幕记录；另外得到设备授权的，还可以操作你的设备（见「操作设备」）。它**默认关闭**，打开之后每个客户端还要单独授权。记忆的工具全部只读。

> v0.3.0 起（ADR-0017）记忆的真相在主数据库里，`amai-mcp` 从主数据库读取，权限按客户端的授权记录判断。v0.3.0 里唯一的例外是从 0.2.x 升级后、还没有在应用里完成迁移的那段时间：那时主数据库里没有真相标记，`amai-mcp` 仍按 0.2.x 的方式读 Markdown（见文末「迁移之前」）。
>
> **v0.4.0 起**（ADR-0019、ADR-0022）：对外 MCP 由 Amai Hub 提供。`amai-mcp` 只是转发程序：把 stdio 交给 `amai-hub mcp`，由它转发到运行中的 Hub，自己不打开数据库、不调用模型；授权、检索与按需分类都在 Hub 上。客户端的身份由 Hub 签发的令牌决定（在「设置 → 隐私」里给 MCP 客户端加授权时自动签发），总开关保存在 Hub 的设置里（见「启用」）。没有 Markdown 来源。外部客户端里配置的命令（`amai-mcp --client <名称>`）不用改。

## 能读到什么

| Tool | 参数 | 返回 | 需要的授权范围 |
|---|---|---|---|
| `search_memory` | `query`（关键词或一个简短的问题），`limit`（1–50，默认 10） | 匹配的记忆与活动：`kind`（`memory` / `activity`）、稳定标识 `id`、分区、小节、内容、日期、来源日期、隐私等级 | 只搜索已授权的范围：`memory:<分区>` 与 `activity` |
| `get_timeline` | `date`（`YYYY-MM-DD`、`today`、`yesterday`） | 当天的活动（起止时间、标题、摘要、置信度）与当天的笔记；有活动同时进行时另给出合计分钟数 `activeMinutes`（重叠只算一次） | `activity` |
| `get_memory` | `category`，`topic`（可选，小节名或项目名） | 按小节分组的条目（来源日期、结构化字段）与这个分区的笔记 | `memory:<分区>` |
| `get_evidence` | `kind`（`memory` / `activity`），`id` | 一条记忆或活动的来源：活动（用 `get_timeline` 读）与屏幕记录（用 `get_observation` 读）。只列到已授权的范围为止；读之前先对还没有判定的依据判定等级与类别 | 对应条目的范围 |
| `search_observations`、`get_observation` | 见下一节 | 屏幕上出现过的文字 | `observation` |

- 只读：不会修改、删除或新增任何记忆，也不触发记忆生成。唯一的写入是把按需分类的结果（隐私等级）写回主数据库，见下文。
- 每条活动、记忆、笔记有自己的隐私等级。客户端只读得到**已分类**、且等级不超过授权上限的条目；没有授权的范围直接拒绝。返回里不说明有没有内容被略去（见下面的「权限限制的提示」）。从 0.2.x 导入的旧记忆大多还没有分类。
- 活动与大多数记忆是模型根据屏幕记录推断的，可能不准确。每条记忆带来源日期，可以用 `get_timeline` 查看当天的活动，或用 `get_evidence` 查看它的证据。
- **来源日期**属于记忆本身：读得到这条记忆就读得到它的日期，不需要活动或屏幕记录的授权。导入的记忆自带日期；记忆生成写的由关键证据推出（v0.4.0；v0.3.0 对新生成的记忆返回空的 `sources`）。已知等级超过这个客户端上限的证据不算；你亲手添加的记忆没有证据，也就没有日期；证据被删除或到期之后，它的日期随之消失。
- 人物档案不经 MCP 暴露（ADR-0016）。
- **Hub 上的 `search_memory`（`refactor/project-structure` 起，docs/project-structure-plan.md §5）**：混合检索——关键词 + 向量（配置了向量服务时）的混合检索，结果按得分排序（记忆与活动一起排，不再交替）。每个客户端一个检索索引（数据目录的 `index/recall/`，可重建的缓存；删除数据后一并清理，恢复备份时丢弃）。多个检索词之间是"或"，但只命中少数检索词、得分远低于最佳结果的条目不返回：传一个简短的问题或少量关键词效果最好。返回的字段不变。没有检索索引时退回主数据库上的关键词检索（记忆与活动交替）。

## 屏幕记录（ADR-0015）

除了记忆与活动，`amai-mcp` 还可以让 Agent 检索屏幕上出现过的文字。和其他范围一样，它**默认对任何客户端都不开放**，需要按客户端单独授权。

| Tool | 参数 | 返回 |
|---|---|---|
| `search_observations` | `query`（关键词）、`from` / `to`（ISO 8601）、`app`、`window_title`、`limit` | 符合条件的感知数据：标识、首次与末次时间、出现次数、应用、窗口标题、摘录 |
| `get_observation` | `id` | 一条感知数据的内容块（每块带不透明的标识与隐私等级）、时间、应用、窗口标题 |

- **按客户端授权**：见下面的「启用」。没有 `observation` 授权的客户端调用这两个工具会被拒绝。
- **按内容块过滤**：每一行屏幕文字有自己的隐私等级。客户端只读得到**已经分类**、且等级不超过授权上限的内容；同一张截图里更敏感的行、尚未分类的行不会返回，返回里也不标明。L3 与 L4 的内容任何客户端都读不到；L2 需要单独确认（设置里保存授权时再确认一次；命令行加 `--confirm-sensitive`）。
- 屏幕文字刚入库时没有 L0–L3 的等级：记忆生成读到的内容会被分类，客户端检索命中未分类内容时也会先分类（见下一节）；你也可以手动设定。
- v0.4.0（ADR-0024）：同一句话的识别文字与辅助功能文字取两者中较高的等级；检索把连续出现的同一份画面合并成一条时，按客户端看得见的内容判断。
- v0.4.0（ADR-0024）：**记忆类别同样限制活动记录与屏幕记录。** 一段内容涉及的每个类别都对这个客户端开放（等级也不超过那个类别的上限）才读得到；不涉及个人信息的 L0 内容不受类别限制。
  - 只开放了屏幕记录、没有开放任何类别的客户端，升级后只读得到不涉及个人信息的内容，要另外开放类别。升级不会自动补授权。
  - 一条活动里混了几个类别时，能按句拆开的只返回已开放的句子，拆不开的整条不返回；返回里不标明。
- 仍然受总开关 `mcp.enabled` 控制。

### 权限限制的提示（ADR-0024，v0.4.0）

返回只说明规则，不说明这一次有没有内容被略去：

- 每次成功的返回带同一个 `access` 字段：这个客户端开放了哪些记忆类别、活动记录与屏幕记录，加一句固定的说明。它只由授权决定，与数据无关。
- 没有可用的记忆模型、客户端又没有开放全部类别时，那句说明里多一句"目前不能判定类别"。它只由配置决定。
- 没有授权、不存在、等级不够、尚未分类，都用同一句话拒绝；说明里带客户端的名字，用户据此知道在设置里改哪一个。
- 内容块的标识是按客户端生成的，看不出先后，也看不出中间缺了几块。可以用来对照 `get_evidence` 与 `get_observation`，没有工具接受它作为参数。
- `get_observation` 只认完整的标识，不接受前缀。
- v0.3.0 的返回里有 `partial`（是否有内容被略去），v0.4.0 去掉。

### 未分类内容的按需分类（2026-11-27，已实现，未在真实客户端上验证）

客户端检索或读取时，如果命中了还没有隐私等级的内容（屏幕文字、活动、记忆、笔记），而 Amai 的记忆模型选的是云端模型，`amai-mcp` 会先用它把这些内容分好（写回主数据库），再按客户端的授权上限交付。Hub 上记忆模型是本机（回环地址）的外部模型服务时同样用它分类，不需要授权（内容不离开本机）。

- 只有你已经在 Amai 里确认过这个云端模型的发送范围（记忆生成的授权）时才会调用；否则不调用，这些内容继续不可见。
- 分类失败、超时或不完整的内容不会交付。
- v0.4.0：客户端没有开放全部类别时，定级之后再判定内容涉及哪些类别（每批另加两次同时进行的调用），判定过的不再判。开放了全部六个类别的客户端不需要这一步。
- v0.3.0：记忆模型是内置的本地模型时 `amai-mcp` 不分类（目前没有合格的本地分类器），未分类的内容对客户端不可见，除非你在主窗口里手动设定等级；ChatGPT 订阅不在 `amai-mcp` 里使用。 v0.4.0 没有内置的本地模型；Hub 按记忆模型的来源分类，ChatGPT 订阅与本机的外部模型服务也用来分类，没有配置记忆模型时不分类。
- v0.3.0 的 `amai-mcp` 因此需要写主数据库（只写分类结果与一条只有数量的记录，不迁移数据库）；用 API Key 时会读取钥匙串，系统可能会询问是否允许。 v0.4.0 里分类与写回都在 Hub 上，`amai-mcp` 不碰数据库与凭据。
- v0.3.0 可以用 `amai-store privacy-class-stats` 查看触发次数、延迟、token 与失败率。`amai-store` 在 v0.4.0 删除，统计仍记在主数据库里，目前没有对应的命令。
- 分什么：带关键词的 `search_observations` 只分命中关键词的块与相邻 2 块（结果能否交付取决于命中的块，摘录以它为中心）；不带关键词的检索每个窗口最多分 40 块；`get_observation` 每个窗口最多分 120 块，其余的下次请求继续分，未分类的部分不交付。超过 300 个字符的内容分段定级、取最高，全部段都有结果才写回（ADR-0024）；一个窗口一次最多评 240 段。同一句话有识别与辅助功能两份文字时只分一次。从旧版升级之后，旧版只看过开头的长文本、以及依据它们的活动与记忆，要重新分类之后才交付。
- 实测（2026-11-28，真实数据库的快照副本，Sonnet，测试客户端授权 L1）：命中尚未分类的内容时，关键词检索 3–13 秒、时间范围检索约 10 秒；分好之后再读不再等待。覆盖率（本机规则分类器、60 个随机词）：下游拿到用户本人结果的 98.7%，没拿到的是 L3 等授权之外的内容。

## 操作设备（ADR-0031）

得到设备授权的客户端多出六个工具。没有任何设备授权的客户端看不到它们，调用时的回答与不存在的工具相同。

| Tool | 参数 | 返回 | 能力 |
|---|---|---|---|
| `list_devices` | 无 | 授权给这个客户端的设备：`id`、名称、平台、是否在线、每项能力是 `allow` / `ask` / `agent` / `unavailable`、运行命令所用的 shell | 任一 |
| `get_current_context` | `device` | 现在的前台应用与窗口、选中的文字、窗口里的文字、最近几分钟的变化。实时读取，不经过记忆 | 查看 |
| `get_current_screen` | `device` | 用户正在用的那块屏幕的截图，以及它的标识 | 查看 |
| `open_on_device` | `application`、`path`、`url`（至少一项；后两项不能同时给） | 实际打开它的应用 | 打开 |
| `run_command` | `command`，`working_directory`，`timeout_seconds`（1–600，默认 60） | 退出码、输出、错误输出，是否截断、是否超时 | 命令 |
| `control_screen` | `screenshot`（截图的标识），`action`（`click`、`double_click`、`right_click`、`scroll`、`type`、`key`）与各自的参数 | 操作之后的新截图 | 输入 |

`device` 是设备的标识或名称；只有一台时可以省略。

- **三道关**：那台设备上打开了「允许 Agent 操作这台 Mac」（默认关闭）；这个客户端得到了那台设备的那项能力；方式是「先问我」时用户在 Amai 里批准。读取记忆的授权与设备授权互不相干。
- 命令没有「直接允许」。其他能力可以设为直接允许，或在批准时允许 10 分钟。
- **与 Agent 所在电脑相同**（ADR-0033）：Hub 不问，由 Agent 按它对自己的操作所用的权限决定，命令也是。Agent 要在调用的 `_meta` 里表明自己会判断（`"amai/decision": "offered"`），没有表明的按「先问我」处理。目前只有 Amai Agent 会。
- 没有界面连着、两分钟没有答复、设备断开、授权被改动，都按拒绝处理。
- 操作至多执行一次。失去联系时返回「不知道有没有完成」，转发程序也不会重发；读取类的工具照常重试一次。
- 客户端取消调用（或断开）时，等待批准的操作撤下，设备中止正在执行的操作。
- 屏幕上的文字与图像经过与助手相同的设备侧闸门；被排除的应用在前台时不读取也不输入。
- 日志只记录操作的种类、设备、客户端、结果类别与耗时。

## 0.2.x 的 `mcp.categories` 不换算成授权（v0.3.0 的决定）

0.2.x 里 `mcp.categories` 是"所有客户端共用的分区开关"；主数据库来源下的权限是"每个客户端、每个范围一条授权记录，带等级上限"（`access_grant`，ADR-0015）。两者语义不同。

**v0.3.0 不做自动换算，这一版也没有实现它的计划**（ADR-0017）：从 0.2.x 升级并完成迁移之后，`mcp.categories` 不再起作用，外部客户端在你授权之前**读不到任何记忆**——即使 `mcp.enabled` 仍是 `true`。要继续使用，请在「设置 → 隐私」里给每个客户端重新授权（见下面的「启用」）。升级迁移不修改 `config.json` 的 `mcp` 段。

不自动换算的理由：新规则与旧开关不等价（有等级上限，未分类的内容不开放，屏幕记录与社交是新范围），自动换算等于替用户确认新的隐私边界。

<details>
<summary>曾经提出、<strong>未被 v0.3.0 采用</strong>的换算方案（仅作记录，没有实现）</summary>

| 旧设置 | 新授权（主体 `external:mcp:<客户端>`） |
|---|---|
| `mcp.enabled = false` | 不写任何授权 |
| `categories` 含 `general` / `work` / `goals` / `health` / `finance` | 每个分区一条 `memory:<分区>`，上限 L1 |
| `categories` 含 `daily` | `activity`，上限 L1 |
| `social`、`observation` | 不自动授予 |

方案还包括：换算对象是切换时已知的客户端名加缺省的 `default`；L2 不随迁移授予；已有的授权记录不被覆盖；在迁移向导里列出将写入的授权并由用户确认；按迁移记录回滚。以后是否实现需要另行决定。

</details>

## 启用

两步：打开总开关，再给客户端授权。

**1. 总开关**。v0.3.0：编辑 `~/Library/Application Support/Amai/config.json` 中的 `mcp` 段（Amai 启动后会自动写入默认值）：

```json
"mcp" : {
  "enabled" : true
}
```

- `enabled`：默认 `false`。为 `false`、或配置文件缺失、无法解析时，所有调用都被拒绝。
- 修改后**立即生效**（每次调用都重新读取配置），不需要重启 Amai 或 Agent。随时改回 `false` 即可停止全部访问。
- 段里的 `categories` 是 0.2.x 的设置，主数据库来源下不起作用（留在文件里只为兼容）。

v0.4.0 起总开关保存在 Hub 的设置里：从 v0.3.x 升级时，Hub 第一次接管数据库会带上 `config.json` 里的 `mcp.enabled`；之后改 `config.json` 不再起作用，要在 Amai 运行时用包里的 `amai-hub` 修改（同样立即生效、每次调用重新读取）：

```bash
/Applications/Amai.app/Contents/MacOS/amai-hub settings --data-dir "$HOME/Library/Application Support/Amai/store" --mcp on   # off 关闭；不带 --mcp 只查看
```

**2. 授权**。在「设置 → 隐私 → 外部 Agent 的访问授权」里点"添加授权…"：

- **标识**：客户端名称，就是启动 `amai-mcp` 时 `--client` 后面的名字（例如在 Agent 的 MCP 配置里写 `"args": ["--client", "claude-desktop"]`）；没有加 `--client` 的连接名称是 `default`。名称对不上的客户端读不到任何数据。 v0.4.0 起，给一个 MCP 客户端加授权时 App 同时经 Hub 为它签发令牌，写到 `~/Library/Application Support/Amai/store/mcp-tokens/<名称>.token`（`amai-mcp --client <名称>` 在这里找）；撤销它的最后一条授权时吊销令牌、删除文件。从 v0.3.x 升级时授权随主数据库一起接管，App 在 Hub 就绪之后为已有授权的客户端补发令牌，不需要重新授权。
- **范围**：`activity`（活动与当天的笔记）、`memory:<分区>`（每个分区单独授权）、`observation`（屏幕记录）。
- **等级上限**：最高 L2；开放 L2 需要单独确认。未分类、L3 与 L4 的内容不会开放给任何外部 Agent。
- 屏幕画面另有单独的"允许读取图像"，默认关闭。
- 授权与撤销立即生效，由主数据库强制执行，不依赖 Agent 遵守提示词。

v0.3.0 开发时也可以用命令行（`amai-store` 不随 App 分发，v0.4.0 删除；授权只在设置里管理，令牌可以用 `amai-hub mcp-token issue | list | revoke` 查看与吊销）。它不带 `--store` 时拒绝运行；要改正式库（缺省位置），显式加 `--default-store`：

```bash
amai-store grant --default-store --principal mcp:claude-desktop --scope observation --level 1
amai-store grants --default-store          # 查看
amai-store revoke --default-store --principal mcp:claude-desktop --scope observation
```

> **注意**：Agent 读到的内容会作为上下文发送给它所使用的模型服务（例如 Anthropic、OpenAI）。这部分外发不受 Amai 控制。只授权你愿意让该 Agent 使用的范围。`general` 中可能包含其他分区的高层概括。
>
> v0.3.0 里客户端名称是启动参数给的，由客户端自报：授权约束的是守规矩的客户端，不防本机上能直接读取数据库文件的程序。 v0.4.0 起身份由令牌决定（令牌文件只有你本人可读），同样不防本机上以你的身份运行、能读取这些文件的程序。

## 接入

下面的路径假设 Amai 位于 `/Applications/Amai.app`。开发构建（`scripts/bundle.sh` 缺省的开发变体）位于 `<仓库>/.build/dev/Amai Dev.app`，它的 `amai-mcp` 连开发变体自己的 Hub 与数据（`~/Library/Application Support/Amai-Dev`），请相应替换。

### Claude Desktop

编辑 `~/Library/Application Support/Claude/claude_desktop_config.json`，然后完全退出并重新打开 Claude Desktop：

```json
{
  "mcpServers": {
    "amai": {
      "command": "/Applications/Amai.app/Contents/MacOS/amai-mcp",
      "args": ["--client", "claude-desktop"]
    }
  }
}
```

连接日志位于 `~/Library/Logs/Claude/mcp-server-amai.log`。

### Atd

在 Atd 的设置中添加 MCP 服务器：

- 传输：stdio
- 命令：`/Applications/Amai.app/Contents/MacOS/amai-mcp`
- 参数：`--client atd`（授权时用同一个名称）；环境变量、工作目录：留空

Atd 首次启动 stdio 服务器时会请求你批准，批准后即可在任务中使用。

### Claude Code

```bash
claude mcp add amai -- /Applications/Amai.app/Contents/MacOS/amai-mcp --client claude-code
```

### 其他客户端

任何支持 stdio 的 MCP 客户端都可以：命令是 `amai-mcp`，建议加 `--client <名称>`；不加时按 `default` 授权。

### 连接着另一台 Mac 的 Mac

这台 Mac 的 Amai 连接着另一台 Mac 上的 Hub 时（设置的「设备」），上面的命令不用改：`amai-mcp` 经加密连接转发到那台 Mac。要点：

- **在这台 Mac 上**打开「设置 → 隐私」给客户端加授权，令牌才会签发到这台 Mac。授权保存在 Hub 上，在任何一台已配对的 Mac 上都看得到、都可以撤销。
- 两台 Mac 上的 Agent 用**不同的名称**（例如 `claude-code` 与 `claude-code-air`），这样可以分别授权、分别撤销。用同一个名称时，后一台不会得到令牌，隐私页会提示。
- 移除一台设备不影响它上面的 Agent；要停用 Agent，另外撤销它的授权。
- Hub 所在的 Mac 睡眠或 Amai 退出时，另一台 Mac 上的 Agent 用不了。

### 没有安装 Amai 的机器（经 TLS 直接访问 Hub）

另一台机器上只有 Agent、没有 Amai App 时，用 `amai-hub mcp` 作转发（只需要这一个程序，不运行 Hub）。2026-12-26 起日常使用（Air 上的 `amai-agent` → Pro 上的 Hub，0.5.0）。

1. Hub 那台：「设置 → 设备」允许其他设备连接，只选覆盖网络（例如 Tailscale）的地址；「设置 → 隐私」给一个单独的客户端名授权。
2. `amai-hub mcp-token issue --client <名称> --out <文件>`（带 Hub 的 `--data-dir`），经可信的途径把文件放到那台机器上，权限 0600，再删掉这边的一份。
3. 那台机器上 Agent 的 MCP 命令：

```
amai-hub mcp --url https://<Hub 的地址>:47800/mcp --fingerprint <Hub 的证书指纹> --token-file <令牌文件的绝对路径>
```

指纹在 `amai-hub pair` 的输出里（配对码不用，5 分钟后自己过期）。证书是 Hub 自签的，按指纹固定：指纹对不上时拒绝连接。令牌独立于设备与其他客户端，用 `amai-hub mcp-token revoke <标识>` 吊销，立即生效。
Hub 与转发程序是同一个程序，协议不兼容的升级之后要把新的 `amai-hub` 也复制过去。

## 迁移之前（v0.3.0：从 0.2.x 升级、尚未在应用里完成迁移）

> v0.4.0 没有这段时间：Hub 不接管只有 v0.2 数据的安装（要先装 v0.3.x 完成迁移，ADR-0022），`amai-mcp` 也没有 Markdown 来源与 `--memory-source`。

主数据库里还没有真相标记时，`amai-mcp` 缺省按 0.2.x 的方式工作：只读记忆目录里的 Markdown，`mcp.enabled` 是总开关，`mcp.categories` 列出可读的分区（默认 `general`、`work`、`goals`；`daily` 对应时间线）。记忆与活动的三个工具返回 0.2.x 的结构（`search_memory` 带 `file` 与 `score`，没有 `id` 与 `kind`），没有 `get_evidence`。完成迁移之后自动改为上面的行为。

`--memory-source markdown|database` 可以显式指定来源（开发与测试用）。

## 用示例数据试用（v0.3.0）

v0.4.0 的 `amai-mcp` 只有 `--client`、`--token-file`、`--hub-binary`，没有下面的 `--config`、`--store`、`--memory-source`。

`--config <路径>` 让 `amai-mcp` 使用另一份配置，`--store <目录>` 指定主数据库所在的目录，`--memory-source markdown` 指定读 Markdown。三者一起用，可以指向合成示例而不碰真实数据：

```bash
DIR=$(mktemp -d)
cp -R eval/samples/memory-preview "$DIR/memory"
cat > "$DIR/config.json" <<JSON
{"memory": {"root": "$DIR/memory"}, "mcp": {"enabled": true, "categories": ["general", "work", "goals", "daily"]}}
JSON
# 客户端配置中加上参数：
#   "args": ["--config", "<DIR>/config.json", "--store", "<DIR>/store", "--memory-source", "markdown"]
```

## 开发

- 对外 MCP 的实现在 Hub：`src/hub/internal/mcpserver`（六个记忆工具、按需分类、设备工具的参数与结果、Streamable HTTP，以及 `amai-hub mcp` 的 stdio 转发）；设备操控的授权、批准与转交在 `src/hub/internal/control`。`amai-mcp` 是 Swift 的转发程序：`src/node/macos/Sources/AmaiMCP/HubForwarding.swift`（找令牌与 `amai-hub`），入口 `src/node/macos/Sources/AmaiMCPServer/main.swift`。
- 测试：`scripts/test.sh go ./internal/mcpserver/...`、`scripts/test.sh swift AmaiMCPTests`。打包后的检查 `scripts/verify-bundle.sh` 在临时 Hub 上签发令牌，经包里的 `amai-mcp` 握手并列出只读工具。
- v0.3.0 的进程内实现（`AmaiMCPServer+Database.swift`、Markdown 来源的 `AmaiMemory/MemoryAPI.swift`）已随 Swift 后端删除。
