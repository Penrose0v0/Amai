import AmaiCore
import CoreGraphics
import Foundation

// MARK: - 错误

public enum ImageStoreError: Error, Equatable, Sendable {
    /// 算不出图像的内容哈希（图像尺寸异常）。
    case hashingFailed
    /// HEIC 编码失败。不改存别的格式。
    case encodingFailed
    /// 缩小图像失败。
    case scalingFailed
    /// 文件操作失败。只有操作名与 errno，没有路径。
    case io(operation: String, code: Int32)
}

// MARK: - 读取

/// 读取一条感知数据的图像的结果。
public enum ObservationImage: Sendable {
    /// 可以提供。`masked` 是按这个访问主体的权限涂黑的区域数（0 表示落盘的图像原样返回）。
    /// `disclosure` 是这张图向主体披露的内容的隐私概况：图像整体（应用、标题）与没有被涂黑的内容块。
    /// 派生数据的等级继承据此计算（方案 §4.9），与 `ObservationDetail.disclosure` 是同一个口径。
    case image(CGImage, masked: Int, disclosure: Disclosure)
    /// 这个主体不能取这张图。
    case denied(ImageDenial)
    /// 没有可提供的图像。
    case unavailable(ImageUnavailable)
}

public enum ImageDenial: String, Sendable, Equatable {
    /// 这个主体没有图像授权（图像外发需要独立授权，默认关闭）。
    case imagesNotAuthorized
    /// 图像整体的等级（所在应用与窗口标题的等级）超出了主体的权限，或尚未分类。
    case imageLevel
    /// 有需要遮挡的内容块没有坐标。
    case unlocatedContent
    /// 这份内容的坐标不完整，或文字因超出存储上限被截断：图上有定位不了的文字。
    case incompleteLayout
    /// 这张图没有文字识别结果：不知道上面有什么，不能提供给用户本人以外的主体。
    case textUnavailable
    /// 涂黑这一步失败。
    case maskingFailed
}

public enum ImageUnavailable: String, Sendable, Equatable {
    /// 这条感知数据没有图像。
    case none
    /// 永久脱敏没能完成，图像没有保存。只对用户本人如实报告；其他主体看到的是 `none`。
    case withheld
    /// 超过图像保留期限，已删除。
    case expired
    /// 数据库里有记录，文件不在了。`sweepBlobs()` 会把这样的记录改成已过期。
    case fileMissing
    /// 文件在，但解码不出来（损坏，或内容与记录的格式不符）。
    case unreadable
}

// MARK: - 时间线

/// 一段时间里保存了图像的一条感知数据（时间线的缩略图与关键帧用）。只有标识与位置，图像本身仍经 `observationImage(id:as:)` 读取。
/// 应用名与标题按访问主体过滤：看不到时为 nil。
public struct ObservationFrame: Sendable, Equatable, Identifiable {
    public let id: String
    public let time: Date
    public let appName: String?
    public let windowTitle: String?
    public let isFocused: Bool

    public init(id: String, time: Date, appName: String?, windowTitle: String?, isFocused: Bool) {
        self.id = id
        self.time = time
        self.appName = appName
        self.windowTitle = windowTitle
        self.isFocused = isFocused
    }
}
