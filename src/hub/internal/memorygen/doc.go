// Package memorygen 是记忆生成：把感知数据变成活动记录与长期记忆（ADR-0013）。
//
// 对应 Swift 的 Sources/AmaiMemoryAgent。迁移的原则是**不改算法**：提示词、工具的名称 / 说明 / 参数 schema、
// 写入校验的每条规则与拒绝说明、MemoryPolicy 的阈值、计划的判断顺序都与 Swift 逐字节 / 逐值一致，
// 一致性由 testdata/spec/memorygen 下的参照向量（Swift 实现生成）与移植过来的测试保证。
//
// 组成：
//   - 纯逻辑：Policy 与小节表（policy.go）、文字度量与措辞模式（text.go）、证据引用（evidence.go）、Planner（planner.go）。
//   - 写入校验：Writer（writer*.go），位于写入工具与存储层之间，一次运行一个实例。
//   - 工具：21 个（tools_*.go），建在 agent.NewTool 上；目录的顺序在 catalog.go。
//   - 提示词：prompts.go。
//   - 一次运行：Task（task.go）；无模型时的占位时间线：FallbackTimeline（fallback.go）；调度：Scheduler（scheduler*.go）；
//     按模型配置选执行器：EngineFactory（engine.go）。
//   - 按 Host–Client 架构重新设计、与 Swift 有差别的部分（各自在文件开头写明 Swift 怎样 / Go 怎样 / 差别）：
//     入库水位（scheduler_watermark.go）、晚到数据的补做（scheduler_regen.go，临时行为）、能否做重活（scheduler_gate.go）、
//     系统睡眠的检测（scheduler_sleep*.go）、失败退避的持久化（scheduler_backoff.go）、"一天"的时区与互斥（scheduler.go）。
//
// 日志（log/slog）只有结构信息：模式、状态、数量、拒绝代码、错误的类型名。文字内容不进日志。
package memorygen
