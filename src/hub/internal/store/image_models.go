package store

import (
	"encoding/hex"
	"errors"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 图像一侧的类型。对应 AmaiStore/ImageModels.swift。
//
// 与 Swift 的差别来自 Hub 的位置：图像由设备永久脱敏并编码之后上传，Hub 拿到的是文件字节与一份声明（ImageRef），
// 不是像素；读取交付的也是编码好的字节，不是内存里的位图。

// MARK: 写入

// 图像永久脱敏的状态（blob.redaction_state 的取值）。对应 RedactedImage.State。
const (
	// ImageRedactionNoneNeeded：检查过，没有需要遮挡的内容。
	ImageRedactionNoneNeeded = "none_needed"
	// ImageRedactionMasked：已涂黑。
	ImageRedactionMasked = "masked"
)

// maxPixelDigestBytes 是设备给的像素摘要的长度上限（Swift 写下的是 32 字节的 SHA-256）。
const maxPixelDigestBytes = 64

// ImageRef 是批次里对一张图像的引用（proto 的 ImageRef）：图像本体已经先经上传端点到达，这里是设备对它的声明。
//
// 主数据库只接受**声明了永久脱敏的版本与状态**的图像（不变式 28 在 Hub 上的形式）：未脱敏的数据不离开采集设备，
// Hub 无从复核像素，只能要求设备明确作出这句声明；没有声明的一律拒绝。对应 RedactedImage。
type ImageRef struct {
	// SHA256 是图像文件字节的 SHA-256（小写十六进制）：用它找到已上传的文件。
	SHA256 string
	// ContentType：image/heic | image/jpeg | image/png。
	ContentType string
	// Width、Height、Bytes 是设备声明的尺寸与字节数；不为 0 时必须与上传的文件一致。
	Width, Height int
	Bytes         int64
	// RedactionVersion：做这次脱敏的规则版本，必须大于 0。
	RedactionVersion int
	// RedactionRegions：涂黑了几处。只是数量；状态不是"已涂黑"时按 0 保存。
	RedactionRegions int
	// RedactionState：none_needed | masked。
	RedactionState string
	// PixelDigest：同屏去重用的像素摘要，由设备对已脱敏的像素计算，对 Hub 不透明，只在同一设备的同一个面内比较。
	// 为空表示设备没有给：这张图不参与去重。
	PixelDigest []byte
}

// imageUpload 是校验过的 ImageRef。
type imageUpload struct {
	sha256  string
	format  blob.Format
	ref     ImageRef
	regions int
}

func validateImageRef(ref ImageRef) (imageUpload, error) {
	format, ok := blob.FormatForContentType(ref.ContentType)
	if !ok {
		return imageUpload{}, domain.InvalidWrite("image content type is not supported")
	}
	if raw, err := hex.DecodeString(ref.SHA256); err != nil || len(raw) != 32 || hex.EncodeToString(raw) != ref.SHA256 {
		return imageUpload{}, domain.InvalidWrite("image sha256 must be 64 lowercase hex characters")
	}
	if ref.RedactionState != ImageRedactionNoneNeeded && ref.RedactionState != ImageRedactionMasked {
		return imageUpload{}, domain.InvalidWrite("image does not declare its redaction state")
	}
	if ref.RedactionVersion <= 0 {
		return imageUpload{}, domain.InvalidWrite("image does not declare its redaction version")
	}
	if ref.Width < 0 || ref.Height < 0 || ref.Bytes < 0 {
		return imageUpload{}, domain.InvalidWrite("image dimensions are negative")
	}
	if len(ref.PixelDigest) > maxPixelDigestBytes {
		return imageUpload{}, domain.InvalidWrite("image pixel digest is too long")
	}
	// 与 RedactedImage.alreadyRedacted 相同：只有"已涂黑"才有处数，且不为负。
	regions := 0
	if ref.RedactionState == ImageRedactionMasked {
		regions = max(0, ref.RedactionRegions)
	}
	return imageUpload{sha256: ref.SHA256, format: format, ref: ref, regions: regions}, nil
}

// StagedImage 是一张已上传、等待被批次引用的图像。
type StagedImage struct {
	SHA256        string
	ContentType   string
	Width, Height int
	Bytes         int
}

// ImageWithheldReason 是一张图像没有保存的原因。只有枚举值，不含任何内容。
type ImageWithheldReason string

const (
	// ImageWithheldUnlocatedSecret：有需要遮挡的内容，但不知道它在图上的位置。
	ImageWithheldUnlocatedSecret ImageWithheldReason = "unlocated_secret"
	// ImageWithheldMaskingFailed：涂黑这一步失败。
	ImageWithheldMaskingFailed ImageWithheldReason = "masking_failed"
	// ImageWithheldTextUnavailable：这张图没有可用的文字识别结果，无从判断上面有没有该遮的内容。
	ImageWithheldTextUnavailable ImageWithheldReason = "text_unavailable"
	// ImageWithheldEncodingFailed：编码或写文件失败。
	ImageWithheldEncodingFailed ImageWithheldReason = "encoding_failed"
	// ImageWithheldRescanRejected：规则升级后的回扫判定这张已存的图像不能保留。
	ImageWithheldRescanRejected ImageWithheldReason = "rescan_rejected"
)

// Valid 报告是不是已知的原因。原因来自设备的上报，只接受枚举里的值：这一列不能变成夹带内容的地方。
func (r ImageWithheldReason) Valid() bool {
	switch r {
	case ImageWithheldUnlocatedSecret, ImageWithheldMaskingFailed, ImageWithheldTextUnavailable,
		ImageWithheldEncodingFailed, ImageWithheldRescanRejected:
		return true
	}
	return false
}

// ImageAttachResult 是附图的结论。对应 ImageAttachOutcome 的各分支。
type ImageAttachResult int

const (
	// ImageStored：这张上传的图像转正成了一张新的已存图像。
	ImageStored ImageAttachResult = iota + 1
	// ImageReused：同屏去重——与这个面上一张已存的图像相同，复用它，上传的文件没有用上。
	ImageReused
	// ImageTombstoned：这条感知数据的时间落在用户已删除的时间段内，没有写入。
	ImageTombstoned
	// ImageObservationMissing：这条感知数据不存在（没写入过，或已被删除）。
	ImageObservationMissing
	// ImageAlreadyResolved：这条感知数据的图像已有结论（已保存、未保存或已过期），没有改动。
	ImageAlreadyResolved
	// ImageNotUploaded：引用的图像不在暂存里（没有上传过、已被别的引用用掉、或超时被清扫）。没有任何改动；
	// 设备重新上传之后可以再附一次。Swift 里没有这种情况：那里图像与调用在同一个进程里。
	ImageNotUploaded
)

// ImageAttachOutcome 是 AttachImage 的结果。
type ImageAttachOutcome struct {
	Result ImageAttachResult
	// BlobID：ImageStored / ImageReused 时的图像标识。
	BlobID int64
	// Bytes：ImageStored 时文件的字节数。
	Bytes int
	// State：ImageAlreadyResolved 时当前的 image_state。
	State string
}

// MARK: 读取

// ImageStatus 是读取一条感知数据的图像的结果种类。对应 ObservationImage 的三个分支。
type ImageStatus int

const (
	// ImageAvailable：可以提供。
	ImageAvailable ImageStatus = iota + 1
	// ImageDenied：这个主体不能取这张图（Denial 是原因）。
	ImageDenied
	// ImageUnavailable：没有可提供的图像（Unavailable 是原因）。
	ImageUnavailable
)

// ImageDenial 是拒绝的原因。取值与 Swift 的 ImageDenial 相同。
type ImageDenial string

const (
	// ImageDenialNotAuthorized：这个主体没有图像授权（图像外发需要独立授权，默认关闭）。
	ImageDenialNotAuthorized ImageDenial = "imagesNotAuthorized"
	// ImageDenialImageLevel：图像整体的等级（所在应用与窗口标题的等级）超出了主体的权限，或尚未分类。
	ImageDenialImageLevel ImageDenial = "imageLevel"
	// ImageDenialUnlocatedContent：有需要遮挡的内容块没有坐标。
	ImageDenialUnlocatedContent ImageDenial = "unlocatedContent"
	// ImageDenialIncompleteLayout：这份内容的坐标不完整，或文字因超出存储上限被截断：图上有定位不了的文字。
	ImageDenialIncompleteLayout ImageDenial = "incompleteLayout"
	// ImageDenialTextUnavailable：这张图没有文字识别结果：不知道上面有什么，不能提供给用户本人以外的主体。
	ImageDenialTextUnavailable ImageDenial = "textUnavailable"
	// ImageDenialMaskingFailed：涂黑这一步失败。
	ImageDenialMaskingFailed ImageDenial = "maskingFailed"
)

// ImageUnavailableReason 是没有图像可提供的原因。取值与 Swift 的 ImageUnavailable 相同。
type ImageUnavailableReason string

const (
	// ImageUnavailableNone：这条感知数据没有图像。
	ImageUnavailableNone ImageUnavailableReason = "none"
	// ImageUnavailableWithheld：永久脱敏没能完成，图像没有保存。只对用户本人如实报告；其他主体看到的是 none（不变式 24）。
	ImageUnavailableWithheld ImageUnavailableReason = "withheld"
	// ImageUnavailableExpired：超过图像保留期限，已删除。
	ImageUnavailableExpired ImageUnavailableReason = "expired"
	// ImageUnavailableFileMissing：数据库里有记录，文件不在了。SweepBlobs 会把这样的记录改成已过期。
	ImageUnavailableFileMissing ImageUnavailableReason = "fileMissing"
	// ImageUnavailableUnreadable：文件在，但读不出来（损坏、内容与记录的格式不符、超过解析的上限）。
	ImageUnavailableUnreadable ImageUnavailableReason = "unreadable"
)

// ObservationImage 是读取一条感知数据的图像的结果。
type ObservationImage struct {
	Status ImageStatus
	// 以下各项只在 ImageAvailable 时有值。
	// Data 是交付的图像字节。没有遮挡、没有缩小、读取方也能显示存储的格式时是落盘文件的原样字节（Format 是存储的格式）；否则是 JPEG。
	Data          []byte
	Format        blob.Format
	Width, Height int
	// Masked 是按这个访问主体的权限涂黑的区域数（0 表示没有涂）。
	Masked int
	// Disclosure 是这张图向主体披露的内容的隐私概况：图像整体（应用、标题）与没有被涂黑的内容块。
	// 派生数据的等级继承据此计算，与 ObservationDetail.Disclosure 是同一个口径。
	Disclosure Disclosure
	// Denial：ImageDenied 时的原因。
	Denial ImageDenial
	// Unavailable：ImageUnavailable 时的原因。
	Unavailable ImageUnavailableReason
}

// ContentType 返回交付的图像的媒体类型。
func (o ObservationImage) ContentType() string { return o.Format.ContentType() }

// ImageReadOptions 是读取图像的选项。
type ImageReadOptions struct {
	// MaxHeight：大于 0 时按这个高度等比缩小（在遮挡之后）；0 表示不缩小；负数是错误。
	MaxHeight int
	// Accepts：读取方能显示的格式，其中必须有 blob.JPEG；存储的格式不在里面时转成 JPEG。为空表示都能显示。
	Accepts []blob.Format
}

// ErrImageScalingFailed：缩小图像失败。对应 ImageStoreError.scalingFailed。
var ErrImageScalingFailed = errors.New("store: image scaling failed")

// ObservationFrame 是一段时间里保存了图像的一条感知数据（时间线的缩略图与关键帧用）。
// 只有标识与位置，图像本身仍经 ObservationImage 读取。应用名与标题按访问主体过滤：看不到时为 nil。
type ObservationFrame struct {
	ID          string
	Time        time.Time
	AppName     *string
	WindowTitle *string
	IsFocused   bool
}

// MARK: 生命周期

// ImagePurgeOutcome 是图像保留期到期清理的结果。
type ImagePurgeOutcome struct {
	// Observations：图像被置为已过期的感知数据数。
	Observations int
	// Images、Bytes：删除的图像数与它们的字节数。少于 Observations：去重后多条感知数据共用一张图，仍被期限内的数据引用的图不删。
	Images int
	Bytes  int64
	// FilesNotRemoved：行已删除、文件却没能删掉的数量（留在待删清单里，下一次清扫再试）。
	FilesNotRemoved int
}

// BlobSweepOptions 是清扫的两个期限。**零值取默认值**（零值的选项不能是最激进的那一种）；负数表示不设期限（只用于测试与手动维护）。
type BlobSweepOptions struct {
	// MinimumAge：没有记录的文件与临时文件，修改时间距 now 不到这么久的不动——它可能正在被写入，记录还没提交。默认 15 分钟。
	MinimumAge time.Duration
	// StagedMaxAge：已上传的图像等待被引用的最长时间，超过就删除。默认 24 小时。
	StagedMaxAge time.Duration
}

const (
	// DefaultSweepMinimumAge 与 Swift 的 sweepBlobs(minimumAge: 900) 相同。
	DefaultSweepMinimumAge = 15 * time.Minute
	// DefaultStagedMaxAge：设备先传图像、紧接着发引用它的批次，两者通常只隔几秒；一天的余量覆盖中途断线后的续传。
	DefaultStagedMaxAge = 24 * time.Hour
)

func (o BlobSweepOptions) resolved() (minimumAge, stagedMaxAge time.Duration) {
	minimumAge, stagedMaxAge = o.MinimumAge, o.StagedMaxAge
	if minimumAge == 0 {
		minimumAge = DefaultSweepMinimumAge
	}
	if stagedMaxAge == 0 {
		stagedMaxAge = DefaultStagedMaxAge
	}
	return max(minimumAge, 0), max(stagedMaxAge, 0)
}

// BlobSweepReport 是一次清扫的结果。对应 BlobSweepReport。
type BlobSweepReport struct {
	// OrphanFiles：没有任何记录引用的图像文件，已删除。
	OrphanFiles int
	// StaleTemporaryFiles：写到一半留下的临时文件，已删除。
	StaleTemporaryFiles int
	// TrashedFiles：待删清单里的文件（行已在此前的事务里删除），已删除。
	TrashedFiles int
	// MissingFiles：记录还在、文件却不存在的图像数；记录已删除。
	MissingFiles int
	// ExpiredObservations：因此被改成"已过期"的感知数据数。
	ExpiredObservations int
	// RecentFilesSkipped：太新、没有处理的无主文件与临时文件（可能正在写）。
	RecentFilesSkipped int
	// UnrecognizedEntries：图像目录里不是这里写的东西（名字不符合格式的文件与目录、符号链接）。**从不删除**，只计数。
	UnrecognizedEntries int
	// FailedRemovals：该删却没删掉的文件数。
	FailedRemovals int
	// ExpiredUploads：已上传、超过期限仍没有被任何批次引用的图像，已删除（Swift 里没有这一项）。
	ExpiredUploads int
	// RemovalPaused：备份进行中，待删清单这次没有处理（它们计在 FailedRemovals 里）。
	RemovalPaused bool
}

// ImageStatistics 是图像的容量统计。只有数量与字节数。对应 StoreStatistics 里图像的几项。
type ImageStatistics struct {
	// Images、ImageBytes：已存图像的数量与字节数。
	Images     int
	ImageBytes int64
	// ObservationsWithImage：有图像的感知数据数（去重后多条共用一张）。
	ObservationsWithImage int
	// WithheldImages、ExpiredImages：图像没有保存、已过期的感知数据数。
	WithheldImages int
	ExpiredImages  int
}

// SnapshotImageFile 是一个数据库快照引用的一个图像文件。
type SnapshotImageFile struct {
	// Path：相对图像目录的路径（blob.path）。
	Path string
	// Bytes：记录的字节数。
	Bytes int64
	// Format：记录的格式。
	Format string
}
