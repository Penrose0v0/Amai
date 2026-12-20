package memorygen

import (
	"context"
	"regexp"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/toolloop"
)

// 人物工具与写入校验（ADR-0016）。对应 Tests/AmaiMemoryAgentTests/PersonToolsTests.swift（各测试标注 Swift 的测试名）。
// 合成数据；工具调用走完整路径（宿主的参数校验 → 工具 → Writer → 存储层）。

// wtScene 是一段合成的聊天与邮件：两个都叫"陈晓"的人、一个有两种称呼的人，以及一篇新闻里出现的名字。对应 Scene。
type wtScene struct {
	t                *testing.T
	store            *store.Store
	chat, mail, news []int64
}

func wtNewScene(t *testing.T) *wtScene {
	t.Helper()
	database := wtOpenStore(t)
	wtObserve(t, database, 10, "obs-chat", []wtLine{
		{"陈晓：下周二的组会改到三点", wtL1}, {"陈晓（牙科）：您的复诊预约在周五上午", wtL1},
		{"林溪：评测脚本我周四之前给你", wtL1},
	}, wtApp("Messages", "com.apple.MobileSMS"), wtTitle("消息"))
	wtObserve(t, database, 30, "obs-mail", []wtLine{
		{"发件人：Katherine Liu <kliu@example.edu>", wtL1}, {"Kate 说论文的第三节需要重写", wtL1},
		{"周远：和林溪一起把数据集整理完了", wtL1},
	}, wtApp("Mail", "com.apple.mail"), wtTitle("收件箱"))
	wtObserve(t, database, 50, "obs-news", []wtLine{
		{"某公司首席执行官王某某宣布新的产品计划", wtL0},
	}, wtApp("Safari", "com.apple.Safari"), wtTitle("新闻"))
	return &wtScene{
		t: t, store: database,
		chat: wtBlocks(t, database, "obs-chat"), mail: wtBlocks(t, database, "obs-mail"), news: wtBlocks(t, database, "obs-news"),
	}
}

// session 默认是日终运行（Scene.session 的默认值）。这次运行读过这三条感知数据（引用其中的内容块需要先读到）。
func (s *wtScene) session(options ...wtSessionOption) *wtSession {
	s.t.Helper()
	session := wtNewSession(s.t, s.store, append([]wtSessionOption{wtMode(ModeDayClose)}, options...)...)
	for _, id := range []string{"obs-chat", "obs-mail", "obs-news"} {
		session.call("get_observation", map[string]any{"id": id})
	}
	return session
}

// person 是 create_person 的参数；observation 为空时是 obs-chat。
func (s *wtScene) person(name, relationship string, block int64, observation string, extra map[string]any) map[string]any {
	if observation == "" {
		observation = "obs-chat"
	}
	arguments := map[string]any{
		"name": name, "relationship": relationship, "connection": "interaction", "privacy_level": 1,
		"evidence": []string{wtBlockRef(block), "o:" + observation},
	}
	for key, value := range extra {
		arguments[key] = value
	}
	return arguments
}

func (s *wtScene) people() int { return wtCount(s.t, s.store).people }

// 用户本人的操作发生在这次运行的写入（wtAt(130)）之后。
var wtUserNow = wtAt(140)

func wtPerson(t *testing.T, database *store.Store, id string) *store.PersonRecord {
	t.Helper()
	record, err := database.Person(wtCtx, wtOwner, id)
	if err != nil || record == nil {
		t.Fatalf("person %s: %v", id, err)
	}
	return record
}

func wtPersonLinks(t *testing.T, database *store.Store) map[string][]string {
	t.Helper()
	links, err := database.PersonLinks(wtCtx, wtOwner)
	if err != nil {
		t.Fatalf("person links: %v", err)
	}
	return links
}

func wtMust(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

// MARK: 身份（PersonIdentityToolTests）

// 同名不同人：已有同名档案时不表态不能新建；明确说是不同的人之后，两份档案并存。
// Swift: PersonToolsTests.swift:aNamesakeIsOnlyCreatedAfterAnExplicitDecision
func TestPersonTools_aNamesakeIsOnlyCreatedAfterAnExplicitDecision(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	advisor := wtPersonID(t, session.call("create_person", scene.person("陈晓", "导师", scene.chat[0], "", nil)))
	refused := session.call("create_person", scene.person("陈晓", "牙医", scene.chat[1], "", nil))
	session.expectRejected(refused, "possible_duplicate")
	if !wtContains(refused.Text, "[p:"+advisor+"]") || !wtContains(refused.Text, "distinct_from") {
		t.Errorf("refused = %s", refused.Text)
	}
	if got := scene.people(); got != 1 {
		t.Errorf("people = %d", got)
	}

	dentist := wtPersonID(t, session.call("create_person", scene.person("陈晓", "牙医", scene.chat[1], "", map[string]any{
		"distinct_from": []string{"p:" + advisor},
	})))
	if dentist == advisor {
		t.Errorf("dentist == advisor")
	}
	found := session.call("search_person", map[string]any{"query": "陈晓"})
	if !wtContains(found.Text, advisor) || !wtContains(found.Text, dentist) {
		t.Errorf("found = %s", found.Text)
	}
	if !wtContains(found.Text, "关系：导师") || !wtContains(found.Text, "关系：牙医") {
		t.Errorf("found = %s", found.Text)
	}
	// 别名撞上已有的名称同样要表态。
	alias := session.call("create_person", scene.person("陈医生", "牙医", scene.chat[1], "", map[string]any{"aliases": []string{"陈晓"}}))
	session.expectRejected(alias, "possible_duplicate")
}

// 同人不同称呼：给已有档案加别名，而不是再建一份；按新称呼找得到同一个人。
// Swift: PersonToolsTests.swift:aNewNameForAKnownPersonBecomesAnAlias
func TestPersonTools_aNewNameForAKnownPersonBecomesAnAlias(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	id := wtPersonID(t, session.call("create_person", scene.person("Katherine Liu", "导师", scene.mail[0], "obs-mail", map[string]any{
		"organization": "东都大学",
	})))
	updated := session.call("update_person", map[string]any{
		"id": "p:" + id, "add_aliases": []string{"Kate"}, "privacy_level": 1, "evidence": []string{wtBlockRef(scene.mail[1])},
	})
	session.expectAccepted(updated)
	found := session.call("search_person", map[string]any{"query": "Kate"})
	if !wtContains(found.Text, id) || !wtContains(found.Text, "别名：Kate") {
		t.Errorf("found = %s", found.Text)
	}
	if got := scene.people(); got != 1 {
		t.Errorf("people = %d", got)
	}
	// 再加一次同样的称呼、不给新内容：没有可改的。
	session.expectRejected(session.call("update_person", map[string]any{"id": id, "add_aliases": []string{"kate"}, "privacy_level": 1}), "nothing_to_change")
	// 修改内容必须有依据。
	session.expectRejected(session.call("update_person", map[string]any{"id": id, "role": "教授", "privacy_level": 1}), "missing_evidence")
	record := wtPerson(t, scene.store, id)
	if len(record.Aliases) != 1 || record.Aliases[0] != "Kate" {
		t.Errorf("aliases = %v", record.Aliases)
	}
	if got := record.Attributes[store.PersonAttributeOrganization]; got != "东都大学" {
		t.Errorf("organization = %q", got)
	}
	sources, err := scene.store.PersonSources(wtCtx, wtOwner, id)
	wtMust(t, err)
	if len(sources) != 2 {
		t.Errorf("sources = %+v", sources)
	}
}

// 多人共同参与的事：一条记忆关联多个人；其他分区的记忆同样可以关联。
// Swift: PersonToolsTests.swift:oneMemoryLinksSeveralPeopleAcrossCategories
func TestPersonTools_oneMemoryLinksSeveralPeopleAcrossCategories(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	lin := wtPersonID(t, session.call("create_person", scene.person("林溪", "研究室同学", scene.chat[2], "", nil)))
	zhou := wtPersonID(t, session.call("create_person", scene.person("周远", "研究室同学", scene.mail[2], "obs-mail", nil)))
	created := session.call("create_memory", map[string]any{
		"category": "work", "section": "Atlas", "text": "周远与林溪已经整理完评测用的数据集", "privacy_level": 1,
		"evidence": []string{wtBlockRef(scene.mail[2]), "o:obs-mail"}, "subject": "third_party", "people": []string{"p:" + lin, "[p:" + zhou + "]"},
	})
	if created.Outcome != toolloop.OutcomeOK {
		t.Fatalf("create_memory = %v: %s", created.Outcome, created.Text)
	}
	memory := wtMemoryID(t, created)
	linked, err := scene.store.PeopleLinkedTo(wtCtx, wtOwner, []string{memory})
	wtMust(t, err)
	ids := map[string]bool{}
	for _, person := range linked[memory] {
		ids[person.ID] = true
	}
	if len(ids) != 2 || !ids[lin] || !ids[zhou] {
		t.Errorf("linked people = %v", ids)
	}
	// 检索记忆时能看到已经关联了谁；只看未关联的时不再列出它。
	listed := session.call("search_memories", map[string]any{"categories": []string{"work"}})
	if !wtContains(listed.Text, "人物：") || !wtContains(listed.Text, "[p:"+lin+"]") {
		t.Errorf("listed = %s", listed.Text)
	}
	unlinked := session.call("search_memories", map[string]any{"categories": []string{"work"}, "unlinked_only": true})
	if wtContains(unlinked.Text, memory) {
		t.Errorf("unlinked = %s", unlinked.Text)
	}
	// 人物页列出各分区关联的记忆。
	profile := session.call("get_person", map[string]any{"id": lin})
	if !wtContains(profile.Text, memory) || !wtContains(profile.Text, "work / Atlas") {
		t.Errorf("profile = %s", profile.Text)
	}
	// 一次关联多条；已经关联的不重复。
	commitment := wtMemoryID(t, session.call("create_memory", map[string]any{
		"category": "social", "section": "约定", "text": "林溪答应周四之前把评测脚本发过来", "privacy_level": 1,
		"evidence": []string{wtBlockRef(scene.chat[2]), "o:obs-chat"}, "subject": "third_party",
	}))
	result := session.call("link_person_memory", map[string]any{"person_id": lin, "memory_ids": []string{commitment, memory}})
	session.expectAccepted(result)
	if !wtContains(result.Text, "1 条") || !wtContains(result.Text, "之前已经关联") {
		t.Errorf("link = %s", result.Text)
	}
}

// 身份不明确：没有可以"猜"的入口——关联必须给出确切的人物标识，新建必须有依据。
// Swift: PersonToolsTests.swift:nothingIsLinkedWithoutAnExplicitIdentity
func TestPersonTools_nothingIsLinkedWithoutAnExplicitIdentity(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	memory := wtMemoryID(t, session.call("create_memory", map[string]any{
		"category": "social", "section": "重要交流", "text": "陈晓把下周二的组会改到了三点", "privacy_level": 1,
		"evidence": []string{wtBlockRef(scene.chat[0]), "o:obs-chat"}, "subject": "third_party",
	}))
	// 写了一条提到名字的记忆，库里又有两个同名的人：不会自动关联到任何一个。
	for range 2 {
		_, err := scene.store.CreatePerson(wtCtx, store.PersonWrite{
			DisplayName: "陈晓", Privacy: store.InheritedPrivacy(store.Floor(domain.Personal)),
		}, nil, nil, domain.AuthorAgent("earlier"), wtUserNow)
		wtMust(t, err)
	}
	if links := wtPersonLinks(t, scene.store); len(links) != 0 {
		t.Errorf("links = %v", links)
	}
	// 用名字当标识：找不到。
	session.expectRejected(session.call("link_person_memory", map[string]any{"person_id": "陈晓", "memory_ids": []string{memory}}), "not_found")
	// 没有依据不能新建。
	bare := session.call("create_person", map[string]any{"name": "某位同事", "relationship": "同事", "connection": "relationship", "privacy_level": 1})
	session.expectRejected(bare, "missing_evidence")
	// 用记忆作依据可以（旧记忆没有证据时的唯一依据），并且同时关联。
	named, err := scene.store.PeopleNamed(wtCtx, wtOwner, []string{"陈晓"})
	wtMust(t, err)
	distinct := make([]string, len(named))
	for i, person := range named {
		distinct[i] = person.ID
	}
	fromMemory := session.call("create_person", map[string]any{
		"name": "陈晓", "relationship": "导师", "connection": "interaction", "privacy_level": 1, "memories": []string{memory},
		"distinct_from": distinct,
	})
	session.expectAccepted(fromMemory)
	if links := wtPersonLinks(t, scene.store)[memory]; len(links) != 1 || links[0] != wtPersonID(t, fromMemory) {
		t.Errorf("links of %s = %v", memory, links)
	}
}

// 只在内容里出现的人不建档案；档案里不写对他人的判断。
// Swift: PersonToolsTests.swift:bystandersAndJudgementsAreRefused
func TestPersonTools_bystandersAndJudgementsAreRefused(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	bystander := session.call("create_person", map[string]any{
		"name": "王某某", "relationship": "新闻里的人", "connection": "content_only", "privacy_level": 0,
		"evidence": []string{wtBlockRef(scene.news[0]), "o:obs-news"},
	})
	session.expectRejected(bystander, "not_a_contact")
	judged := session.call("create_person", scene.person("林溪", "同学，性格很固执，和用户关系不好", scene.chat[2], "", nil))
	session.expectRejected(judged, "social_inference")
	// 不在枚举里的 connection：宿主在参数校验时就拒绝，工具没有运行。
	invalid := session.call("create_person", scene.person("林溪", "同学", scene.chat[2], "", map[string]any{"connection": "friend"}))
	if invalid.Outcome == toolloop.OutcomeOK {
		t.Errorf("invalid connection accepted: %s", invalid.Text)
	}
	if got := scene.people(); got != 0 {
		t.Errorf("people = %d", got)
	}
}

// Swift: PersonToolsTests.swift:aRunCanOnlyCreateSoManyPeople
func TestPersonTools_aRunCanOnlyCreateSoManyPeople(t *testing.T) {
	scene := wtNewScene(t)
	policy := DefaultPolicy()
	policy.MaxNewPeoplePerRun = 2
	session := scene.session(wtPolicy(policy))
	session.expectAccepted(session.call("create_person", scene.person("林溪", "同学", scene.chat[2], "", nil)))
	session.expectAccepted(session.call("create_person", scene.person("周远", "同学", scene.mail[2], "obs-mail", nil)))
	session.expectRejected(session.call("create_person", scene.person("陈晓", "导师", scene.chat[0], "", nil)), "too_many_new_people")
}

// MARK: 用户的决定（PersonUserDecisionToolTests）

// 合并只能由用户确认：工具只留下建议；用户否决之后不能再提。
// Swift: PersonToolsTests.swift:mergeIsOnlyASuggestion
func TestPersonTools_mergeIsOnlyASuggestion(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	full := wtPersonID(t, session.call("create_person", scene.person("Katherine Liu", "导师", scene.mail[0], "obs-mail", nil)))
	short := wtPersonID(t, session.call("create_person", scene.person("Kate", "导师", scene.mail[1], "obs-mail", nil)))
	proposed := session.call("merge_person", map[string]any{"keep": full, "merge": short, "reason": "同一封邮件里发件人是 Katherine Liu，正文称她为 Kate"})
	session.expectAccepted(proposed)
	if !wtContains(proposed.Text, "等用户确认") {
		t.Errorf("proposed = %s", proposed.Text)
	}
	// 两份档案原样保持独立。
	if got := scene.people(); got != 2 {
		t.Errorf("people = %d", got)
	}
	if got := wtPerson(t, scene.store, short).Status; got != store.PersonActive {
		t.Errorf("status = %s", got)
	}
	pending, err := scene.store.PersonMerges(wtCtx, wtOwner, []store.PersonMergeStatus{store.PersonMergeProposed}, nil)
	wtMust(t, err)
	if len(pending) != 1 {
		t.Fatalf("pending = %+v", pending)
	}
	if pending[0].ProposedBy != "agent:"+session.runID {
		t.Errorf("proposed by = %s", pending[0].ProposedBy)
	}
	session.expectRejected(session.call("merge_person", map[string]any{"keep": full, "merge": full, "reason": "同一份"}), "same_person")

	wtMust(t, scene.store.RejectPersonMerge(wtCtx, pending[0].ID, wtUserNow))
	again := session.call("merge_person", map[string]any{"keep": short, "merge": full, "reason": "还是觉得是同一个人"})
	session.expectRejected(again, "user_protected")
	// 用户确认合并之后，旧标识指向保留的那份，工具会指出去向。
	other := scene.session()
	_, err = scene.store.MergePeople(wtCtx, full, short, domain.AuthorUser(), nil, wtUserNow)
	wtMust(t, err)
	stale := other.call("update_person", map[string]any{"id": short, "role": "教授", "privacy_level": 1, "evidence": []string{wtBlockRef(scene.mail[0])}})
	other.expectRejected(stale, "merged")
	if !wtContains(stale.Text, "[p:"+full+"]") {
		t.Errorf("stale = %s", stale.Text)
	}
}

// 用户改过的档案、用户解除或建立的关联、用户删除的档案：工具都不能改动。
// Swift: PersonToolsTests.swift:whatTheUserDecidedCannotBeChanged
func TestPersonTools_whatTheUserDecidedCannotBeChanged(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	lin := wtPersonID(t, session.call("create_person", scene.person("林溪", "研究室同学", scene.chat[2], "", nil)))
	memory := wtMemoryID(t, session.call("create_memory", map[string]any{
		"category": "social", "section": "约定", "text": "林溪答应周四之前把评测脚本发过来", "privacy_level": 1,
		"evidence": []string{wtBlockRef(scene.chat[2]), "o:obs-chat"}, "subject": "third_party", "people": []string{lin},
	}))
	// 用户改了档案：不能改写，仍然可以补充依据与关联记忆。
	_, err := scene.store.UpdatePerson(wtCtx, lin, store.PersonChange{
		MergeAttributes: map[string]string{store.PersonAttributeRelationship: "同门师妹"},
	}, nil, domain.AuthorUser(), wtUserNow)
	wtMust(t, err)
	rewrite := session.call("update_person", map[string]any{"id": lin, "relationship": "同事", "privacy_level": 1, "evidence": []string{wtBlockRef(scene.chat[2])}})
	session.expectRejected(rewrite, "user_protected")
	session.expectAccepted(session.call("update_person", map[string]any{"id": lin, "privacy_level": 1, "evidence": []string{wtBlockRef(scene.mail[2]), "o:obs-mail"}}))
	if got := wtPerson(t, scene.store, lin).Attributes[store.PersonAttributeRelationship]; got != "同门师妹" {
		t.Errorf("relationship = %q", got)
	}

	// 用户解除了关联：不能再关联。
	_, err = scene.store.UnlinkPersonMemory(wtCtx, lin, memory, domain.AuthorUser(), wtUserNow)
	wtMust(t, err)
	session.expectRejected(session.call("link_person_memory", map[string]any{"person_id": lin, "memory_ids": []string{memory}}), "user_protected")
	if links, ok := wtPersonLinks(t, scene.store)[memory]; ok {
		t.Errorf("links of %s = %v", memory, links)
	}
	// 用户建立的关联：不能解除。
	_, err = scene.store.LinkPersonMemory(wtCtx, lin, memory, domain.AuthorUser(), wtUserNow)
	wtMust(t, err)
	session.expectRejected(session.call("unlink_person_memory", map[string]any{"person_id": lin, "memory_id": memory}), "user_protected")
	session.expectRejected(session.call("unlink_person_memory", map[string]any{"person_id": lin, "memory_id": "m-00000000"}), "not_found")

	// 用户删除了档案：不能用同一个名字建回来；记忆还在。
	_, err = scene.store.DeletePerson(wtCtx, lin, domain.AuthorUser(), wtUserNow)
	wtMust(t, err)
	recreated := session.call("create_person", scene.person("林溪", "研究室同学", scene.chat[2], "", nil))
	session.expectRejected(recreated, "user_deleted")
	if record, err := scene.store.Memory(wtCtx, wtOwner, memory); err != nil || record == nil {
		t.Errorf("memory %s is gone: %v", memory, err)
	}
}

// Agent 自己建立的关联可以自己解除（关联错了人时）。
// Swift: PersonToolsTests.swift:agentsCanUndoTheirOwnAssociations
func TestPersonTools_agentsCanUndoTheirOwnAssociations(t *testing.T) {
	scene := wtNewScene(t)
	session := scene.session()
	lin := wtPersonID(t, session.call("create_person", scene.person("林溪", "研究室同学", scene.chat[2], "", nil)))
	memory := wtMemoryID(t, session.call("create_memory", map[string]any{
		"category": "social", "section": "重要交流", "text": "陈晓把下周二的组会改到了三点", "privacy_level": 1,
		"evidence": []string{wtBlockRef(scene.chat[0]), "o:obs-chat"}, "subject": "third_party", "people": []string{lin},
	}))
	session.expectAccepted(session.call("unlink_person_memory", map[string]any{"person_id": lin, "memory_id": memory}))
	if links := wtPersonLinks(t, scene.store); len(links) != 0 {
		t.Errorf("links = %v", links)
	}
	session.expectRejected(session.call("unlink_person_memory", map[string]any{"person_id": lin, "memory_id": memory}), "not_linked")
}

// MARK: 访问（PersonAccessToolTests）

var wtBareCodePattern = regexp.MustCompile(`^[a-z0-9_]{0,48}$`)

// 云端引擎没有授权时读不到人物，也写不了；有授权时读不到用户标为"不发给云端"的档案与记忆。
// Swift: PersonToolsTests.swift:theEngineSeesOnlyWhatItMayRead
func TestPersonTools_theEngineSeesOnlyWhatItMayRead(t *testing.T) {
	scene := wtNewScene(t)
	denied := wtNewSession(t, scene.store, wtCloud(), wtUnauthorized())
	if got := denied.call("search_person", map[string]any{}); !wtContains(got.Text, "没有读取人物档案的授权") {
		t.Errorf("search_person = %s", got.Text)
	}
	existing := wtCreateMemory(t, scene.store, store.MemoryWrite{
		Category: "social", Section: wtSection("关系"), Text: "林溪是研究室同学", Privacy: store.InheritedPrivacy(store.Floor(domain.Personal)),
	}, domain.AuthorImporter())
	denied.expectRejected(denied.call("create_person", map[string]any{
		"name": "林溪", "relationship": "同学", "connection": "interaction", "privacy_level": 1, "memories": []string{existing},
	}), "access_denied")
	if got := scene.people(); got != 0 {
		t.Errorf("people = %d", got)
	}

	session := scene.session(wtCloud())
	lin := wtPersonID(t, session.call("create_person", scene.person("林溪", "研究室同学", scene.chat[2], "", nil)))
	secret, err := scene.store.CreatePerson(wtCtx, store.PersonWrite{
		DisplayName: "苏禾", Privacy: wtFixed(domain.CloudProhibited, domain.BasisUser),
	}, nil, nil, domain.AuthorUser(), wtUserNow)
	wtMust(t, err)
	hidden := wtCreateMemory(t, scene.store, store.MemoryWrite{
		Category: "social", Section: wtSection("关系"), Text: "不发给云端的一条", Privacy: wtFixed(domain.CloudProhibited, domain.BasisUser),
	}, domain.AuthorUser())
	listing := session.call("search_person", map[string]any{})
	if !wtContains(listing.Text, lin) || wtContains(listing.Text, secret.ID) || wtContains(listing.Text, "苏禾") {
		t.Errorf("listing = %s", listing.Text)
	}
	if got := session.call("get_person", map[string]any{"id": secret.ID}); got.Outcome != toolloop.OutcomeToolError {
		t.Errorf("get_person L4 = %v: %s", got.Outcome, got.Text)
	}
	// 读不到的档案不能修改、不能关联；读不到的记忆不能关联到任何人。
	session.expectRejected(session.call("link_person_memory", map[string]any{"person_id": secret.ID, "memory_ids": []string{hidden}}), "not_found")
	session.expectRejected(session.call("link_person_memory", map[string]any{"person_id": lin, "memory_ids": []string{hidden}}), "not_found")
	// 同名提示也不会透露读不到的档案：与 L4 档案同名的人可以直接新建。
	session.expectAccepted(session.call("create_person", scene.person("苏禾", "朋友", scene.chat[2], "", nil)))
	// 被拒绝的写入在审计表里只有代码，没有名字。
	for _, write := range session.audit() {
		if reason := wtDeref(write.RejectReason); write.RejectReason != nil && !wtBareCodePattern.MatchString(reason) {
			t.Errorf("reject reason %q is not a bare code", reason)
		}
	}
	// 档案的等级不低于依据的等级，结果里告诉模型实际生效的等级。
	wtSetBlockPrivacy(t, scene.store, []int64{scene.mail[2]}, domain.Sensitive, domain.BasisUser)
	zhou := session.call("create_person", scene.person("周远", "同学", scene.mail[2], "obs-mail", map[string]any{"privacy_level": 0}))
	if !wtContains(zhou.Text, "L2") {
		t.Errorf("zhou = %s", zhou.Text)
	}
}

// "识别人物"运行只有读记忆、读证据与读写人物的工具，并且可以新建更多的人。
// Swift: PersonToolsTests.swift:theIdentificationRunHasARestrictedToolset
func TestPersonTools_theIdentificationRunHasARestrictedToolset(t *testing.T) {
	scene := wtNewScene(t)
	// 脚本里调用一个这次运行没有的工具（写活动）与一个有的工具（读记忆）。
	config := toolloop.DefaultScriptedConfig()
	config.PrincipalName = "tester"
	executor := toolloop.NewScriptedExecutor(config, func(_ context.Context, round int, _ []toolloop.Invocation) toolloop.Action {
		if round == 0 {
			return toolloop.Calls(
				toolloop.Call("search_memories", wtJSON(t, map[string]any{"categories": []string{"social"}, "unlinked_only": true})),
				toolloop.Call("upsert_activity", wtJSON(t, map[string]any{"title": "不该写进来的活动"})),
			)
		}
		return toolloop.FinishWith("done")
	})
	task := Task{
		Store: scene.store, Executor: executor, Language: LanguageZhHans, Location: time.UTC, Config: DefaultTaskConfig(),
		Now: func() time.Time { return wtAt(130) }, Logger: wtQuietLogger(),
	}
	outcome, err := task.Run(wtCtx, Run{Mode: ModePeople, Start: wtAt(60), End: wtAt(60)}, nil)
	wtMust(t, err)
	if outcome.Result.Status() != toolloop.StatusCompleted {
		t.Errorf("status = %v", outcome.Result.Status())
	}
	if got := outcome.Result.Record.ToolStats["search_memories"].Calls; got != 1 {
		t.Errorf("search_memories calls = %d", got)
	}
	if _, ok := outcome.Result.Record.ToolStats["upsert_activity"]; ok {
		t.Errorf("upsert_activity has tool stats")
	}
	runs, err := scene.store.RecentAgentRuns(wtCtx, wtOwner, 1)
	wtMust(t, err)
	if len(runs) != 1 || runs[0].Mode != "people" {
		t.Errorf("runs = %+v", runs)
	}
	// 这次运行没有写活动：时间线上不出现占位。
	if got := wtCount(t, scene.store).activities; got != 0 {
		t.Errorf("activities = %d", got)
	}

	session := wtNewSession(t, scene.store, wtMode(ModePeople))
	restricted, err := NewCatalog(ToolEnvironment{
		Store: scene.store, Ledger: session.ledger, Evidence: session.evidence, Writer: session.writer,
		Location: time.UTC, Language: LanguageZhHans, Policy: DefaultPolicy(),
	}, IdentificationToolNames)
	wtMust(t, err)
	names := map[string]bool{}
	for _, tool := range restricted.Tools() {
		names[tool.Name()] = true
	}
	if len(names) != len(IdentificationToolNames) {
		t.Errorf("tools = %v", names)
	}
	for name := range IdentificationToolNames {
		if !names[name] {
			t.Errorf("missing tool %s", name)
		}
	}
	for _, name := range []string{"create_memory", "update_memory", "retire_memory", "merge_memories", "upsert_activity"} {
		if names[name] {
			t.Errorf("tool %s is in the identification catalog", name)
		}
	}
	if !wtContains(TaskPrompt(Run{Mode: ModePeople, Start: wtBase, End: wtBase}, time.UTC), "人物识别运行") {
		t.Errorf("task prompt has no 人物识别运行")
	}
	if !wtContains(SystemPrompt(LanguageZhHans, false), "名字相同不等于同一个人") {
		t.Errorf("system prompt has no 名字相同不等于同一个人")
	}
}

// MARK: 调度（PeopleIdentificationSchedulerTests）
//
// identificationRunsOnDemand 移植在 scheduler_test.go（TestPersonTools_identificationRunsOnDemand）：它要用调度器。

// MARK: 系统提示（GenerationPromptPrivacyTests）

// 记忆生成的系统提示里的隐私等级说明（分类标准 p6）：按伤害定级、公开不改变等级、身份默认 1，以及六个主题的例子。
// Swift: PersonToolsTests.swift:theSystemPromptStatesP6AndTheTopicExamples
func TestPersonTools_theSystemPromptStatesP6AndTheTopicExamples(t *testing.T) {
	prompt := SystemPrompt(LanguageZhHans, false)
	for _, want := range []string{"合理可预见的伤害", "信息是否公开不改变等级", "具体的所属机构与研究室", "搜索抑郁症自测"} {
		if !wtContains(prompt, want) {
			t.Errorf("prompt has no %s", want)
		}
	}
	for _, unwanted := range []string{"公开依据", "他人的私人消息"} {
		if wtContains(prompt, unwanted) {
			t.Errorf("prompt has %s", unwanted)
		}
	}
	for _, name := range []string{"综合", "工作", "目标", "社交", "健康", "财务"} {
		if !wtContains(prompt, "- "+name+"：0 ") {
			t.Errorf("prompt has no examples for %s", name)
		}
	}
	example, ok := privacy.TopicExample("finance", domain.Sensitive)
	if !ok || !wtContains(prompt, example.ZH) {
		t.Errorf("prompt has no finance L2 example")
	}
}
