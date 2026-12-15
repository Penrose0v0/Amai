import Foundation

// 导出报告的逐字段构造（`restored`）（`package`：只给本仓库的其他 target 用）。阶段 4 的读路径在 Client 上落盘 Host 渲染的导出，
// 报告沿用同一批类型交给不变的界面代码（host-client-architecture §8.7）。

extension ExportReport.Conflict {
    package static func restored(path: String, reason: Reason, pending: URL?) -> Self {
        Self(path: path, reason: reason, pending: pending)
    }
}

extension ExportReport.Replacement {
    package static func restored(path: String, userCopy: URL) -> Self {
        Self(path: path, userCopy: userCopy)
    }
}

extension JSONExportReport {
    package static func restored(file: URL, memories: Int, activities: Int, notes: Int, bytes: Int) -> Self {
        Self(file: file, memories: memories, activities: activities, notes: notes, bytes: bytes)
    }
}
