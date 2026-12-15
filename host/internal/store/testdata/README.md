# 测试 fixture

两份由 `amai-agent synth` 生成的**合成**数据库（GRDB 创建，迁移 v1–v7），gzip 压缩。只含合成内容，没有任何真实用户数据。
用作"接管 Swift 时代的数据库"测试的输入。

| 文件 | 生成命令 | 内容 |
|---|---|---|
| `grdb-attribution-window.sqlite.gz` | `amai-agent synth --store <新目录> --scenario attribution --variant window` | 40 次采集、60 条窗口级感知数据、132 个内容块、4 个上下文 |
| `grdb-people.sqlite.gz` | `amai-agent synth --store <新目录> --scenario people` | 15 条记忆，没有感知数据 |

生成之后取目录里的 `amai.sqlite`（WAL 为空）用 `gzip -9 -n` 压缩。

`swift-search-golden.txt` 是现有的 Swift 工具 `amai-store search` 在 `grdb-attribution-window` 的副本上跑一组查询的原始输出
（生成脚本 `swift-search-golden.sh`）。
Go 的检索与它逐条对照：条目、顺序、合并次数、应用、标题与摘录。

`overview/` 是感知概览的跨实现差分核对（`overview_golden_test.go`）：五份合成数据库（`amai-agent synth` 的四种场景，
与 Benchmark 的 workday 场景经真实管线写成的一份），以及 Swift 的 `amai-store overview --cases` 在它们上面的输出
（每份 130–166 组时间范围 × 预算 × 访问主体 × 时区）。生成方法与数据库里的授权、隐私等级见 `overview/generate.sh`。
