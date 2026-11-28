# 用 MCP 读取 Amai 的记忆

Amai 带有一个只读的 MCP Server `amai-mcp`（ADR-0008）。Claude Desktop、Atd、Claude Code 等支持 MCP 的 Agent 可以通过它搜索和读取你的记忆。它**默认关闭**。

## 能读到什么

| Tool | 参数 | 返回 | 需要的分区 |
|---|---|---|---|
| `search_memory` | `query`（关键词或一个简短的问题），`limit`（1–50，默认 10） | 最相关的条目，按相关度排序：分区、小节、内容、日期、来源日期、相关度 | 只搜索已开放的分区。MCP 进程里只做关键词检索，不加载向量模型 |
| `get_timeline` | `date`（`YYYY-MM-DD`、`today`、`yesterday`） | 当天的活动片段（起止时间、标题、摘要、置信度、低置信标记）、日终摘要、手写笔记 | `daily` |
| `get_memory` | `category`（general / work / health / finance / goals），`topic`（可选，小节名或项目名） | 按小节分组的条目（来源日期、结构化字段）、你手写的内容、可选的专题列表 | 对应分区 |

- 只读：不会修改、删除或新增任何记忆，也不触发整理。
- 不联网：`amai-mcp` 只读取本机的 Markdown 文件。
- 时间线和大多数条目是模型根据屏幕活动推断的，可能不准确。每条记忆带来源日期，可以用 `get_timeline` 查看当天的活动。
- 早期版本的输出带依据类型 `kind`，已移除（ADR-0009）。

## 屏幕感知数据（重构中，2026-11-27，ADR-0015）

除了记忆，`amai-mcp` 还可以让 Agent 检索屏幕上出现过的文字。这一层**默认对任何客户端都不开放**，需要按客户端单独授权。

| Tool | 参数 | 返回 |
|---|---|---|
| `search_observations` | `query`（关键词）、`from` / `to`（ISO 8601）、`app`、`window_title`、`limit` | 符合条件的感知数据：标识、首次与末次时间、出现次数、应用、窗口标题、摘录、是否有内容被略去 |
| `get_observation` | `id` | 一条感知数据的内容块（每块带稳定标识与隐私等级）、时间、应用、窗口标题 |

- **按客户端授权**：在 Agent 的 MCP 配置里给 `amai-mcp` 加参数 `--client <名称>`（例如 `--client claude-desktop`），然后授权这个名称：

  ```bash
  amai-store grant --principal mcp:claude-desktop --scope observation --level 1
  amai-store grants          # 查看
  amai-store revoke --principal mcp:claude-desktop --scope observation
  ```

  没有授权的客户端调用这两个工具会被拒绝。授权立即生效。目前只能用命令行授权，设置界面尚未实现。
- **按内容块过滤**：每一行屏幕文字有自己的隐私等级。客户端只读得到**已经分类**、且等级不超过授权上限的内容；同一张截图里更敏感的行、尚未分类的行不会返回，被略去时结果里会标明 `partial`。L3 与 L4 的内容任何客户端都读不到；L2 需要加 `--confirm-sensitive`。
- 屏幕文字刚入库时没有 L0–L3 的等级：记忆生成读到的内容会被分类，客户端检索命中未分类内容时也会先分类（见下一节）；你也可以手动设定。
- 客户端名称是启动参数给的，由客户端自报：它约束的是守规矩的客户端，不防本机上能直接读取数据库文件的程序。
- 仍然受下面的总开关 `mcp.enabled` 控制。

### 未分类内容的按需分类（2026-11-27，已实现，未在真实客户端上验证）

客户端检索或读取屏幕文字时，如果命中了还没有隐私等级的内容，`amai-mcp` 会先用 Amai「记忆整理」所选的云端模型把这些内容分好（写回主数据库），再按客户端的授权上限交付。

- 只有你已经在 Amai 里确认过这个云端模型的发送范围（记忆生成的授权）时才会调用；否则不调用，这些内容继续不可见。
- 分类失败、超时或不完整的内容不会交付。
- 选的是本机模型时不分类（目前没有合格的本地分类器）；ChatGPT 订阅不在 `amai-mcp` 里使用。
- `amai-mcp` 因此需要写主数据库（只写分类结果与一条只有数量的记录，不迁移数据库）；用 API Key 时会读取钥匙串，系统可能会询问是否允许。
- `amai-store privacy-class-stats` 查看触发次数、延迟、token 与失败率。
- 分什么：带关键词的 `search_observations` 只分命中关键词的块与相邻 2 块（结果能否交付取决于命中的块，摘录以它为中心）；不带关键词的检索每个窗口最多分 40 块；`get_observation` 每个窗口最多分 120 块，其余的下次请求继续分，在那之前结果标为 partial（未分类部分不交付）。
- 实测（2026-11-28，真实数据库的快照副本，Sonnet，测试客户端授权 L1）：命中尚未分类的内容时，关键词检索 3–13 秒、时间范围检索约 10 秒；分好之后再读不再等待。覆盖率（本机规则分类器、60 个随机词）：下游拿到用户本人结果的 98.7%，没拿到的是 L3 等授权之外的内容。

### 活动记录与长期记忆从主数据库读取（2026-11-28 随正式切换启用）

以主数据库为真相（重构 P6，2026-11-28 已切换）之后，`search_memory`、`get_timeline`、`get_memory` 三个工具名称与返回结构不变，但改为从主数据库读取，权限也改由主数据库按客户端判断：

- 授权范围是 `activity`（时间线与当天的笔记）和 `memory:<分区>`（每个分区单独授权），与上面的 `observation` 相同的命令授权。那时 `mcp.categories` 不再起作用。
- 每条活动、记忆、笔记有自己的隐私等级，客户端只读得到已分类、且不超过授权上限的条目；没有授权的范围直接拒绝。
- 结果多了稳定标识 `id`；新增 `get_evidence`（`kind`: `memory` / `activity`，`id`）列出一条记忆或活动的来源：活动（用 `get_timeline` 读）与感知数据（用 `get_observation` 读）。来源只列到已授权的范围为止。
- `search_memory` 的结果不再带 `file` 与 `score`，多了 `kind`（`memory` / `activity`）。

`amai-mcp` 缺省跟随数据库里的真相标记：切换之前读 Markdown，之后读主数据库；`--memory-source markdown|database` 可以显式指定。下面"旧授权的迁移"还没有实现：切换时 `mcp.enabled = false`，按换算规则不需要写任何授权；以后启用 MCP 时，要在「隐私」设置里给客户端授权，`mcp.categories` 在主数据库来源下不起作用。

### 切换时旧授权的迁移（方案，**待用户确认**，尚未实现）

`mcp.categories` 是"Markdown 来源下所有客户端共用的分区开关"；主数据库来源下的权限是"每个客户端、每个范围一条授权记录，带等级上限"（`access_grant`，ADR-0015）。两者的语义不同，切换（重构 P6，§9 第 5 步）时按下面的方案换算。这属于隐私边界的变更，执行前要你确认。

**换算规则**

| 旧设置 | 新授权（主体 `external:mcp:<客户端>`） | 说明 |
|---|---|---|
| `mcp.enabled = false` | 不写任何授权 | 总开关保持原样，继续生效 |
| `categories` 含 `general` / `work` / `goals` / `health` / `finance` | 每个分区一条 `memory:<分区>`，上限 **L1** | 与 Markdown 时代"开放的分区整份可读"相比是收紧：L2 的条目、未分类的条目不再返回 |
| `categories` 含 `daily` | `activity`，上限 **L1** | 时间线、日终摘要与当天笔记都在这个范围（笔记靠 `note.origin` 区分） |
| `social` | 不自动授予 | 旧配置里没有这个分区（`MemoryCategory` 没有 social），新分区一律默认关闭 |
| （无对应） | `observation` 不授予 | 屏幕文字从来不在旧的开放范围里，必须另行授权 |

- **客户端**：旧开关不区分客户端。换算对象 = 切换时已知的客户端名：已经有任何授权记录的 `external:mcp:*` 主体，加上缺省的 `default`（没加 `--client` 的连接）。之后新加的客户端从零授权开始。
- **默认上限 L1**（`PrivacyLevel.defaultExternalCeiling`）。**L2 不随迁移授予**：L2 需要额外确认（`sensitive_confirmed`），迁移不能替你确认；想让某个客户端读 L2，切换后在「隐私」设置里逐个范围确认。
- **未分类不开放**：切换时没有被模型或你分类过的条目对下游不可见，与等级上限无关。迁移后客户端可能读到的比 Markdown 时代少，这是预期结果；迁移界面会给出"按旧设置可读、按新规则暂不可读"的条数，让你决定是否先补分类。
- 已有的授权记录（你在命令行或设置里加过的）**不被覆盖**：只补缺，不降不升。

**确认的界面**（切换向导里的一步）

1. 列出每个客户端将得到的授权：范围、上限、是否含图像（一律否）。
2. 显示每个范围的条目数：可读 / 因等级超限不可读 / 因未分类不可读。
3. 选项：按此迁移；不迁移（切换后所有客户端没有任何授权，需要逐个重新授权）；取消切换。
4. 确认后在一个事务里写入授权，并在主数据库记下一条迁移记录（写入了哪些主体与范围），供回滚使用。

**回滚**

- 切换的回滚（§9 第 6 步，回到 Markdown 来源）时，`mcp.categories` 原样还在、重新生效——迁移从不修改或删除 `config.json` 的 `mcp` 段。
- 迁移写下的授权按迁移记录逐条撤销（只撤销迁移写的，不动你之后手动加的）；也可以在「隐私」设置里随时撤销任何一条。
- 迁移本身幂等：中断后重跑只补缺。

## 启用

编辑 `~/Library/Application Support/Amai/config.json` 中的 `mcp` 段（Amai 启动后会自动写入默认值）：

```json
"mcp" : {
  "enabled" : true,
  "categories" : ["general", "work", "goals"]
}
```

- `enabled`：默认 `false`。为 `false`、或配置文件缺失、无法解析时，所有调用都被拒绝。
- `categories`：可读的分区。默认只有 `general`、`work`、`goals`；要让 Agent 读取时间线，加入 `daily`；`health`、`finance` 同理。
- 修改后**立即生效**（每次调用都重新读取配置），不需要重启 Amai 或 Agent。随时把 `enabled` 改回 `false` 即可停止访问。

> **注意**：Agent 读到的记忆会作为上下文发送给它所使用的模型服务（例如 Anthropic、OpenAI）。这部分外发不受 Amai 控制。只开放你愿意让该 Agent 使用的分区。`general` 中可能包含其他分区的高层概括。

## 接入

下面的路径假设 Amai 位于 `/Applications/Amai.app`。开发构建位于 `<仓库>/.build/Amai.app`，请相应替换。

### Claude Desktop

编辑 `~/Library/Application Support/Claude/claude_desktop_config.json`，然后完全退出并重新打开 Claude Desktop：

```json
{
  "mcpServers": {
    "amai": {
      "command": "/Applications/Amai.app/Contents/MacOS/amai-mcp"
    }
  }
}
```

连接日志位于 `~/Library/Logs/Claude/mcp-server-amai.log`。

### Atd

在 Atd 的设置中添加 MCP 服务器：

- 传输：stdio
- 命令：`/Applications/Amai.app/Contents/MacOS/amai-mcp`
- 参数、环境变量、工作目录：留空

Atd 首次启动 stdio 服务器时会请求你批准，批准后即可在任务中使用。三个 Tool 都标注为只读，可以设置为自动批准。

### Claude Code

```bash
claude mcp add amai -- /Applications/Amai.app/Contents/MacOS/amai-mcp
```

### 其他客户端

任何支持 stdio 的 MCP 客户端都可以：命令是 `amai-mcp`，不需要参数。

## 用示例数据试用

`--config <路径>` 让 `amai-mcp` 使用另一份配置，可以指向合成示例，不碰真实记忆：

```bash
DIR=$(mktemp -d)
cp -R samples/memory-preview "$DIR/memory"
cat > "$DIR/config.json" <<EOF
{"memory": {"root": "$DIR/memory"}, "mcp": {"enabled": true, "categories": ["general", "work", "goals", "daily"]}}
EOF
# 客户端配置中加上参数：
#   "args": ["--config", "<DIR>/config.json"]
```

## 开发

- 接口实现：`Sources/AmaiMemory/MemoryAPI.swift`（App 内部与 MCP 共用）；MCP 适配：`Sources/AmaiMCP/`；入口：`Sources/AmaiMCPServer/main.swift`。
- 测试：`swift build --product amai-mcp && swift test --filter "MemoryAPITests|AmaiMCPServerTests"`。其中一个测试以子进程方式启动构建出的 `amai-mcp`，经 stdio 完整走一遍握手与调用。
