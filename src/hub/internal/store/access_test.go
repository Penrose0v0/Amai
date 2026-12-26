package store

import (
	"database/sql"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// MARK: BlockLevelAccessTests（StoreTests.swift）

// mixedStore：一张"截图"里同时有六种状态的内容：L0–L3、尚未分类、L4。
//
// 与 Swift 的夹具有一处不同：L3 的那一行原文是"保险箱口令 vault"，含凭据字样；Go 的摄入会复检并把它收紧成 L4，
// 所以这里换成不含凭据字样的"保险箱清单 vault"。L4 的那一行（"网银登录口令 banking"）不变。
func mixedStore(t *testing.T) *Store {
	t.Helper()
	s := openStore(t)
	mustWrite(t, s, capture(0,
		withText("公开的发布说明 release\n我的项目笔记 project\n工资条明细 salary\n保险箱清单 vault\n来历不明的一行 unknown\n网银登录口令 banking"),
		withLevels(l0, l1, l2, l3, nil, l4),
		withApp("Safari", "com.apple.Safari"), withTitle("混合页面"), withAppLevel(l1), withTitleLevel(l2),
	))
	return s
}

func grant(t *testing.T, s *Store, principal domain.Principal, scope domain.AccessScope, level domain.PrivacyLevel, opts GrantOptions) {
	t.Helper()
	noError(t, s.SetGrant(ctxBg, principal, scope, level, opts, at(0)))
}

// grantFully 开放活动或屏幕历史，连同六个类别：内容只受等级限制，与类别无关的测试用它（类别见 topics_test.go）。
func grantFully(t *testing.T, s *Store, principal domain.Principal, scope domain.AccessScope, level domain.PrivacyLevel, opts GrantOptions) {
	t.Helper()
	grant(t, s, principal, scope, level, opts)
	for _, category := range memoryCategories {
		grant(t, s, principal, domain.ScopeMemory(category), level, opts)
	}
}

func TestBlockLevelAccess_OwnerSeesEverything(t *testing.T) {
	s := mixedStore(t)
	detail := requireObservation(t, s, owner, "o-c-0.0")
	equal(t, "blocks", len(detail.Blocks), 6)
	equal(t, "partial", detail.IsPartial, false)
	equal(t, "title", str(detail.WindowTitle), "混合页面")
}

// 没有授权的外部主体得到的是明确的拒绝，不是空结果（不变式 19）。
func TestBlockLevelAccess_ExternalPrincipalWithoutGrantIsDenied(t *testing.T) {
	s := mixedStore(t)
	_, err := s.SearchObservations(ctxBg, cloud, NewObservationQuery())
	expectDenied(t, err, "external:claude", "observation")
	_, err = s.Observation(ctxBg, cloud, "o-c-0.0")
	expectError(t, err, domain.ErrAccessDenied)
	// 没有给出主体（零值）同样被拒绝：不存在"不带主体"的读取。
	_, err = s.Observation(ctxBg, domain.Principal{}, "o-c-0.0")
	expectError(t, err, domain.ErrAccessDenied)
	_, err = s.SearchObservations(ctxBg, domain.Principal{}, NewObservationQuery())
	expectError(t, err, domain.ErrAccessDenied)
}

// 核心：同一条感知数据里，低等级的内容可以被检索，高等级与未分类的内容逐块滤掉。
func TestBlockLevelAccess_ExternalPrincipalSeesOnlyTheBlocksItMayRead(t *testing.T) {
	s := mixedStore(t)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	detail := requireObservation(t, s, cloud, "o-c-0.0")
	equalSlices(t, "texts", blockTexts(detail.Blocks), []string{"公开的发布说明 release", "我的项目笔记 project"})
	equal(t, "partial", detail.IsPartial, true)
	equal(t, "app", str(detail.AppName), "Safari")
	// 标题是 L2：不返回。
	if detail.WindowTitle != nil || detail.RawRef != nil {
		t.Fatalf("title = %v, raw ref = %v", detail.WindowTitle, detail.RawRef)
	}

	// 关键词只命中看不到的块时，这条数据搜不到。
	for _, hidden := range []string{"salary", "vault", "unknown", "工资条", "banking"} {
		if n := len(search(t, s, cloud, keywords(hidden))); n != 0 {
			t.Fatalf("%s: %d hits", hidden, n)
		}
	}
	hits := search(t, s, cloud, keywords("project"))
	equal(t, "hits", len(hits), 1)
	equal(t, "hit partial", hits[0].IsPartial, true)
	if hits[0].WindowTitle != nil {
		t.Fatal("hidden title returned in a hit")
	}
	// 摘录只由可见的块拼成。
	for _, hidden := range []string{"salary", "vault", "unknown", "工资", "口令", "banking"} {
		if strings.Contains(hits[0].Excerpt, hidden) {
			t.Fatalf("%s leaked into the excerpt", hidden)
		}
	}
	// 可见的词与不可见的词取交集：不命中；不带关键词时照常返回这条数据。
	equal(t, "visible and hidden", len(search(t, s, cloud, keywords("project salary"))), 0)
	equal(t, "no keywords", len(search(t, s, cloud, nil)), 1)
}

// 窗口标题不能成为绕过的渠道：看不到的标题既不返回，也不能用来筛选（不变式 23）。
func TestBlockLevelAccess_HiddenMetadataCannotBeProbedThroughFilters(t *testing.T) {
	s := mixedStore(t)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	byTitle := func(q *ObservationQuery) { q.WindowTitle = "混合" }
	byApp := func(q *ObservationQuery) { q.AppName = "safari" }
	equal(t, "downstream by title", len(search(t, s, cloud, byTitle)), 0)
	equal(t, "owner by title", len(search(t, s, owner, byTitle)), 1)
	// 应用是 L1，可以筛选。
	equal(t, "downstream by app", len(search(t, s, cloud, byApp)), 1)
	// 把"用了这个应用"调成 L2 之后，应用名也不再可见、不可筛选。
	changed, err := s.SetContextPrivacy(ctxBg, "o-c-0.0", ContextApp, l2, domain.BasisUser, noOpts)
	noError(t, err)
	equal(t, "changed", changed, true)
	equal(t, "by app after raising", len(search(t, s, cloud, byApp)), 0)
	equal(t, "by bundle after raising", len(search(t, s, cloud, func(q *ObservationQuery) { q.BundleIDs = []string{"com.apple.Safari"} })), 0)
	if requireObservation(t, s, cloud, "o-c-0.0").AppName != nil {
		t.Fatal("hidden app name returned")
	}
}

// 没有任何可见内容的感知数据整条不返回，连"这个时刻有一条数据"也不透露（不变式 22）。
func TestBlockLevelAccess_ObservationsWithNothingVisibleAreNotReturned(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("只有敏感内容"), withLevels(l2), withAppLevel(l2)))
	mustWrite(t, s, capture(10, withText("尚未分类的内容"), withBundle("com.example.unknown")))
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	equal(t, "hits", len(search(t, s, cloud, nil)), 0)
	if observation(t, s, cloud, "o-c-0.0") != nil || observation(t, s, cloud, "o-c-10.0") != nil {
		t.Fatal("an observation with nothing visible was returned")
	}
	// 不存在的标识与不可见的数据是同一个结果。
	if observation(t, s, cloud, "no-such-observation") != nil {
		t.Fatal("a missing observation was returned")
	}
}

// 下游 Agent：L2 需要额外授权；L3 与 L4 不对任何下游 Agent 开放；未分类的内容在分类之前读不到（不变式 20、27）。
func TestBlockLevelAccess_DownstreamGrantsStopAtSensitiveAndNeedConfirmation(t *testing.T) {
	s := mixedStore(t)
	expectError(t, s.SetGrant(ctxBg, cloud, domain.ScopeObservation, domain.Sensitive, GrantOptions{}, at(0)), domain.ErrInvalidGrant)
	for _, level := range []domain.PrivacyLevel{domain.Restricted, domain.CloudProhibited} {
		err := s.SetGrant(ctxBg, cloud, domain.ScopeObservation, level, GrantOptions{SensitiveConfirmed: true}, at(0))
		expectError(t, err, domain.ErrInvalidGrant)
	}
	// 授权只给下游 Agent：用户本人、本机引擎、云端引擎都不走这个接口。
	for _, principal := range []domain.Principal{owner, local, domain.CloudEngine("claude")} {
		expectError(t, s.SetGrant(ctxBg, principal, domain.ScopeObservation, domain.Personal, GrantOptions{}, at(0)), domain.ErrInvalidGrant)
	}
	// 引擎范围留给云端引擎。
	expectError(t, s.SetGrant(ctxBg, cloud, domain.ScopeEngine, domain.Personal, GrantOptions{}, at(0)), domain.ErrInvalidGrant)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Sensitive, GrantOptions{SensitiveConfirmed: true})
	detail := requireObservation(t, s, cloud, "o-c-0.0")
	equalSlices(t, "levels", levelsOf(detail.Blocks), []int{0, 1, 2})
	equal(t, "title", str(detail.WindowTitle), "混合页面")
	for _, hidden := range []string{"vault", "unknown", "banking"} {
		equal(t, hidden, len(search(t, s, cloud, keywords(hidden))), 0)
	}
}

// 上限在读取时再钳制：授权表里的值即使被改大，没有确认的下游也不超过 L1，任何情况下都不超过 L2（不变式 20）。
func TestBlockLevelAccess_CeilingIsClampedAgainAtReadTime(t *testing.T) {
	s := mixedStore(t)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	exec(t, s, "UPDATE access_grant SET max_level = 4 WHERE principal = 'external:claude'")
	equalSlices(t, "unconfirmed", levelsOf(requireObservation(t, s, cloud, "o-c-0.0").Blocks), []int{0, 1})
	exec(t, s, "UPDATE access_grant SET sensitive_confirmed = 1 WHERE principal = 'external:claude'")
	equalSlices(t, "confirmed", levelsOf(requireObservation(t, s, cloud, "o-c-0.0").Blocks), []int{0, 1, 2})
}

// Amai 自己的引擎（本机或云端）读得到 L4 之外的全部内容，包括尚未分类的：L0–L3 是给下游 Agent 用的，不限制引擎（不变式 21）。
func TestBlockLevelAccess_EnginesReadEverythingExceptCloudProhibited(t *testing.T) {
	s := mixedStore(t)
	engine := domain.CloudEngine("claude")
	// 云端引擎必须先由用户选定（写下授权记录）。
	_, err := s.Observation(ctxBg, engine, "o-c-0.0")
	expectDenied(t, err, "engine:claude", "engine")
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	authorized, err := s.IsCloudEngineAuthorized(ctxBg, "claude")
	noError(t, err)
	equal(t, "authorized", authorized, true)
	for _, principal := range []domain.Principal{engine, local} {
		detail := requireObservation(t, s, principal, "o-c-0.0")
		equal(t, "blocks", len(detail.Blocks), 5)
		for _, b := range detail.Blocks {
			if strings.Contains(b.Text, "banking") {
				t.Fatal("an L4 block was returned to an engine")
			}
		}
		equal(t, "partial", detail.IsPartial, true)
		equal(t, "title", str(detail.WindowTitle), "混合页面")
		// 脱敏计数只给用户本人。
		equal(t, "redaction count", detail.RedactionCount, 0)
		equal(t, "banking", len(search(t, s, principal, keywords("banking"))), 0)
		equal(t, "unknown", len(search(t, s, principal, keywords("unknown"))), 1)
		equal(t, "vault", len(search(t, s, principal, keywords("vault"))), 1)
	}
	noError(t, s.RevokeCloudEngine(ctxBg, "claude"))
	_, err = s.SearchObservations(ctxBg, engine, NewObservationQuery())
	expectError(t, err, domain.ErrAccessDenied)
	// 图像是另一回事：默认不给云端。
	noError(t, s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	grants, err := s.Grants(ctxBg)
	noError(t, err)
	i := slices.IndexFunc(grants, func(g AccessGrant) bool { return g.Principal == "engine:claude" })
	if i < 0 || grants[i].AllowsImages {
		t.Fatalf("grants = %+v", grants)
	}
}

// 授权是按范围的：记忆分区的授权不等于能读感知数据。
func TestBlockLevelAccess_GrantsAreScoped(t *testing.T) {
	s := mixedStore(t)
	client := domain.External("mcp:atd")
	grant(t, s, client, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	_, err := s.SearchObservations(ctxBg, client, NewObservationQuery())
	expectError(t, err, domain.ErrAccessDenied)
	grants, err := s.Grants(ctxBg)
	noError(t, err)
	equalSlices(t, "grants", grants, []AccessGrant{{Principal: "external:mcp:atd", Scope: "memory:work", MaxLevel: domain.Personal}})
	has, err := s.HasAccess(ctxBg, client, domain.ScopeMemory("work"))
	noError(t, err)
	equal(t, "has memory access", has, true)
	has, err = s.HasAccess(ctxBg, client, domain.ScopeObservation)
	noError(t, err)
	equal(t, "has observation access", has, false)
	noError(t, s.RemoveGrant(ctxBg, client, domain.ScopeMemory("work")))
	grants, err = s.Grants(ctxBg)
	noError(t, err)
	equal(t, "grants after removal", len(grants), 0)
}

// 去重不共享权限：同样的文字在另一个上下文里是另一个内容块，各有等级（不变式 4）。
func TestBlockLevelAccess_SameTextInAnotherContextIsClassifiedSeparately(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("余额 12,000"), withLevels(l1), withApp("Xcode", "com.apple.dt.Xcode"), withAppLevel(l1)))
	mustWrite(t, s, capture(10, withText("余额 12,000"), withLevels(l2), withApp("Bank", "com.example.bank"), withAppLevel(l2)))
	equal(t, "blocks", stats(t, s).Blocks, 2)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	equalSlices(t, "apps", appNames(search(t, s, cloud, keywords("余额"))), []string{"Xcode"})
}

// 去重命中的块与上下文保留已有的等级：再次写入时带来的结论不覆盖它（不变式 4）。
func TestBlockLevelAccess_DedupHitsKeepTheLevelsAlreadyStored(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("同一行"), withTitle("同一个标题")))
	id := requireObservation(t, s, owner, "o-c-0.0").Blocks[0].ID
	_, err := s.SetBlockPrivacy(ctxBg, []int64{id}, l3, domain.BasisUser, noOpts)
	noError(t, err)
	_, err = s.SetContextPrivacy(ctxBg, "o-c-0.0", ContextTitle, l2, domain.BasisUser, noOpts)
	noError(t, err)
	// 同一个上下文、同一行，这次带着别的结论来，而且多了一行（内容不同，逐块去重）。
	expectWritten(t, mustWrite(t, s, capture(10, withText("同一行\n新的一行"), withLevels(l0, l0), withTitle("同一个标题"), withTitleLevel(l0))), 1, 1)
	detail := requireObservation(t, s, owner, "o-c-10.0")
	equalSlices(t, "levels", levelsOf(detail.Blocks), []int{3, 0})
	equal(t, "kept basis", *detail.Blocks[0].PrivacyBasis, domain.BasisUser)
	equal(t, "title level", levelInt(detail.TitlePrivacyLevel), 2)
}

func TestBlockLevelAccess_AutomaticClassificationDoesNotOverrideTheUser(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("第一行\n第二行")))
	ids := blockIDs(requireObservation(t, s, owner, "o-c-0.0").Blocks)
	_, err := s.SetBlockPrivacy(ctxBg, []int64{ids[0]}, l3, domain.BasisUser, noOpts)
	noError(t, err)
	changed, err := s.SetBlockPrivacy(ctxBg, ids, l0, domain.BasisAuto("t1"), noOpts)
	noError(t, err)
	equal(t, "changed", changed, 1)
	detail := requireObservation(t, s, owner, "o-c-0.0")
	equal(t, "user level", levelInt(detail.Blocks[0].PrivacyLevel), 3)
	equal(t, "user basis", *detail.Blocks[0].PrivacyBasis, domain.BasisUser)
	equal(t, "auto basis", *detail.Blocks[1].PrivacyBasis, domain.BasisAuto("t1"))
	// 用户自己可以再改；整条调整会覆盖各块与元数据。
	noError(t, s.SetObservationPrivacy(ctxBg, "o-c-0.0", l1, domain.BasisUser, noOpts))
	adjusted := requireObservation(t, s, owner, "o-c-0.0")
	equalSlices(t, "adjusted levels", levelsOf(adjusted.Blocks), []int{1, 1})
	equal(t, "adjusted app level", levelInt(adjusted.AppPrivacyLevel), 1)
}

// 没有声明经过本地 L4 检测的内容按 L4 保存：对任何模型都不可见，只有用户本人读得到（不变式 3）。
func TestBlockLevelAccess_ContentWithoutALocalCheckIsStoredAsCloudProhibited(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c", WallTime: at(0), MonoTime: 1, TriggerKind: "timer", Origin: "test",
		Observations: []ObservationWrite{{
			ID: "o", Scope: "display",
			Context: ContextWrite{AppName: Str("Xcode"), BundleID: Str("com.apple.dt.Xcode"), WindowTitle: Str("没检测过的标题")},
			Blocks:  []BlockWrite{{Text: "没检测过的一行"}}, OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	ownerView := requireObservation(t, s, owner, "o")
	equalSlices(t, "levels", levelsOf(ownerView.Blocks), []int{4})
	equal(t, "basis", *ownerView.Blocks[0].PrivacyBasis, domain.BasisCloudCheck("unchecked"))
	equal(t, "title level", levelInt(ownerView.TitlePrivacyLevel), 4)
	// 引擎只看得到"用了哪个应用"。
	engineView := requireObservation(t, s, local, "o")
	equal(t, "engine blocks", len(engineView.Blocks), 0)
	if engineView.WindowTitle != nil {
		t.Fatal("an unchecked title was returned to the engine")
	}
	equal(t, "engine app", str(engineView.AppName), "Xcode")
	equal(t, "engine search", len(search(t, s, local, keywords("没检测过"))), 0)
}

// 本地检测的规则升级后重新检测：只改写本地检测给的结论，模型与用户给的等级不动（不变式 11）。
func TestBlockLevelAccess_RecheckingOnlyRewritesTheLocalVerdicts(t *testing.T) {
	s := openStore(t)
	mustWrite(t, s, capture(0, withText("甲\n乙\n丙\n丁\n戊")))
	ids := blockIDs(requireObservation(t, s, owner, "o-c-0.0").Blocks)
	set := func(id int64, level *domain.PrivacyLevel, basis domain.PrivacyBasis) {
		t.Helper()
		_, err := s.SetBlockPrivacy(ctxBg, []int64{id}, level, basis, noOpts)
		noError(t, err)
	}
	set(ids[0], l1, domain.BasisUser)
	set(ids[1], l2, domain.BasisModel("claude"))
	set(ids[2], l4, domain.BasisCloudCheck("old"))
	// 全部是旧版本（"test"）检测的。
	pending := func(version string) []blockForCloudCheck {
		t.Helper()
		var out []blockForCloudCheck
		noError(t, s.read(ctxBg, func(tx *sql.Tx) error {
			var err error
			out, err = blocksNeedingCloudCheck(tx, recheckScope{current: version}, 0, 500)
			return err
		}))
		return out
	}
	before := pending("v2")
	var pendingIDs []int64
	for _, b := range before {
		pendingIDs = append(pendingIDs, b.id)
	}
	equalSlices(t, "pending", pendingIDs, ids)
	equal(t, "bundle", before[0].bundleID.String, "com.apple.dt.Xcode")
	n, err := s.BlocksNeedingCloudCheckCount(ctxBg, "v2")
	noError(t, err)
	equal(t, "pending count", n, 5)

	// 新规则：用户设的那块、模型分过类的那块都被检出；原先被旧规则判成 L4 的那块现在不算。
	changed, err := s.ApplyCloudCheck(ctxBg, []int64{ids[0], ids[1], ids[3]}, []int64{ids[2], ids[4]}, "v2")
	noError(t, err)
	equal(t, "changed", changed, 3)
	detail := requireObservation(t, s, owner, "o-c-0.0")
	equalSlices(t, "levels", levelsOf(detail.Blocks), []int{1, 4, -1, 4, -1})
	equal(t, "user basis kept", *detail.Blocks[0].PrivacyBasis, domain.BasisUser)
	equal(t, "new basis", *detail.Blocks[1].PrivacyBasis, domain.BasisCloudCheck("v2"))
	equal(t, "pending after", len(pending("v2")), 0)
	// 没检出时，模型给的 L0–L3 不被清掉。
	set(ids[4], l0, domain.BasisModel("claude"))
	_, err = s.ApplyCloudCheck(ctxBg, nil, []int64{ids[4]}, "v3")
	noError(t, err)
	equal(t, "model level kept", levelInt(requireObservation(t, s, owner, "o-c-0.0").Blocks[4].PrivacyLevel), 0)
}

// 规则升级后的整库重检（对应 ObservationBridge.recheckCloudProhibition）：没检测过的与旧版本检测的都按当前规则重判，
// 窗口标题同样；用户设定的不动。
func TestRecheckCloudProhibition_ReevaluatesEverythingNotCheckedByTheCurrentRules(t *testing.T) {
	s := openStore(t)
	// 没有声明检测过：入库时按 L4（unchecked）。
	mustWrite(t, s, SealedBatch{Capture: CaptureWrite{
		ID: "c", WallTime: at(0), MonoTime: 1, TriggerKind: "timer", Origin: "test",
		Observations: []ObservationWrite{{
			ID: "o", Scope: "window",
			Context:  ContextWrite{AppName: Str("Notes"), BundleID: Str("com.apple.Notes"), WindowTitle: Str("周报草稿")},
			Blocks:   []BlockWrite{{Text: "普通的一行"}, {Text: "我的 password 是 hunter2"}, {Text: "用户保护的一行"}},
			OCRState: "fresh", RedactionVersion: 1,
		}},
	}})
	ids := blockIDs(requireObservation(t, s, owner, "o").Blocks)
	_, err := s.SetBlockPrivacy(ctxBg, []int64{ids[2]}, l4, domain.BasisUser, noOpts)
	noError(t, err)

	processed, err := s.RecheckCloudProhibition(ctxBg, 2)
	noError(t, err)
	equal(t, "processed", processed, 4) // 一个上下文 + 三个块
	detail := requireObservation(t, s, owner, "o")
	equalSlices(t, "levels", levelsOf(detail.Blocks), []int{-1, 4, 4})
	equal(t, "user basis kept", *detail.Blocks[2].PrivacyBasis, domain.BasisUser)
	if detail.TitlePrivacyLevel != nil {
		t.Fatalf("title level = %v, want unclassified after the recheck", *detail.TitlePrivacyLevel)
	}
	// 引擎现在读得到放开的那一行与标题。
	engine := requireObservation(t, s, local, "o")
	equalSlices(t, "engine texts", blockTexts(engine.Blocks), []string{"普通的一行"})
	equal(t, "engine title", str(engine.WindowTitle), "周报草稿")
	// 再跑一遍没有可做的。
	processed, err = s.RecheckCloudProhibition(ctxBg, 2)
	noError(t, err)
	equal(t, "processed again", processed, 0)
}

// 只增加了应用的规则升级：由上一版检测过的内容不重算，只补上后来才加入名单的应用；上一版的 Node 自己标的 L4 不被放开。
func TestRecheckCloudProhibition_OnlyRevisitsAppsAddedSinceTheEarlierRules(t *testing.T) {
	s := openStore(t)
	batch := func(id, app, text string, verdict *domain.PrivacyVerdict) SealedBatch {
		return SealedBatch{Capture: CaptureWrite{
			ID: "c-" + id, WallTime: at(0), MonoTime: 1, TriggerKind: "timer", Origin: "test",
			Observations: []ObservationWrite{{
				ID: id, Scope: "window",
				Context:  ContextWrite{AppName: Str(app), BundleID: Str(app), WindowTitle: Str(id + " 的窗口"), CloudCheck: "rules-2"},
				Blocks:   []BlockWrite{{Text: text, CloudCheck: "rules-2", Privacy: verdict}},
				OCRState: "fresh", RedactionVersion: 2,
			}},
		}}
	}
	mustWrite(t, s, batch("vault", "KeePassXC.exe", "银行 · 用户名 someone", nil))
	mustWrite(t, s, batch("notes", "notepad.exe", "Node 自己标的一行", domain.Verdict(domain.CloudProhibited, domain.BasisCloudCheck("rules-2"))))
	// 上一版 Hub 存下的样子：名单里还没有 KeePassXC.exe。
	noError(t, s.write(ctxBg, func(tx *sql.Tx) error {
		_, err := tx.Exec(`UPDATE block SET privacy_level = NULL, privacy_basis = NULL, own_level = NULL, own_basis = NULL
			WHERE context_id IN (SELECT id FROM context WHERE bundle_id = 'KeePassXC.exe')`)
		if err == nil {
			_, err = tx.Exec("UPDATE context SET title_level = NULL, title_basis = NULL WHERE bundle_id = 'KeePassXC.exe'")
		}
		return err
	}))

	processed, err := s.RecheckCloudProhibition(ctxBg, 1)
	noError(t, err)
	equal(t, "processed", processed, 2) // KeePassXC 的一个标题与一个块
	vault := requireObservation(t, s, owner, "vault")
	equalSlices(t, "vault levels", levelsOf(vault.Blocks), []int{4})
	equal(t, "vault basis", *vault.Blocks[0].PrivacyBasis, domain.BasisCloudCheck(textrules.L4RulesVersion))
	equal(t, "vault title", levelInt(vault.TitlePrivacyLevel), 4)
	notes := requireObservation(t, s, owner, "notes")
	equalSlices(t, "notes levels", levelsOf(notes.Blocks), []int{4})
	equal(t, "notes basis", *notes.Blocks[0].PrivacyBasis, domain.BasisCloudCheck("rules-2"))

	processed, err = s.RecheckCloudProhibition(ctxBg, 1)
	noError(t, err)
	equal(t, "processed again", processed, 0)
}

// MARK: 访问过滤的 SQL 版与内存版交叉核对（§7.4）

func TestVisibility_SQLConditionAndInMemoryRuleAgree(t *testing.T) {
	s := openStore(t)
	visibilities := map[string]visibility{
		"none":       {},
		"everything": {kind: visibleEverything},
		"engine":     {kind: visibleEngine},
	}
	for ceiling := int64(0); ceiling <= 4; ceiling++ {
		visibilities[fmt.Sprintf("downstream<=%d", ceiling)] = visibility{kind: visibleDownstream, ceiling: ceiling}
	}
	// 类别：六个都不开放、只缺健康、各等级不同。
	for name, closed := range map[string][3]domain.Topics{
		"all closed": {63, 63, 63}, "no health": {16, 16, 16}, "work only, up to L1": {61, 61, 63}, "general closed above L0": {0, 1, 1},
	} {
		visibilities[name] = visibility{kind: visibleDownstream, ceiling: 2, closed: closed}
	}
	levels := []sql.NullInt64{{}}
	for l := int64(0); l <= 4; l++ {
		levels = append(levels, sql.NullInt64{Int64: l, Valid: true})
	}
	for name, vis := range visibilities {
		condition, args := vis.condition("lvl", "topics")
		activity, activityArgs := vis.activityCondition("")
		for _, level := range levels {
			for _, topics := range []sql.NullInt64{{}, {Valid: true}, {Int64: 2, Valid: true}, {Int64: 18, Valid: true}, {Int64: 16 | topicsByUser, Valid: true}} {
				var bySQL bool
				// 条件里的占位符在子查询的占位符之前。
				noError(t, s.readDB.QueryRow("SELECT "+condition+" FROM (SELECT CAST(? AS INTEGER) AS lvl, CAST(? AS INTEGER) AS topics)",
					append(slices.Clone(args), level, topics)...).Scan(&bySQL))
				if inMemory := vis.allows(level, topics); bySQL != inMemory {
					t.Fatalf("%s, level %v, topics %v: SQL says %v, in-memory rule says %v", name, level, topics, bySQL, inMemory)
				}
				for _, parts := range []sql.NullString{{}, {String: "[1,2,2,16]", Valid: true}, {String: "[1,16,2,2]", Valid: true}, {String: "[1,0,0,16]", Valid: true}, {String: "[0,0,0,0]", Valid: true}} {
					noError(t, s.readDB.QueryRow("SELECT "+activity+" FROM (SELECT CAST(? AS INTEGER) AS privacy_level, CAST(? AS INTEGER) AS topics, ? AS topic_parts)",
						append(slices.Clone(activityArgs), level, topics, parts)...).Scan(&bySQL))
					whole, some := vis.allowsActivity(level, topics, parts)
					if inMemory := whole || some != nil; bySQL != inMemory {
						t.Fatalf("%s, level %v, topics %v, parts %v: SQL says %v, in-memory rule says %v", name, level, topics, parts, bySQL, inMemory)
					}
				}
			}
		}
	}
	// 规则本身：引擎读不到 L4、读得到未分类；下游读不到未分类与上限之上。
	engine := visibility{kind: visibleEngine}
	downstream := visibility{kind: visibleDownstream, ceiling: 1}
	if engine.allowsLevel(l4) || !engine.allowsLevel(nil) || !engine.allowsLevel(l3) {
		t.Fatal("engine rule is wrong")
	}
	if downstream.allowsLevel(nil) || downstream.allowsLevel(l2) || !downstream.allowsLevel(l1) {
		t.Fatal("downstream rule is wrong")
	}
}

// MARK: AssistantAccessTests 里属于存储层的两条（AssistantAccessTests.swift）

// 同步：设置里没有的范围撤销，其余按上限写入；L2 记为已确认；只动助手自己的授权。
func TestAssistantAccess_SyncWritesTheSettingIntoTheGrantTable(t *testing.T) {
	s := openStore(t)
	grantFully(t, s, domain.External("mcp:desktop"), domain.ScopeActivity, domain.Personal, GrantOptions{})
	assistantGrants := func() []AccessGrant {
		t.Helper()
		grants, err := s.Grants(ctxBg)
		noError(t, err)
		return slices.DeleteFunc(grants, func(g AccessGrant) bool { return g.Principal != "assistant" })
	}
	noError(t, s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{
		domain.ScopeMemory("work"): domain.Personal, domain.ScopeMemory("finance"): domain.Sensitive, domain.ScopeActivity: domain.Shareable,
	}), at(0)))
	got := assistantGrants()
	byScope := map[string]AccessGrant{}
	for _, g := range got {
		byScope[g.Scope] = g
		equal(t, "images", g.AllowsImages, false)
	}
	equal(t, "scopes", len(byScope), 3)
	equal(t, "finance confirmed", byScope["memory:finance"].SensitiveConfirmed, true)
	equal(t, "work confirmed", byScope["memory:work"].SensitiveConfirmed, false)
	equal(t, "activity level", byScope["activity"].MaxLevel, domain.Shareable)

	noError(t, s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{
		domain.ScopeMemory("work"): domain.Sensitive,
	}), at(1)))
	got = assistantGrants()
	equal(t, "grants", len(got), 1)
	equal(t, "scope", got[0].Scope, "memory:work")
	equal(t, "level", got[0].MaxLevel, domain.Sensitive)
	// 外部 Agent 的授权不受影响。
	all, err := s.Grants(ctxBg)
	noError(t, err)
	if !slices.ContainsFunc(all, func(g AccessGrant) bool { return g.Principal == "external:mcp:desktop" }) {
		t.Fatal("an external grant was removed by the assistant sync")
	}
	noError(t, s.SyncAssistantGrants(ctxBg, domain.AssistantAccess{}, at(2)))
	equal(t, "grants after clearing", len(assistantGrants()), 0)
}

// v0.4.0 及更早的数据库没有"已设定"的标记：授权表里已有助手的授权就算设定过，初始值不覆盖它；设置的版本号不变。
func TestAssistantAccess_InitialValueKeepsGrantsWrittenBeforeTheMarkerExisted(t *testing.T) {
	s := openStore(t)
	grantFully(t, s, domain.Assistant(), domain.ScopeMemory("work"), domain.Shareable, GrantOptions{})
	before, err := s.Settings(ctxBg)
	noError(t, err)
	wider := domain.NewAssistantAccess(map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeMemory("work"): domain.Sensitive})
	for range 2 {
		applied, err := s.InitAssistantGrants(ctxBg, wider, at(1))
		noError(t, err)
		equal(t, "applied", applied, false)
	}
	equal(t, "level kept", count(t, s, "SELECT max_level FROM access_grant WHERE principal = 'assistant'"), int(domain.Shareable))
	after, err := s.Settings(ctxBg)
	noError(t, err)
	equal(t, "version", after.Version, before.Version)
	equal(t, "marker", after.Settings.AssistantAccessSet, true)
}

// 助手按下游规则读取：没有授权被拒绝；未分类读不到；上限之上读不到。
// Swift 的这条测试用的是记忆（派生数据，不在这次移植的范围）；这里用感知数据验证同一条规则。
func TestAssistantAccess_TheAssistantFollowsDownstreamRules(t *testing.T) {
	s := mixedStore(t)
	assistant := domain.Assistant()
	_, err := s.SearchObservations(ctxBg, assistant, NewObservationQuery())
	expectDenied(t, err, "assistant", "observation")
	open := func(level domain.PrivacyLevel) {
		ceilings := map[domain.AccessScope]domain.PrivacyLevel{domain.ScopeObservation: level}
		for _, category := range memoryCategories {
			ceilings[domain.ScopeMemory(category)] = level
		}
		noError(t, s.SyncAssistantGrants(ctxBg, domain.NewAssistantAccess(ceilings), at(0)))
	}
	open(domain.Personal)
	detail := requireObservation(t, s, assistant, "o-c-0.0")
	equalSlices(t, "levels", levelsOf(detail.Blocks), []int{0, 1})
	equal(t, "unclassified", len(search(t, s, assistant, keywords("unknown"))), 0)
	equal(t, "above the ceiling", len(search(t, s, assistant, keywords("salary"))), 0)
	// 开放到 L2（同步时记为已确认）之后读得到 L2，仍读不到 L3、未分类与 L4。
	open(domain.Sensitive)
	equalSlices(t, "levels at L2", levelsOf(requireObservation(t, s, assistant, "o-c-0.0").Blocks), []int{0, 1, 2})
}

// 披露的概况：返回给主体的内容里的最高等级与是否含未分类的内容。读到过什么由宿主记录。
func TestDisclosure_ReportsWhatWasActuallyReturned(t *testing.T) {
	s := mixedStore(t)
	grantFully(t, s, cloud, domain.ScopeObservation, domain.Personal, GrantOptions{})
	downstream := requireObservation(t, s, cloud, "o-c-0.0").Disclosure
	equal(t, "downstream max", levelInt(downstream.MaxLevel), 1)
	equal(t, "downstream unclassified", downstream.IncludesUnclassified, false)
	engine := requireObservation(t, s, local, "o-c-0.0").Disclosure
	equal(t, "engine max", levelInt(engine.MaxLevel), 3)
	equal(t, "engine unclassified", engine.IncludesUnclassified, true)
	ownerHit := search(t, s, owner, nil)[0].Disclosure
	equal(t, "owner max", levelInt(ownerHit.MaxLevel), 4)
}
