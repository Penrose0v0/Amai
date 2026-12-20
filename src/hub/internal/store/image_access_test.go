package store

import (
	"bytes"
	"database/sql"
	"errors"
	"os"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob/blobtest"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// MARK: ImageAccessTests（ImageStoreTests.swift）

func imageGrant(t *testing.T, s *Store, level domain.PrivacyLevel) {
	t.Helper()
	grant(t, s, imageAgent, domain.ScopeObservation, level, GrantOptions{AllowsImages: true, SensitiveConfirmed: level > domain.Personal})
}

func blockCount(t *testing.T, s *Store, principal domain.Principal, id string) int {
	t.Helper()
	return len(requireObservation(t, s, principal, id).Blocks)
}

// L4 的内容块对 Amai 自己的引擎也不可见：读图时涂黑，其余像素与用户本人看到的一样；落盘的文件不变。
func TestImageAccess_EngineGetsL4BlocksBlackedOut(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", heicScreen(t, 0), blockLevels(nil, l4, nil))
	file := blobFile(s, firstBlob(t, s).path)
	before, err := os.ReadFile(file)
	noError(t, err)

	ownerImage := expectUnmasked(t, readImage(t, s, owner, "o-1"))
	expectGray(t, ownerImage, 140, 19, 128)

	engineImage, result := expectImage(t, readImage(t, s, imageEngine, "o-1"))
	equal(t, "masked", result.Masked, 1)
	// 遮挡之后统一输出 JPEG，存储的格式不变。
	equal(t, "format", result.Format, blob.JPEG)
	// 第二行（y 15–24）整条是黑的。
	for _, x := range []int{41, 140, 239} {
		for _, y := range []int{15, 19, 23} {
			expectBlack(t, engineImage, x, y)
		}
	}
	// 其余位置与用户本人看到的一致：上下两行、空白处、右侧。
	for _, p := range [][2]int{{140, 4}, {140, 34}, {300, 19}, {140, 150}, {20, 19}, {399, 299}} {
		expectGray(t, engineImage, p[0], p[1], blobtest.Gray(ownerImage, p[0], p[1]))
	}
	expectGray(t, engineImage, 140, 4, 128)
	expectGray(t, engineImage, 140, 34, 128)

	// 遮挡是读取时生成的。
	after, err := os.ReadFile(file)
	noError(t, err)
	if !bytes.Equal(after, before) {
		t.Fatal("the stored file changed")
	}
	expectGray(t, expectUnmasked(t, readImage(t, s, owner, "o-1")), 140, 19, 128)
}

// 辅助功能的内容块在图上定不了位：主体看不到的辅助功能内容（这里是 L4）让整张图被拒绝；看得到的不影响。
func TestImageAccess_HiddenAccessibilityContentDeniesTheImage(t *testing.T) {
	s := openStore(t)
	// 文字各不相同：同一个上下文里文字与位置相同的内容块会被复用（连同它的等级）。
	withAX := func(id string, level *domain.PrivacyLevel) surfaceOption {
		return editObservation(func(o *ObservationWrite) {
			o.AXBlocks = []BlockWrite{{
				Kind: "ax_node", Text: "输入框说明 " + id, Box: &Box{X: 0.1, Y: 0.1, Width: 0.2, Height: 0.05},
				Privacy: verdict(level), CloudCheck: "test",
			}}
			o.AXState = "fresh"
		})
	}
	add(t, s, 0, "hidden", screen(0), inWindow(7), withAX("hidden", l4))
	add(t, s, 10, "visible", screen(1), inWindow(7), withAX("visible", l1))
	expectImageDenied(t, readImage(t, s, imageEngine, "hidden"), ImageDenialUnlocatedContent)
	expectUnmasked(t, readImage(t, s, imageEngine, "visible"))
	expectUnmasked(t, readImage(t, s, owner, "hidden"))
}

// 图像整体的等级取应用与标题等级中较高的一个：其中一个是 L4，引擎就取不到整张图。未分类对引擎是允许的。
func TestImageAccess_EngineIsDeniedWhenTheAppOrTitleIsL4(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "app", screen(0), surfaceApp("A"), appLevel(l4))
	// 应用未分类、标题是 L4：L4 压过未分类。
	add(t, s, 10, "title", screen(1), surfaceApp("B"), titled("保险箱", l4))
	add(t, s, 20, "plain", screen(2), surfaceApp("C"), titled("笔记", nil))
	// 这两条的文字对引擎是可见的：被拒绝的只是图像。
	equal(t, "app blocks", blockCount(t, s, imageEngine, "app"), 3)
	equal(t, "title blocks", blockCount(t, s, imageEngine, "title"), 3)
	expectImageDenied(t, readImage(t, s, imageEngine, "app"), ImageDenialImageLevel)
	expectImageDenied(t, readImage(t, s, imageEngine, "title"), ImageDenialImageLevel)
	expectUnmasked(t, readImage(t, s, imageEngine, "plain"))
	// 用户本人不受影响。
	expectUnmasked(t, readImage(t, s, owner, "app"))
}

// 云端引擎：没被选为引擎时读不到；被选为引擎但没有图像授权时取不到图；有图像授权时与本机引擎一样遮掉 L4。
func TestImageAccess_CloudEngineNeedsTheSeparateImageGrant(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0), blockLevels(nil, l4, nil))
	engine := domain.CloudEngine("anthropic")
	_, err := s.ObservationImage(ctxBg, engine, "o-1", ImageReadOptions{})
	expectError(t, err, domain.ErrAccessDenied)

	noError(t, s.AuthorizeCloudEngine(ctxBg, "anthropic", false, at(0)))
	expectImageDenied(t, readImage(t, s, engine, "o-1"), ImageDenialNotAuthorized)
	// 文字照常可读：图像是独立的授权。
	equal(t, "blocks", blockCount(t, s, engine, "o-1"), 2)

	noError(t, s.AuthorizeCloudEngine(ctxBg, "anthropic", true, at(0)))
	img, result := expectImage(t, readImage(t, s, engine, "o-1"))
	equal(t, "masked", result.Masked, 1)
	expectBlack(t, img, 140, 19)
	expectGray(t, img, 140, 4, 128)
}

// 下游 Agent：没有授权时明确拒绝；有文字授权、没有图像授权时取不到图——无论这条感知数据存不存在。
func TestImageAccess_DownstreamAgentNeedsBothGrants(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0), blockLevels(l0, l1, l1), appLevel(l1))
	for _, id := range []string{"o-1", "missing"} {
		_, err := s.ObservationImage(ctxBg, imageAgent, id, ImageReadOptions{})
		expectDenied(t, err, "external:mcp:test", "observation")
	}

	grant(t, s, imageAgent, domain.ScopeObservation, domain.Personal, GrantOptions{})
	expectImageDenied(t, readImage(t, s, imageAgent, "o-1"), ImageDenialNotAuthorized)
	expectImageDenied(t, readImage(t, s, imageAgent, "missing"), ImageDenialNotAuthorized)
	equal(t, "blocks", blockCount(t, s, imageAgent, "o-1"), 3)

	// 别的范围的图像授权不算数。
	grant(t, s, imageAgent, domain.ScopeActivity, domain.Personal, GrantOptions{AllowsImages: true})
	expectImageDenied(t, readImage(t, s, imageAgent, "o-1"), ImageDenialNotAuthorized)

	imageGrant(t, s, domain.Personal)
	expectGray(t, expectUnmasked(t, readImage(t, s, imageAgent, "o-1")), 140, 19, 128)
}

// 有图像授权的下游 Agent：超出上限的块、未分类的块涂黑，看得到的块原样。
func TestImageAccess_DownstreamAgentGetsHiddenBlocksBlackedOut(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "o-1", jpegScreen(0), blockLevels(l1, l2, nil), appLevel(l0))
	img, result := expectImage(t, readImage(t, s, imageAgent, "o-1"))
	equal(t, "masked", result.Masked, 2)
	expectGray(t, img, 140, 4, 128)
	expectBlack(t, img, 140, 19)
	expectBlack(t, img, 140, 34)
	expectGray(t, img, 300, 19, 255)
	// 文字接口给出的是同一个划分。
	text, _ := requireObservation(t, s, imageAgent, "o-1").Text()
	equal(t, "text", text, "第一行")

	// 上限提高到 L2（需要额外确认）：第二行露出来，未分类的仍然遮着。
	imageGrant(t, s, domain.Sensitive)
	wider, result := expectImage(t, readImage(t, s, imageAgent, "o-1"))
	equal(t, "masked", result.Masked, 1)
	expectGray(t, wider, 140, 19, 128)
	expectBlack(t, wider, 140, 34)
}

// 图像整体（内容块之外的像素）的等级：应用或标题未分类、或超出上限时，下游 Agent 取不到整张图。
func TestImageAccess_DownstreamAgentIsDeniedWhenTheImageLevelIsUnknownOrTooHigh(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	visible := blockLevels(l1, l1, l1)
	add(t, s, 0, "app-unclassified", screen(0), surfaceApp("A"), visible, appLevel(nil))
	add(t, s, 10, "app-high", screen(1), surfaceApp("B"), visible, appLevel(l2))
	add(t, s, 20, "title-unclassified", screen(2), surfaceApp("C"), visible, appLevel(l1), titled("某个标题", nil))
	add(t, s, 30, "title-high", screen(3), surfaceApp("D"), visible, appLevel(l0), titled("体检报告", l2))
	add(t, s, 40, "ok", screen(4), surfaceApp("E"), visible, appLevel(l0), titled("购物清单", l1))
	// 每条的文字本身都是可见的：被拒绝只因为图像整体的等级。
	for _, id := range []string{"app-high", "title-unclassified", "title-high", "ok"} {
		equal(t, id+" blocks", blockCount(t, s, imageAgent, id), 3)
	}
	for _, id := range []string{"app-unclassified", "app-high", "title-unclassified", "title-high"} {
		expectImageDenied(t, readImage(t, s, imageAgent, id), ImageDenialImageLevel)
	}
	expectUnmasked(t, readImage(t, s, imageAgent, "ok"))
}

// 要遮的内容没有坐标：遮不掉，拒绝整张（对下游 Agent 是未分类或超限的块，对引擎是 L4 的块）。
// 没有需要遮的内容时，坐标不全不影响。
func TestImageAccess_ContentThatCannotBeLocatedDeniesTheWholeImage(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "unclassified", screen(0), surfaceApp("A"), blockLevels(l1, nil, l1), noBoxes(), appLevel(l1))
	add(t, s, 10, "too-high", screen(1), surfaceApp("B"), blockLevels(l1, l2, l1), noBoxes(), appLevel(l1))
	add(t, s, 20, "l4", screen(2), surfaceApp("C"), blockLevels(l1, l4, l1), noBoxes(), appLevel(l1))
	add(t, s, 30, "all-visible", screen(3), surfaceApp("D"), blockLevels(l1, l1, l0), noBoxes(), appLevel(l1))
	expectImageDenied(t, readImage(t, s, imageAgent, "unclassified"), ImageDenialIncompleteLayout)
	expectImageDenied(t, readImage(t, s, imageAgent, "too-high"), ImageDenialIncompleteLayout)
	expectImageDenied(t, readImage(t, s, imageAgent, "l4"), ImageDenialIncompleteLayout)
	expectImageDenied(t, readImage(t, s, imageEngine, "l4"), ImageDenialIncompleteLayout)
	// 引擎看得到未分类与 L2：没有要遮的。
	expectUnmasked(t, readImage(t, s, imageEngine, "unclassified"))
	expectUnmasked(t, readImage(t, s, imageEngine, "too-high"))
	expectUnmasked(t, readImage(t, s, imageAgent, "all-visible"))
	// 用户本人总是拿到原图。
	expectUnmasked(t, readImage(t, s, owner, "l4"))
}

// 文字被存储上限截断：图上有不在内容块里的文字，按坐标不完整处理。
func TestImageAccess_TruncatedTextCountsAsIncompleteLayout(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0), blockLevels(nil, l4, nil), truncatedText())
	expectImageDenied(t, readImage(t, s, imageEngine, "o-1"), ImageDenialIncompleteLayout)
	expectUnmasked(t, readImage(t, s, owner, "o-1"))
}

// 没有文字识别结果的图像：上面有什么没人检查过，只有用户本人取得到。
func TestImageAccess_ImagesWithoutRecognizedTextAreOwnerOnly(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "failed", screen(0), noText(), appLevel(l0), ocrState("failed"))
	add(t, s, 10, "skipped", screen(1), noText(), appLevel(l0), ocrState("skipped:backlog"))
	add(t, s, 20, "empty", screenLines(0, 0), noText(), appLevel(l0))
	for _, id := range []string{"failed", "skipped"} {
		expectImageDenied(t, readImage(t, s, imageEngine, id), ImageDenialTextUnavailable)
		expectImageDenied(t, readImage(t, s, imageAgent, id), ImageDenialTextUnavailable)
		expectUnmasked(t, readImage(t, s, owner, id))
	}
	// 识别过、确实没有文字：可以提供。
	expectUnmasked(t, readImage(t, s, imageEngine, "empty"))
	expectUnmasked(t, readImage(t, s, imageAgent, "empty"))
}

// "看不到"与"不存在"对下游 Agent 不可区分：没有任何可见内容的感知数据，取图的结果与不存在的 id 相同。
// 被拒绝的主体也不知道图像在不在。
func TestImageAccess_InvisibleObservationsLookLikeMissingOnes(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "hidden", screen(0), blockLevels(l3, l3, l3), appLevel(l3))
	expectNoImage(t, readImage(t, s, imageAgent, "hidden"))
	expectNoImage(t, readImage(t, s, imageAgent, "missing"))
	if observation(t, s, imageAgent, "hidden") != nil {
		t.Fatal("the hidden observation is readable as text")
	}
	expectNoImage(t, readImage(t, s, owner, "missing"))

	// 应用可见、图像整体等级不允许：拒绝的理由与图像是否存在无关。
	mustWrite(t, s, surface(10, "no-image", surfaceApp("B"), blockLevels(l1, l1, l1), appLevel(l2)))
	add(t, s, 20, "has-image", screen(1), surfaceApp("B"), blockLevels(l1, l1, l1), appLevel(l2))
	expectImageDenied(t, readImage(t, s, imageAgent, "no-image"), ImageDenialImageLevel)
	expectImageDenied(t, readImage(t, s, imageAgent, "has-image"), ImageDenialImageLevel)
}

// 图像披露了什么：图像整体（应用、标题）的等级，加上没被涂黑的内容块的等级。被涂黑的不算。
func TestImageAccess_DisclosureCoversTheImageLevelAndUnmaskedBlocks(t *testing.T) {
	s := openStore(t)
	imageGrant(t, s, domain.Personal)
	add(t, s, 0, "o-1", screen(0), blockLevels(l0, l2, l4), appLevel(l1))
	disclosure := func(principal domain.Principal, id string) Disclosure {
		_, result := expectImage(t, readImage(t, s, principal, id))
		return result.Disclosure
	}
	expectDisclosure(t, disclosure(imageAgent, "o-1"), disclosureOf(l1, false))
	expectDisclosure(t, disclosure(imageEngine, "o-1"), disclosureOf(l2, false))
	expectDisclosure(t, disclosure(owner, "o-1"), disclosureOf(l4, false))
	// 与文字接口是同一个口径。
	expectDisclosure(t, requireObservation(t, s, imageEngine, "o-1").Disclosure, disclosureOf(l2, false))

	// 应用未分类：引擎拿到的图像披露了未分类的内容。
	add(t, s, 10, "o-2", screen(1), surfaceApp("B"), blockLevels(l1, l1, l1))
	expectDisclosure(t, disclosure(imageEngine, "o-2"), disclosureOf(l1, true))
}

func TestImageAccess_MaxHeightScalesTheResultAfterMasking(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", heicScreen(t, 0), blockLevels(nil, l4, nil))
	small, result := expectImage(t, readImageScaled(t, s, imageEngine, "o-1", 150))
	if result.Height != 150 || result.Width != 200 {
		t.Fatalf("scaled to %dx%d", result.Width, result.Height)
	}
	equal(t, "masked", result.Masked, 1)
	// 第二行在缩小后的图上是 y 6.5–13：中间是黑的。
	if got := blobtest.Gray(small, 70, 9); got >= 8 {
		t.Fatalf("masked row after scaling is %d", got)
	}
	expectGray(t, small, 150, 75, 255)
	// 不放大：比图像高的 maxHeight 交付原样的文件。
	_, full := expectImage(t, readImageScaled(t, s, owner, "o-1", 2000))
	if full.Height != 300 || full.Format != blob.HEIC {
		t.Fatalf("delivered %s, height %d", full.Format, full.Height)
	}
	// 只缩小、不遮挡。
	_, scaled := expectImage(t, readImageScaled(t, s, owner, "o-1", 150))
	if scaled.Height != 150 || scaled.Masked != 0 || scaled.Format != blob.JPEG {
		t.Fatalf("delivered %s, height %d, masked %d", scaled.Format, scaled.Height, scaled.Masked)
	}
	// 负的高度是调用方的错误，不是"没有图像"。
	_, err := s.ObservationImage(ctxBg, owner, "o-1", ImageReadOptions{MaxHeight: -1})
	if !errors.Is(err, ErrImageScalingFailed) {
		t.Fatalf("negative max height: %v", err)
	}
}

func TestImageAccess_ImageBaseLevelTakesTheHigherOfAppAndTitle(t *testing.T) {
	level := func(v int64) sql.NullInt64 { return sql.NullInt64{Int64: v, Valid: true} }
	none := sql.NullInt64{}
	cases := []struct {
		app, title sql.NullInt64
		hasTitle   bool
		want       int // -1：未分类
	}{
		{level(1), none, false, 1},
		{level(1), level(2), true, 2},
		{level(3), level(0), true, 3},
		{none, level(0), true, -1},
		{level(1), none, true, -1},
		{none, none, false, -1},
		// L4 压过未分类：未分类对引擎是放行的，L4 不是。
		{none, level(4), true, 4},
		{level(4), none, true, 4},
		// 没有标题时，标题列里的值不参与。
		{level(0), level(4), false, 0},
		// 认不得的等级值不当成未分类（未分类对引擎是放行的）。
		{level(9), none, false, 4},
		{level(-1), level(1), true, 4},
	}
	for i, c := range cases {
		if got := levelInt(imageBaseLevel(c.app, c.title, c.hasTitle)); got != c.want {
			t.Errorf("case %d: imageBaseLevel = %d, want %d", i, got, c.want)
		}
	}
}

// MARK: Host 特有

// 判定的顺序：范围可见性 → 图像授权 → 存在性 → 文字状态 → 整体等级 → 逐块。每一步都先于后面的全部。
func TestImageAccess_ChecksRunInTheDocumentedOrder(t *testing.T) {
	s := openStore(t)
	// 一条"每一项都不行"的感知数据：没有识别结果、应用是 L3、没有图像（已过期）。
	add(t, s, 0, "o-1", screen(0), noText(), appLevel(l3), titled("可见的标题", l1), ocrState("failed"))
	_, err := s.PurgeImages(ctxBg, at(50))
	noError(t, err)

	// 1. 没有范围授权：错误，先于一切。
	_, err = s.ObservationImage(ctxBg, imageAgent, "o-1", ImageReadOptions{})
	expectError(t, err, domain.ErrAccessDenied)
	// 2. 有范围授权、没有图像授权：先于存在性。
	grant(t, s, imageAgent, domain.ScopeObservation, domain.Personal, GrantOptions{})
	expectImageDenied(t, readImage(t, s, imageAgent, "o-1"), ImageDenialNotAuthorized)
	expectImageDenied(t, readImage(t, s, imageAgent, "missing"), ImageDenialNotAuthorized)
	// 3. 有图像授权：不存在的是 nil；存在的先报文字状态……
	imageGrant(t, s, domain.Personal)
	expectNoImage(t, readImage(t, s, imageAgent, "missing"))
	expectImageDenied(t, readImage(t, s, imageAgent, "o-1"), ImageDenialTextUnavailable)
	// 4. ……文字状态没问题之后是整体等级……
	exec(t, s, "UPDATE observation SET ocr_state = 'empty' WHERE id = 'o-1'")
	expectImageDenied(t, readImage(t, s, imageAgent, "o-1"), ImageDenialImageLevel)
	// 5. ……都通过了才报图像在不在。
	exec(t, s, "UPDATE context SET app_level = 1")
	expectImageUnavailable(t, readImage(t, s, imageAgent, "o-1"), ImageUnavailableExpired)
	expectImageUnavailable(t, readImage(t, s, owner, "o-1"), ImageUnavailableExpired)
}

// 遮挡失败不退回原图（不变式 31）：坐标落在图像之外的内容块遮不了，整张拒绝。
func TestImageAccess_MaskingFailureNeverFallsBackToTheOriginal(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0), blockLevels(nil, l4, nil), editObservation(func(o *ObservationWrite) {
		o.Blocks[1].Box = &Box{X: 3, Y: 3, Width: 0.1, Height: 0.1}
	}))
	result := readImage(t, s, imageEngine, "o-1")
	expectImageDenied(t, result, ImageDenialMaskingFailed)
	expectUnmasked(t, readImage(t, s, owner, "o-1"))
}

// 助手的图像授权恒为关闭（SyncAssistantGrants）：取不到图，也列不出有图的时刻。
func TestImageAccess_TheAssistantNeverGetsImages(t *testing.T) {
	s := openStore(t)
	add(t, s, 0, "o-1", screen(0), blockLevels(l0, l0, l0), appLevel(l0))
	noError(t, s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeObservation: domain.Personal}), at(0)))
	expectImageDenied(t, readImage(t, s, domain.Assistant(), "o-1"), ImageDenialNotAuthorized)
	frames, err := s.ObservationFrames(ctxBg, domain.Assistant(), at(0), at(10), 5)
	noError(t, err)
	equal(t, "frames", len(frames), 0)
}

// 短标识与完整标识等价（与 Observation 相同）。
func TestImageAccess_ShortIdentifiersResolve(t *testing.T) {
	s := openStore(t)
	id := "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
	add(t, s, 0, id, screen(0))
	expectUnmasked(t, readImage(t, s, owner, "3F2504E0"))
	expectUnmasked(t, readImage(t, s, owner, "3f2504e0"))
	expectNoImage(t, readImage(t, s, owner, "3F25"))
}
