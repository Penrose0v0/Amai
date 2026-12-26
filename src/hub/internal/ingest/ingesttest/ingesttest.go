// Package ingesttest 是摄入路径的测试夹具：按契约构造合成的已封装批次，并像一个 Node 那样计算内容引用的哈希。
// 只用合成数据。摄入层的测试、端到端测试与进程级的崩溃测试共用它。
package ingesttest

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"math"
	"strconv"
	"strings"
	"time"

	"google.golang.org/protobuf/types/known/timestamppb"

	amaiv1 "github.com/Penrose0v0/Amai/src/hub/gen/amai/v1"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// Base 是合成数据的基准时间：2026-10-19T03:00:00Z。
var Base = time.Unix(1_792_378_800, 0).UTC()

// At 返回基准时间之后 seconds 秒的时刻。
func At(seconds float64) time.Time {
	return Base.Add(time.Duration(seconds * float64(time.Second)))
}

// UUID 由两个整数构造一个确定的 UUID 形式的标识（小写：存储层会规范化成大写）。
func UUID(kind, n int) string {
	return fmt.Sprintf("%08x-0000-7000-8000-%012x", kind, n)
}

// BatchID、SurfaceID 是第 n 个批次与它的第 k 个面的标识。
func BatchID(n int) string      { return UUID(0xba7c4, n) }
func SurfaceID(n, k int) string { return UUID(0x50000+k, n) }

// SurfaceSpec 描述一个合成的面。
type SurfaceSpec struct {
	App, AppID, Title string
	// Lines：识别文字，一行一个块，带位置。L4Lines：其中由设备判为 L4 的行号。
	Lines   []string
	L4Lines []int
	// AX：辅助功能的节点文字。
	AX []string
	// TextRef、AXRef：以内容哈希代替内联的块（沿用上一次的结果）。
	TextRef, AXRef string
	// Deferred：文字留待事后识别。
	Deferred bool
	// Image：这个面的图像；ImageWithheld：没有上传图像的原因。
	Image         *Image
	ImageWithheld string
	WindowID      uint32
}

// Box 是第 i 行的位置。
func Box(i int) *amaiv1.NormalizedBox {
	return &amaiv1.NormalizedBox{X: 0.1, Y: 0.05 * float64(i), Width: 0.5, Height: 0.03}
}

// TextBlocks 把若干行变成带位置的识别文字块。
func TextBlocks(lines []string, l4 []int) []*amaiv1.TextBlock {
	marked := map[int]bool{}
	for _, i := range l4 {
		marked[i] = true
	}
	out := make([]*amaiv1.TextBlock, 0, len(lines))
	for i, line := range lines {
		confidence := int32(90)
		out = append(out, &amaiv1.TextBlock{Text: line, Box: Box(i), Confidence: &confidence, L4: marked[i]})
	}
	return out
}

// AXBlocks 把若干段文字变成辅助功能的节点。
func AXBlocks(texts []string) []*amaiv1.AccessibilityBlock {
	out := make([]*amaiv1.AccessibilityBlock, 0, len(texts))
	for i, text := range texts {
		out = append(out, &amaiv1.AccessibilityBlock{Text: text, Box: Box(i), Role: "text", PlatformRole: "AXStaticText"})
	}
	return out
}

// Surface 构造一个窗口级的面。
func Surface(id string, spec SurfaceSpec) *amaiv1.Surface {
	if spec.App == "" {
		spec.App = "Notes"
	}
	if spec.AppID == "" {
		spec.AppID = "com.example." + spec.App
	}
	display, window := uint32(1), spec.WindowID
	if window == 0 {
		window = 7
	}
	surface := &amaiv1.Surface{
		SurfaceId: id, Scope: amaiv1.Surface_SCOPE_WINDOW, DisplayId: &display, WindowId: &window,
		App:       &amaiv1.AppIdentity{Platform: "macos", AppId: spec.AppID, Name: spec.App},
		IsFocused: true,
		Window: &amaiv1.WindowGeometry{
			Frame: &amaiv1.DeviceRect{X: 0, Y: 0, Width: 1200, Height: 800}, VisibleFraction: 1, ImageState: "changed",
		},
	}
	if spec.Title != "" {
		surface.WindowTitle = &spec.Title
	}
	switch {
	case spec.Deferred:
		surface.Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_DEFERRED, Reason: "deferred"}
	case spec.TextRef != "":
		surface.Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_REUSED, ContentHash: spec.TextRef}
	case len(spec.Lines) > 0:
		surface.Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_FRESH, Blocks: TextBlocks(spec.Lines, spec.L4Lines), LayoutComplete: true}
	default:
		surface.Text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_EMPTY}
	}
	switch {
	case spec.AXRef != "":
		surface.Accessibility = &amaiv1.AccessibilityContent{State: "reused", ContentHash: spec.AXRef}
	case len(spec.AX) > 0:
		surface.Accessibility = &amaiv1.AccessibilityContent{State: "fresh", Blocks: AXBlocks(spec.AX)}
	}
	switch {
	case spec.Image != nil:
		surface.Image = spec.Image.Ref()
	case spec.ImageWithheld != "":
		surface.Image = &amaiv1.ImageRef{WithheldReason: spec.ImageWithheld}
	}
	return surface
}

// Batch 构造第 n 个批次：时间是基准时间之后 seconds 秒，面的标识是 SurfaceID(n, k)。
func Batch(n int, seconds float64, surfaces ...SurfaceSpec) *amaiv1.SealedBatch {
	batch := &amaiv1.SealedBatch{
		BatchId: BatchID(n),
		Time: &amaiv1.DeviceTime{
			WallTime: timestamppb.New(At(seconds)), TimeZone: "Asia/Tokyo", UtcOffsetSeconds: 9 * 3600,
			MonotonicNanos: uint64(seconds*1e9) + 1, BootId: "boot-1",
		},
		Trigger:          &amaiv1.Trigger{Kind: "timer"},
		RedactionVersion: textrules.RedactionVersion,
		L4RulesVersion:   textrules.L4RulesVersion,
		Modality:         amaiv1.SealedBatch_MODALITY_SCREEN,
	}
	for k, spec := range surfaces {
		batch.Surfaces = append(batch.Surfaces, Surface(SurfaceID(n, k), spec))
	}
	return batch
}

// Record 把批次包成发件流里的一条记录。
func Record(seq int64, batch *amaiv1.SealedBatch) *amaiv1.StreamRecord {
	return &amaiv1.StreamRecord{Seq: seq, Body: &amaiv1.StreamRecord_Batch{Batch: batch}}
}

// GapRecord 是一条缺口声明：占用 [from, to]，记录自己的序号是 to。
func GapRecord(from, to int64) *amaiv1.StreamRecord {
	return &amaiv1.StreamRecord{Seq: to, Body: &amaiv1.StreamRecord_Gap{Gap: &amaiv1.GapNotice{
		SeqFrom: from, SeqTo: to, Reason: "capacity", DroppedBatches: int32(to - from + 1),
		StartTime: timestamppb.New(At(float64(from))), EndTime: timestamppb.New(At(float64(to))),
	}}}
}

// CompletionRecord 是一条事后识别的补写。
func CompletionRecord(seq int64, surfaceID string, lines []string, img *Image) *amaiv1.StreamRecord {
	text := &amaiv1.TextContent{State: amaiv1.TextContent_STATE_EMPTY}
	if len(lines) > 0 {
		text = &amaiv1.TextContent{State: amaiv1.TextContent_STATE_FRESH, Blocks: TextBlocks(lines, nil), LayoutComplete: true}
	}
	// 与真实的 Node 一样声明规则版本；没有声明的补写会被按 L4 保存（见 service_test.go 的专门测试）。
	completion := &amaiv1.RecognitionCompletion{SurfaceId: surfaceID, Text: text,
		RedactionVersion: textrules.RedactionVersion, L4RulesVersion: textrules.L4RulesVersion}
	if img != nil {
		completion.Image = img.Ref()
	}
	return &amaiv1.StreamRecord{Seq: seq, Body: &amaiv1.StreamRecord_Recognition{Recognition: completion}}
}

// MARK: 图像

// Image 是一张合成的、声明已做过永久脱敏的图像。
type Image struct {
	Data          []byte
	SHA256        string
	ContentType   string
	Width, Height int
	PixelDigest   []byte
}

// PNG 生成一张确定的 PNG：variant 不同，像素就不同。
func PNG(variant int) *Image {
	const width, height = 48, 32
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	for y := 0; y < height; y++ {
		for x := 0; x < width; x++ {
			img.SetRGBA(x, y, color.RGBA{R: uint8(x*5 + variant), G: uint8(y*7 + variant*3), B: uint8(variant * 11), A: 255})
		}
	}
	var buffer bytes.Buffer
	if err := png.Encode(&buffer, img); err != nil {
		panic(err)
	}
	sum := sha256.Sum256(buffer.Bytes())
	digest := sha256.Sum256(img.Pix)
	return &Image{
		Data: buffer.Bytes(), SHA256: hex.EncodeToString(sum[:]), ContentType: "image/png",
		Width: width, Height: height, PixelDigest: digest[:],
	}
}

// Ref 是批次里对这张图像的引用。
func (i *Image) Ref() *amaiv1.ImageRef {
	return &amaiv1.ImageRef{
		Sha256: i.SHA256, ContentType: i.ContentType, Width: int32(i.Width), Height: int32(i.Height), Bytes: int64(len(i.Data)),
		RedactionVersion: textrules.RedactionVersion, RedactionState: "none_needed", PixelDigest: i.PixelDigest,
	}
}

// MARK: 内容引用的哈希（Node 一侧的算法，规范见 testdata/spec/hashes/dedup.jsonl）

const unitSeparator = "\x1f"

func truncated(text string, n int) []byte {
	sum := sha256.Sum256([]byte(text))
	return sum[:n]
}

func quantized(box *amaiv1.NormalizedBox) string {
	if box == nil {
		return "-"
	}
	parts := make([]string, 4)
	for i, v := range [4]float64{box.GetX(), box.GetY(), box.GetWidth(), box.GetHeight()} {
		parts[i] = strconv.FormatInt(int64(math.Round(v*1000)), 10)
	}
	return strings.Join(parts, ",")
}

func extraction(blockHashes [][]byte) string {
	encoded := make([]string, len(blockHashes))
	for i, h := range blockHashes {
		encoded[i] = base64.StdEncoding.EncodeToString(h)
	}
	return hex.EncodeToString(truncated(strings.Join(encoded, ","), 16))
}

// TextContentHash 计算一组识别文字块的内容哈希（TextContent.content_hash）：
// 每个非空的块是 SHA-256("ocr_line" ␟ 文字 ␟ 量化到千分之一的位置) 的前 12 字节；
// 整份内容是这些块哈希的标准 base64 用逗号连接后 SHA-256 的前 16 字节，写成小写十六进制。
func TextContentHash(blocks []*amaiv1.TextBlock) string {
	var hashes [][]byte
	for _, b := range blocks {
		if b.GetText() == "" {
			continue
		}
		hashes = append(hashes, truncated("ocr_line"+unitSeparator+b.GetText()+unitSeparator+quantized(b.Box), 12))
	}
	return extraction(hashes)
}

// AXContentHash 计算一组辅助功能节点的内容哈希（AccessibilityContent.content_hash）：
// 与识别文字相同，种类是 "ax_node"，并在末尾追加角色（平台角色名；没有时是平台无关的角色；都没有时不追加）。
// 只用于不可编辑的节点：可编辑的节点保存哪个角色名见契约 AccessibilityBlock.role 的说明。
func AXContentHash(blocks []*amaiv1.AccessibilityBlock) string {
	var hashes [][]byte
	for _, b := range blocks {
		if b.GetText() == "" {
			continue
		}
		input := "ax_node" + unitSeparator + b.GetText() + unitSeparator + quantized(b.Box)
		role := b.GetPlatformRole()
		if role == "" {
			role = b.GetRole()
		}
		if role != "" {
			input += unitSeparator + role
		}
		hashes = append(hashes, truncated(input, 12))
	}
	return extraction(hashes)
}
