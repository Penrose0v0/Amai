import os

/// 日志约定（docs/architecture.md §2.5）：
/// - subsystem 按实例固定（正式安装 `com.amai.app`，开发变体 `com.amai.app.dev`，见 `AmaiInstance`），category 为模块名；
/// - **只记录计数、耗时、状态、错误**；OCR 文本、转录文本、窗口标题、
///   记忆内容等任何内容字段一律不得进入日志。
public enum AmaiLog {
    public static let subsystem = AmaiInstance.current.logSubsystem

    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: subsystem, category: category)
    }
}
