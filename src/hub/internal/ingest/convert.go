package ingest

import (
	"encoding/hex"
	"math"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/overview"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// 上限。文字的三项照 Swift 的 ObservationBridge（Sources/AmaiBridge/ObservationBridge.swift）：
// Node 的封装已经按它们截断，超出的说明 Node 的封装有问题，整条记录永久拒绝。
const (
	// MaxTextBytes：一个面的识别文字（各块的 UTF-8 字节数之和）。
	MaxTextBytes = 512 * 1024
	// MaxAXTextBytes、MaxAXBlocks：一个面的辅助功能文字与节点数。
	MaxAXTextBytes = 128 * 1024
	MaxAXBlocks    = 2000

	// MaxTextBlocks：一个面的识别文字的块数（一行一个块；512 KB 的文字不会超过它）。
	MaxTextBlocks = 20000
	// MaxSurfaces：一个批次的面数。
	MaxSurfaces = 256
	// MaxDisplays：一个批次的显示器数。
	MaxDisplays = 64
	// MaxRecordsPerRequest：一次 Submit 的记录数。
	MaxRecordsPerRequest = 500
	// MaxTitleBytes、MaxNameBytes、MaxDetailBytes：窗口标题、应用名与标识、触发的说明。
	MaxTitleBytes  = 8 * 1024
	MaxNameBytes   = 1024
	MaxDetailBytes = 4 * 1024
	// MaxGapSpan：一次缺口声明能占用的序号个数。
	MaxGapSpan = int64(1) << 40

	// deviceHeldRawRef 是待事后识别的感知数据在 deferred_ocr.raw_ref 里的取值：补做所需的画面留在设备上，
	// Hub 只知道"还在等"（docs/host-client-architecture.md §5.3）。
	deviceHeldRawRef = "device"
)

// 永久拒绝的原因类别。只有类别，不含任何内容。
const (
	reasonEmptyRecord         = "empty_record"
	reasonSeqInvalid          = "seq_invalid"
	reasonBatchID             = "batch_id_format"
	reasonSurfaceID           = "surface_id_format"
	reasonSurfaceIDRepeated   = "surface_id_repeated"
	reasonSurfaceIDConflict   = "surface_id_conflict"
	reasonSurfaceNotOwned     = "surface_not_owned"
	reasonSurfaceGone         = "surface_gone"
	reasonTimeMissing         = "time_missing"
	reasonTimeZone            = "time_zone_format"
	reasonTrigger             = "trigger_invalid"
	reasonIdle                = "idle_seconds_invalid"
	reasonSkipWithSurfaces    = "skip_with_surfaces"
	reasonSkipReason          = "skip_reason_format"
	reasonTooManySurfaces     = "too_many_surfaces"
	reasonTooManyDisplays     = "too_many_displays"
	reasonScope               = "scope_invalid"
	reasonModality            = "modality_unsupported"
	reasonAppIdentity         = "app_identity_too_long"
	reasonTitleTooLong        = "title_too_long"
	reasonInvalidUTF8         = "text_not_utf8"
	reasonTextState           = "text_state_invalid"
	reasonTextTooLarge        = "text_too_large"
	reasonTextBlocks          = "text_too_many_blocks"
	reasonAXState             = "accessibility_state_invalid"
	reasonAXTooLarge          = "accessibility_too_large"
	reasonAXBlocks            = "accessibility_too_many_blocks"
	reasonAXFocus             = "accessibility_focus_invalid"
	reasonBox                 = "box_invalid"
	reasonConfidence          = "confidence_invalid"
	reasonGeometry            = "geometry_invalid"
	reasonContentHash         = "content_hash_format"
	reasonImageRef            = "image_ref_invalid"
	reasonImageContentType    = "image_content_type_unsupported"
	reasonImageWithheldReason = "image_withheld_reason_format"
	reasonRedactionOld        = "redaction_version_too_old"
	reasonRedactionMissing    = "redaction_version_missing"
	reasonL4Version           = "l4_rules_version_format"
	reasonGapRange            = "gap_range_invalid"
	reasonGapTime             = "gap_time_invalid"
	reasonGapReason           = "gap_reason_format"
	reasonInvalidWrite        = "invalid_write"
	// 稍后重试的原因。
	reasonHubUpgradeRequired = "host_upgrade_required"
	reasonMissingBlobs       = "missing_blobs"
	reasonUnknownContent     = "unknown_content_hashes"
	reasonHubUnavailable     = "host_unavailable"
	reasonAwaitingBatch      = "awaiting_batch"
)

var (
	uuidPattern     = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	streamIDPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,128}$`)
	tokenPattern    = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,64}$`)
	timeZonePattern = regexp.MustCompile(`^[A-Za-z0-9._+/-]{0,64}$`)
	contentHashHex  = regexp.MustCompile(`^[0-9a-f]{32}$`)
	l4VersionFormat = regexp.MustCompile(`^rules-([0-9]{1,6})$`)
)

// rejection 是一次永久拒绝：原因类别。
type rejection struct{ reason string }

func reject(reason string) *rejection { return &rejection{reason: reason} }

// l4RulesNumber 取出 "rules-N" 里的 N。
func l4RulesNumber(version string) (int, bool) {
	m := l4VersionFormat.FindStringSubmatch(version)
	if m == nil {
		return 0, false
	}
	n, err := strconv.Atoi(m[1])
	return n, err == nil
}

// surfaceImage 是一个面的图像部分：写入之后再处理。
type surfaceImage struct {
	surfaceID string
	// ref 在设备上传了图像时有值；withheld 在设备决定不保存时有值。
	ref      *store.ImageRef
	withheld string
}

// convertedBatch 是校验并转换之后的批次。
type convertedBatch struct {
	batch  store.SealedBatch
	images []surfaceImage
	// surfaceIDs：各面的标识（已规范化），与 batch.Capture.Observations 一一对应。
	surfaceIDs []string
	// resealed：Hub 的复检发现并补做了脱敏的处数（Node 的封装有缺陷）。
	resealed int
}

func validTimestamp(ts *timestamppb.Timestamp) bool {
	return ts != nil && ts.CheckValid() == nil && (ts.Seconds != 0 || ts.Nanos != 0)
}

func finite(values ...float64) bool {
	for _, v := range values {
		if math.IsNaN(v) || math.IsInf(v, 0) {
			return false
		}
	}
	return true
}

func optionalString(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// stateWithReason 拼出 "state:reason"；没有原因时只有 state。
func stateWithReason(state, reason string) (string, bool) {
	if reason == "" {
		return state, true
	}
	if !tokenPattern.MatchString(reason) {
		return "", false
	}
	return state + ":" + reason, true
}

// convertBatch 校验一个已封装的批次并转换成存储层的写入类型。
//
// 这里不信任消息体里的任何身份：设备由 ref 给出（来自连接的认证）。
// 规则版本的两条检查（脱敏版本太旧、L4 规则比 Hub 新）由调用方在这之前完成。
func convertBatch(msg *amaiv1.SealedBatch, ref store.StreamRef, receivedAt time.Time) (*convertedBatch, *rejection) {
	if !uuidPattern.MatchString(msg.GetBatchId()) {
		return nil, reject(reasonBatchID)
	}
	deviceTime := msg.GetTime()
	if !validTimestamp(deviceTime.GetWallTime()) {
		return nil, reject(reasonTimeMissing)
	}
	if !timeZonePattern.MatchString(deviceTime.GetTimeZone()) {
		return nil, reject(reasonTimeZone)
	}
	switch msg.GetModality() {
	case amaiv1.SealedBatch_MODALITY_UNSPECIFIED, amaiv1.SealedBatch_MODALITY_SCREEN:
	default:
		return nil, reject(reasonModality)
	}
	trigger := msg.GetTrigger()
	if !tokenPattern.MatchString(trigger.GetKind()) || len(trigger.GetDetail()) > MaxDetailBytes || !utf8.ValidString(trigger.GetDetail()) {
		return nil, reject(reasonTrigger)
	}
	for _, idle := range []*float64{msg.IdleSeconds, msg.KeyIdleSeconds} {
		if idle != nil && (!finite(*idle) || *idle < 0) {
			return nil, reject(reasonIdle)
		}
	}
	if len(msg.GetSurfaces()) > MaxSurfaces {
		return nil, reject(reasonTooManySurfaces)
	}
	if len(msg.GetDisplays()) > MaxDisplays {
		return nil, reject(reasonTooManyDisplays)
	}
	if msg.GetSkipReason() != "" {
		if !tokenPattern.MatchString(msg.GetSkipReason()) {
			return nil, reject(reasonSkipReason)
		}
		// 被隐私策略跳过的批次不含任何内容与应用信息。
		if len(msg.GetSurfaces()) > 0 {
			return nil, reject(reasonSkipWithSurfaces)
		}
	}
	l4Version := msg.GetL4RulesVersion()

	out := &convertedBatch{}
	capture := store.CaptureWrite{
		ID:             msg.GetBatchId(),
		WallTime:       deviceTime.GetWallTime().AsTime(),
		MonoTime:       deviceTime.GetMonotonicNanos(),
		TriggerKind:    trigger.GetKind(),
		TriggerDetail:  optionalString(trigger.GetDetail()),
		IdleSeconds:    msg.IdleSeconds,
		KeyIdleSeconds: msg.KeyIdleSeconds,
		SkipReason:     optionalString(msg.GetSkipReason()),
		Origin:         "batch",
	}
	seen := make(map[string]bool, len(msg.GetSurfaces()))
	for _, surface := range msg.GetSurfaces() {
		if !uuidPattern.MatchString(surface.GetSurfaceId()) {
			return nil, reject(reasonSurfaceID)
		}
		id := store.CanonicalID(surface.GetSurfaceId())
		if seen[id] {
			return nil, reject(reasonSurfaceIDRepeated)
		}
		seen[id] = true
		observation, image, resealed, rejected := convertSurface(surface, id, l4Version, int(msg.GetRedactionVersion()))
		if rejected != nil {
			return nil, rejected
		}
		out.resealed += resealed
		capture.Observations = append(capture.Observations, observation)
		out.surfaceIDs = append(out.surfaceIDs, id)
		if image != nil {
			out.images = append(out.images, *image)
		}
	}
	out.batch = store.SealedBatch{
		Capture:        capture,
		Stream:         ref,
		DeviceTimeZone: deviceTime.GetTimeZone(),
		ReceivedAt:     receivedAt,
	}
	return out, nil
}

func convertSurface(surface *amaiv1.Surface, id, l4Version string, redactionVersion int) (store.ObservationWrite, *surfaceImage, int, *rejection) {
	var none store.ObservationWrite
	o := store.ObservationWrite{
		ID:               id,
		DisplayID:        surface.DisplayId,
		WindowID:         surface.WindowId,
		IsFocused:        surface.GetIsFocused(),
		RedactionVersion: redactionVersion,
	}
	switch surface.GetScope() {
	case amaiv1.Surface_SCOPE_DISPLAY:
		o.Scope = "display"
	case amaiv1.Surface_SCOPE_WINDOW:
		o.Scope = "window"
	case amaiv1.Surface_SCOPE_APP:
		o.Scope = "app"
	default:
		return none, nil, 0, reject(reasonScope)
	}
	resealed := 0

	app := surface.GetApp()
	if len(app.GetAppId()) > MaxNameBytes || len(app.GetName()) > MaxNameBytes ||
		!utf8.ValidString(app.GetAppId()) || !utf8.ValidString(app.GetName()) {
		return none, nil, 0, reject(reasonAppIdentity)
	}
	o.Context = store.ContextWrite{
		AppName:    optionalString(app.GetName()),
		BundleID:   optionalString(app.GetAppId()),
		CloudCheck: l4Version,
	}
	if surface.WindowTitle != nil {
		title := surface.GetWindowTitle()
		if len(title) > MaxTitleBytes {
			return none, nil, 0, reject(reasonTitleTooLong)
		}
		if !utf8.ValidString(title) {
			return none, nil, 0, reject(reasonInvalidUTF8)
		}
		// Hub 的复检：标题里还有未脱敏的凭据说明 Node 的封装有缺陷。用脱敏后的结果入库，不原样保存。
		if redacted, n := textrules.Redact(title); n > 0 {
			title = redacted
			resealed += n
		}
		o.Context.WindowTitle = &title
		if surface.GetTitleL4() {
			o.Context.TitlePrivacy = l4Verdict(l4Version)
		}
	}

	// 窗口几何。
	if window := surface.GetWindow(); window != nil {
		if frame := window.GetFrame(); frame != nil {
			if !finite(frame.GetX(), frame.GetY(), frame.GetWidth(), frame.GetHeight()) {
				return none, nil, 0, reject(reasonGeometry)
			}
			o.Frame = &store.Rect{X: frame.GetX(), Y: frame.GetY(), Width: frame.GetWidth(), Height: frame.GetHeight()}
		}
		if !finite(window.GetVisibleFraction()) || window.GetVisibleFraction() < 0 || window.GetVisibleFraction() > 1 {
			return none, nil, 0, reject(reasonGeometry)
		}
		zOrder, layer, visible := int(window.GetZOrder()), int(window.GetLayer()), window.GetVisibleFraction()
		o.ZOrder, o.Layer, o.VisibleFraction = &zOrder, &layer, &visible
	}

	// 识别文字。
	text := surface.GetText()
	state, rejected := textState(text)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	o.OCRState = state
	if text.GetState() == amaiv1.TextContent_STATE_DEFERRED {
		reason := "deferred"
		if text.GetReason() == "backlog" {
			reason = "backlog"
		}
		// 补做所需的画面与裁剪范围留在设备上；这一行只表示"还在等设备补上文字"。
		o.Deferred = &store.DeferredOCRWrite{Reason: reason, RawRef: deviceHeldRawRef}
	} else {
		blocks, n, rejected := convertTextBlocks(text.GetBlocks(), l4Version)
		if rejected != nil {
			return none, nil, 0, rejected
		}
		resealed += n
		o.Blocks = blocks
		o.RedactionCount = int(max(text.GetRedactionCount(), 0)) + n
		o.Truncated = text.GetTruncated()
		if len(blocks) == 0 && text.GetContentHash() != "" {
			ref, ok := decodeContentHash(text.GetContentHash())
			if !ok {
				return none, nil, 0, reject(reasonContentHash)
			}
			o.ContentRef = ref
		}
	}

	// 辅助功能。
	ax := surface.GetAccessibility()
	axState, rejected := accessibilityState(ax)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	o.AXState = axState
	axBlocks, n, rejected := convertAXBlocks(ax.GetBlocks(), l4Version)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	resealed += n
	o.AXBlocks = axBlocks
	// 设备声明的脱敏次数加上 Hub 复检时补做的次数（与文字一侧的 RedactionCount 相同）。
	o.AXRedactionCount = int(max(ax.GetRedactionCount(), 0)) + n
	o.AXTruncated = ax.GetTruncated()
	if len(axBlocks) == 0 && ax.GetContentHash() != "" {
		ref, ok := decodeContentHash(ax.GetContentHash())
		if !ok {
			return none, nil, 0, reject(reasonContentHash)
		}
		o.AXContentRef = ref
	}
	if ax != nil && (ax.FocusRole != nil || ax.GetFocusEditableRole() != "") {
		role := storedRole(ax.GetFocusRole(), ax.GetFocusEditableRole())
		if !tokenPattern.MatchString(role) {
			return none, nil, 0, reject(reasonAXFocus)
		}
		focus := &store.AXFocusWrite{Role: role}
		if ax.FocusOrdinal != nil {
			if ax.GetFocusOrdinal() < 0 || int(ax.GetFocusOrdinal()) >= MaxAXBlocks {
				return none, nil, 0, reject(reasonAXFocus)
			}
			ordinal := int(ax.GetFocusOrdinal())
			focus.BlockOrdinal = &ordinal
		}
		o.AXFocus = focus
	}

	image, rejected := convertImage(surface.GetImage(), id)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	return o, image, resealed, nil
}

func l4Verdict(version string) *domain.PrivacyVerdict {
	return domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck(version))
}

func decodeContentHash(value string) ([]byte, bool) {
	if !contentHashHex.MatchString(value) {
		return nil, false
	}
	raw, err := hex.DecodeString(value)
	return raw, err == nil && len(raw) == store.ContentRefLength
}

// textState 把识别状态换成存储层的 ocr_state。没有 text 的面（只有应用信息的切换事件）记成没有做识别。
func textState(text *amaiv1.TextContent) (string, *rejection) {
	if text == nil {
		return "skipped:none", nil
	}
	switch text.GetState() {
	case amaiv1.TextContent_STATE_FRESH:
		return "fresh", nil
	case amaiv1.TextContent_STATE_REUSED:
		return "reused", nil
	case amaiv1.TextContent_STATE_EMPTY:
		return "empty", nil
	case amaiv1.TextContent_STATE_FAILED:
		return "failed", nil
	case amaiv1.TextContent_STATE_DEFERRED:
		return "deferred", nil
	case amaiv1.TextContent_STATE_SKIPPED:
		reason := text.GetReason()
		if reason == "" {
			reason = "none"
		}
		if state, ok := stateWithReason("skipped", reason); ok {
			return state, nil
		}
	}
	return "", reject(reasonTextState)
}

func accessibilityState(ax *amaiv1.AccessibilityContent) (string, *rejection) {
	if ax == nil || ax.GetState() == "" {
		return "none", nil
	}
	switch ax.GetState() {
	case "fresh", "reused", "empty", "failed":
		return ax.GetState(), nil
	case "skipped":
		if ax.GetReason() == "" || ax.GetReason() == "none" {
			return "none", nil
		}
		if state, ok := stateWithReason("skipped", ax.GetReason()); ok {
			return state, nil
		}
	case "unavailable":
		reason := ax.GetReason()
		if reason == "" {
			reason = "unknown"
		}
		if state, ok := stateWithReason("unavailable", reason); ok {
			return state, nil
		}
	}
	return "", reject(reasonAXState)
}

func convertBox(box *amaiv1.NormalizedBox) (*store.Box, bool) {
	if box == nil {
		return nil, true
	}
	if !finite(box.GetX(), box.GetY(), box.GetWidth(), box.GetHeight()) {
		return nil, false
	}
	// 归一化坐标；留一点余量给伸出面外的元素（辅助功能的节点可以部分在窗口之外），但不接受离谱的值。
	for _, v := range [4]float64{box.GetX(), box.GetY(), box.GetWidth(), box.GetHeight()} {
		if v < -8 || v > 8 {
			return nil, false
		}
	}
	return &store.Box{X: box.GetX(), Y: box.GetY(), Width: box.GetWidth(), Height: box.GetHeight()}, true
}

// convertTextBlocks 转换识别文字的块，并做 Hub 的复检。
//
// 复检与 Swift 的封装用同一种做法：整段文字连起来脱敏（跨行的密钥只有连起来才认得出），再切回一行一个块。
// 命中说明 Node 的封装有缺陷：用脱敏后的结果入库。行数没变时各块保留原来的位置与 L4 判定；
// 行数变了，位置就对不上了——块不带位置，并且全部按 L4 保存（fail-closed）。返回补做的替换次数。
func convertTextBlocks(blocks []*amaiv1.TextBlock, l4Version string) ([]store.BlockWrite, int, *rejection) {
	if len(blocks) == 0 {
		return nil, 0, nil
	}
	if len(blocks) > MaxTextBlocks {
		return nil, 0, reject(reasonTextBlocks)
	}
	total := 0
	out := make([]store.BlockWrite, 0, len(blocks))
	lines := make([]string, 0, len(blocks))
	for _, block := range blocks {
		text := block.GetText()
		total += len(text)
		if total > MaxTextBytes {
			return nil, 0, reject(reasonTextTooLarge)
		}
		if !utf8.ValidString(text) {
			return nil, 0, reject(reasonInvalidUTF8)
		}
		box, ok := convertBox(block.GetBox())
		if !ok {
			return nil, 0, reject(reasonBox)
		}
		write := store.BlockWrite{Kind: "ocr_line", Text: text, Box: box, CloudCheck: l4Version}
		if block != nil && block.Confidence != nil {
			if block.GetConfidence() < 0 || block.GetConfidence() > 100 {
				return nil, 0, reject(reasonConfidence)
			}
			confidence := float32(block.GetConfidence()) / 100
			write.Confidence = &confidence
		}
		if block.GetL4() {
			write.Privacy = l4Verdict(l4Version)
		}
		out = append(out, write)
		lines = append(lines, text)
	}
	redacted, n := textrules.Redact(strings.Join(lines, "\n"))
	if n == 0 {
		return out, 0, nil
	}
	redactedLines := strings.Split(redacted, "\n")
	if len(redactedLines) == len(out) {
		for i := range out {
			out[i].Text = redactedLines[i]
		}
		return out, n, nil
	}
	resealed := make([]store.BlockWrite, 0, len(redactedLines))
	for _, line := range redactedLines {
		resealed = append(resealed, store.BlockWrite{Kind: "ocr_line", Text: line, CloudCheck: l4Version, Privacy: l4Verdict(l4Version)})
	}
	return resealed, n, nil
}

// convertAXBlocks 转换辅助功能的块，并逐个节点复检（Swift 的封装也是逐个节点脱敏）。
func convertAXBlocks(blocks []*amaiv1.AccessibilityBlock, l4Version string) ([]store.BlockWrite, int, *rejection) {
	if len(blocks) == 0 {
		return nil, 0, nil
	}
	if len(blocks) > MaxAXBlocks {
		return nil, 0, reject(reasonAXBlocks)
	}
	total, resealed := 0, 0
	out := make([]store.BlockWrite, 0, len(blocks))
	for _, block := range blocks {
		text := block.GetText()
		total += len(text)
		if total > MaxAXTextBytes {
			return nil, 0, reject(reasonAXTooLarge)
		}
		if !utf8.ValidString(text) {
			return nil, 0, reject(reasonInvalidUTF8)
		}
		box, ok := convertBox(block.GetBox())
		if !ok {
			return nil, 0, reject(reasonBox)
		}
		if redacted, n := textrules.Redact(text); n > 0 {
			text = redacted
			resealed += n
		}
		write := store.BlockWrite{Kind: "ax_node", Text: text, Box: box, CloudCheck: l4Version}
		if role := storedRole(block.GetPlatformRole(), block.GetRole()); role != "" {
			if !tokenPattern.MatchString(role) {
				return nil, 0, reject(reasonAXState)
			}
			write.Role = &role
		}
		if block.GetL4() {
			write.Privacy = l4Verdict(l4Version)
		}
		out = append(out, write)
	}
	return out, resealed, nil
}

// storedRole 是保存下来的角色名：平台原始的角色名，除非只有平台无关的角色看得出它可以编辑。
// 平台的角色名已经看得出时仍然保存它：同一份 macOS 内容不论由哪个版本的 Node 上报，块哈希都相同，不会存成两份。
func storedRole(platformRole, neutralRole string) string {
	if platformRole == "" || (overview.IsEditableRole(neutralRole) && !overview.IsEditableRole(platformRole)) {
		return neutralRole
	}
	return platformRole
}

// convertImage 校验一个面的图像引用。没有图像、也没有说明原因的返回 nil。
func convertImage(image *amaiv1.ImageRef, surfaceID string) (*surfaceImage, *rejection) {
	if image == nil {
		return nil, nil
	}
	if image.GetSha256() == "" {
		if image.GetWithheldReason() == "" {
			return nil, nil
		}
		if !tokenPattern.MatchString(image.GetWithheldReason()) {
			return nil, reject(reasonImageWithheldReason)
		}
		return &surfaceImage{surfaceID: surfaceID, withheld: image.GetWithheldReason()}, nil
	}
	if _, ok := blob.FormatForContentType(image.GetContentType()); !ok {
		return nil, reject(reasonImageContentType)
	}
	raw, err := hex.DecodeString(image.GetSha256())
	if err != nil || len(raw) != 32 || hex.EncodeToString(raw) != image.GetSha256() {
		return nil, reject(reasonImageRef)
	}
	if image.GetRedactionVersion() <= 0 || image.GetWidth() < 0 || image.GetHeight() < 0 || image.GetBytes() < 0 || len(image.GetPixelDigest()) > 64 {
		return nil, reject(reasonImageRef)
	}
	if state := image.GetRedactionState(); state != store.ImageRedactionNoneNeeded && state != store.ImageRedactionMasked {
		// 没有声明永久脱敏状态的图像不收（存储层的不变式 28）。
		return nil, reject(reasonImageRef)
	}
	return &surfaceImage{surfaceID: surfaceID, ref: &store.ImageRef{
		SHA256:           image.GetSha256(),
		ContentType:      image.GetContentType(),
		Width:            int(image.GetWidth()),
		Height:           int(image.GetHeight()),
		Bytes:            image.GetBytes(),
		RedactionVersion: int(image.GetRedactionVersion()),
		RedactionRegions: int(image.GetRedactionRegions()),
		RedactionState:   image.GetRedactionState(),
		PixelDigest:      image.GetPixelDigest(),
	}}, nil
}

// convertCompletion 校验一条事后识别的补写。
func convertCompletion(msg *amaiv1.RecognitionCompletion, l4Version string) (store.DeferredTextWrite, *surfaceImage, int, *rejection) {
	var none store.DeferredTextWrite
	if !uuidPattern.MatchString(msg.GetSurfaceId()) {
		return none, nil, 0, reject(reasonSurfaceID)
	}
	id := store.CanonicalID(msg.GetSurfaceId())
	text := msg.GetText()
	write := store.DeferredTextWrite{ObservationID: id}
	switch text.GetState() {
	case amaiv1.TextContent_STATE_FRESH:
		write.OCRState = "fresh"
	case amaiv1.TextContent_STATE_EMPTY:
		write.OCRState = "empty"
	case amaiv1.TextContent_STATE_FAILED, amaiv1.TextContent_STATE_SKIPPED:
		name := "failed"
		if text.GetState() == amaiv1.TextContent_STATE_SKIPPED {
			name = "skipped"
		}
		state, ok := stateWithReason(name, text.GetReason())
		if !ok {
			return none, nil, 0, reject(reasonTextState)
		}
		write.OCRState = state
	default:
		// 补写必须给出结论：仍然"待识别"、"沿用"或没有状态的不是补写。
		return none, nil, 0, reject(reasonTextState)
	}
	blocks, resealed, rejected := convertTextBlocks(text.GetBlocks(), l4Version)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	if write.OCRState != "fresh" && len(blocks) > 0 {
		return none, nil, 0, reject(reasonTextState)
	}
	if write.OCRState == "fresh" && len(blocks) == 0 {
		write.OCRState = "empty"
	}
	write.Blocks = blocks
	write.RedactionCount = int(max(text.GetRedactionCount(), 0)) + resealed
	write.Truncated = text.GetTruncated()
	image, rejected := convertImage(msg.GetImage(), id)
	if rejected != nil {
		return none, nil, 0, rejected
	}
	return write, image, resealed, nil
}

// convertGap 校验一条缺口声明。seq 是这条记录自己的序号，必须落在它声明的区间里。
func convertGap(msg *amaiv1.GapNotice, seq int64, ref store.StreamRef) (store.GapDeclaration, *rejection) {
	var none store.GapDeclaration
	from, to := msg.GetSeqFrom(), msg.GetSeqTo()
	if from < 1 || to < from || seq < from || seq > to || to-from >= MaxGapSpan {
		return none, reject(reasonGapRange)
	}
	gap := store.GapDeclaration{
		Stream: ref, FirstSeq: from, LastSeq: to,
		Reason:  msg.GetReason(),
		Dropped: int(max(msg.GetDroppedBatches(), 0)),
	}
	if gap.Reason == "" {
		gap.Reason = "unspecified"
	}
	if !tokenPattern.MatchString(gap.Reason) {
		return none, reject(reasonGapReason)
	}
	if msg.GetStartTime() != nil {
		if !validTimestamp(msg.GetStartTime()) {
			return none, reject(reasonGapTime)
		}
		start := msg.GetStartTime().AsTime()
		gap.Start = &start
	}
	if msg.GetEndTime() != nil {
		if !validTimestamp(msg.GetEndTime()) {
			return none, reject(reasonGapTime)
		}
		end := msg.GetEndTime().AsTime()
		gap.End = &end
	}
	if gap.Start != nil && gap.End != nil && gap.End.Before(*gap.Start) {
		return none, reject(reasonGapTime)
	}
	return gap, nil
}
