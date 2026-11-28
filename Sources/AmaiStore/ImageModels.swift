import AmaiCore
import CoreGraphics
import Foundation

// MARK: - 写入

/// 一张**已经过永久脱敏**的图像——主数据库只接受这个类型（方案 §4.10，ADR-0015）。
///
/// 没有公开的构造器：唯一的入口是 `alreadyRedacted(_:state:version:maskedRegions:)`，名字就是调用方作出的声明。
/// 正式路径由 `AmaiBridge.PermanentRedaction.prepareForStorage` 产出；
/// 代码审查时，除它之外任何出现 `alreadyRedacted(` 的地方都值得停下来看一眼：那里有人绕过了脱敏。
public struct RedactedImage: Sendable {
    public enum State: String, Sendable, Equatable {
        /// 检查过，没有需要遮挡的内容。
        case noneNeeded = "none_needed"
        /// 已涂黑。
        case masked
    }

    public let image: CGImage
    public let state: State
    /// 做这次脱敏的规则版本。规则升级后，存储按它找出需要回扫补遮挡的旧图像。
    public let redactionVersion: Int
    /// 涂黑了几处。只是数量。
    public let maskedRegions: Int

    private init(image: CGImage, state: State, redactionVersion: Int, maskedRegions: Int) {
        self.image = image
        self.state = state
        self.redactionVersion = redactionVersion
        self.maskedRegions = maskedRegions
    }

    /// 声明这张图已经做完永久脱敏。**调用者对这句话负责**：传进来的像素会原样落盘。
    public static func alreadyRedacted(_ image: CGImage, state: State, version: Int, maskedRegions: Int = 0) -> RedactedImage {
        RedactedImage(image: image, state: state, redactionVersion: version, maskedRegions: state == .masked ? max(0, maskedRegions) : 0)
    }
}

/// 一张图像没有保存的原因。只有枚举值，不含任何内容。
public enum ImageWithheldReason: String, Sendable, Equatable, CaseIterable {
    /// 有需要遮挡的内容，但不知道它在图上的位置。
    case unlocatedSecret = "unlocated_secret"
    /// 涂黑这一步失败。
    case maskingFailed = "masking_failed"
    /// 这张图没有可用的文字识别结果，无从判断上面有没有该遮的内容。
    case textUnavailable = "text_unavailable"
    /// 编码或写文件失败。
    case encodingFailed = "encoding_failed"
    /// 规则升级后的回扫判定这张已存的图像不能保留。
    case rescanRejected = "rescan_rejected"
}

public enum ImageAttachOutcome: Sendable, Equatable {
    /// 写了一个新文件。
    case stored(blobId: Int64, bytes: Int)
    /// 同屏去重：与这个面上一张已存的图像相同，复用它，没有写文件。
    case reused(blobId: Int64)
    /// 这条感知数据的时间落在用户已删除的时间段内，没有写入。
    case tombstoned
    /// 这条感知数据不存在（没写入过，或已被删除）。
    case observationMissing
    /// 这条感知数据的图像已有结论（已保存、未保存或已过期），没有改动。值是当前的 `image_state`。
    case alreadyResolved(state: String)
    /// 这个数据库没有存放图像的目录（内存数据库）。
    case noBlobStore
}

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

// MARK: - 生命周期

public struct ImagePurgeOutcome: Sendable, Equatable {
    /// 图像被置为已过期的感知数据数。
    public var observations = 0
    /// 删除的图像数与它们的字节数。少于 `observations`：去重后多条感知数据共用一张图，仍被期限内的数据引用的图不删。
    public var images = 0
    public var bytes: Int64 = 0
    /// 行已删除、文件却没能删掉的数量（留在待删清单里，下一次清扫再试）。
    public var filesNotRemoved = 0

    public init() {}
}

public struct BlobSweepReport: Sendable, Equatable {
    /// 没有任何记录引用的图像文件，已删除。
    public var orphanFiles = 0
    /// 写到一半留下的临时文件，已删除。
    public var staleTemporaryFiles = 0
    /// 待删清单里的文件（行已在此前的事务里删除），已删除。
    public var trashedFiles = 0
    /// 记录还在、文件却不存在的图像数；记录已删除。
    public var missingFiles = 0
    /// 因此被改成"已过期"的感知数据数。
    public var expiredObservations = 0
    /// 太新、没有处理的无主文件与临时文件（可能正在写）。
    public var recentFilesSkipped = 0
    /// 图像目录里不是这里写的东西（名字不符合格式的文件与目录、符号链接）。**从不删除**，只计数。
    public var unrecognizedEntries = 0
    /// 该删却没删掉的文件数。
    public var failedRemovals = 0

    public init() {}
}

/// 一张已存图像的元数据，供规则升级后的回扫使用。
public struct StoredImageInfo: Sendable, Equatable, Identifiable {
    /// 稳定的图像标识（`blob.id`），不复用。
    public let id: Int64
    public let width: Int
    public let height: Int
    public let bytes: Int
    public let format: String
    public let redactionState: RedactedImage.State
    public let redactionVersion: Int
    public let firstSeen: Date
}

public enum ImageReplaceOutcome: Sendable, Equatable {
    /// 文件已换成新的；旧文件已删除。
    case replaced(bytes: Int)
    /// 新图像与已存的逐像素相同：只更新了脱敏版本，没有写文件。
    case versionUpdated
    /// 这张图像已不存在（被删除或过期）。
    case imageMissing
    /// 给出的图像的脱敏版本比已存的还旧，拒绝替换。
    case staleVersion
    case noBlobStore
}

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
