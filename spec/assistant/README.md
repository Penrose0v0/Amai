# spec/assistant

内置助手后端（Swift `Sources/AmaiAssistant` 中不碰数据库的部分与 `MemoryHybridSearch` 的纯函数）的参照向量。
Go 侧 `host/internal/assistant/vectors_test.go` 与 `host/internal/retrieval/vectors_test.go` 逐字节 / 逐值比较。

重新生成（输入全部写在 `gen/main.swift` 里，固定种子，重跑结果逐字节相同）：

    spec/assistant/gen/build.sh <构建目录>
    <构建目录>/assistantref spec/assistant

| 文件 | 内容 |
|---|---|
| strings.json | 固定的 system 提示词（三种语言 × 有无记忆）、截图说明、屏幕文字标题、各项上限与默认参数 |
| text.jsonl | 字形簇计数、token 估算、归一化、对话标题、截断、换行替换、屏幕文字相似度 |
| dates.jsonl | `DateMentions.parse`：中英日问题 × 多个"今天" × 四个时区 |
| hybrid.jsonl | 混合检索的融合与选取、关键词得分、向量校准、时间衰减、BM25 折算、MMR |
| context.jsonl | `ContextBuilder` 的上下文块、完整 user 消息、问题的闸门处理 |
| recall.jsonl | `MemoryRecall.recall`（假的记忆来源）：记忆块文字、来源、键、日期 |
| session.jsonl | `AssistantSession` 多轮对话：发给模型的完整请求与预填充请求、每轮事件 |

浮点数写成 IEEE 754 位模式的十进制字符串。
