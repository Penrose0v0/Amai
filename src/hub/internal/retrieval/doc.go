// Package retrieval 是个人记忆的检索索引与混合检索：把主数据库里的长期记忆与活动同步成可检索的小块，
// 关键词（BM25）与向量两路检索、加权融合、时间衰减与去重（MMR），以及用户删除之后对索引的清理。
//
// 对应 Swift 的 Sources/AmaiMemory/MemoryIndex.swift（数据库来源用到的部分：syncRecords、removeRecords、
// scrubDeletedContent）、MemoryHybridSearch.swift、MemorySearchText.swift 里的哈希与向量文本，
// 以及 Sources/AmaiAssistant/RecallIndexCleaner.swift。算法与参数逐值照搬（ADR-0011），不做优化。
//
// 索引是**可重建的缓存**，存放在主数据库之外的独立文件里（store.RecallIndex；只有 store 包导入数据库驱动）。
// 它里面有为按需分类准备的未分类候选，所以这个包对外的检索结果（ChunkHit）**不带正文**：
// 调用方只能拿到记录的标识与得分，必须按标识回主数据库、以访问主体重新读取，才能得到可以交给模型的文字。
//
// 日志（log/slog）只有数量与错误的类型名，不含任何内容。
package retrieval
