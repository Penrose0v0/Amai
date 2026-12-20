package store

import (
	"errors"
	"maps"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 人物档案、人物与记忆的关联、合并与撤销、访问控制、生命周期与迁移（ADR-0016）。全部是合成数据。
// 与 Tests/AmaiStoreTests/PeopleTests.swift 一一对应。

// MARK: 夹具

// ppStore 包一层存储：Swift 的写入默认取 Date()（每次调用都比上一次晚），这里用一个只增不减的时钟代替，
// 让"先后"在没有真实时间的测试里仍然成立。时钟从 at(50000) 起，晚于测试里所有的感知数据。
type ppStore struct {
	t    *testing.T
	s    *Store
	tick float64
}

func ppOpen(t *testing.T) *ppStore {
	t.Helper()
	return &ppStore{t: t, s: openStore(t)}
}

func (p *ppStore) now() time.Time {
	p.tick++
	return at(50_000 + p.tick)
}

// ppUserFixed：用户新建时直接给定的等级（Swift 的 .fixed(PrivacyVerdict(level: .personal, basis: .user))）。
var ppUserFixed = FixedPrivacy(domain.PrivacyVerdict{Level: l1, Basis: domain.BasisUser})

type ppPersonSpec struct {
	write    PersonWrite
	sources  []EvidenceTarget
	memories []string
	author   domain.WriteAuthor
}

type ppPersonOption func(*ppPersonSpec)

func ppAliases(aliases ...string) ppPersonOption {
	return func(p *ppPersonSpec) { p.write.Aliases = aliases }
}
func ppAttributes(attributes map[string]string) ppPersonOption {
	return func(p *ppPersonSpec) { p.write.Attributes = attributes }
}
func ppSources(sources ...EvidenceTarget) ppPersonOption {
	return func(p *ppPersonSpec) { p.sources = sources }
}
func ppMemories(ids ...string) ppPersonOption {
	return func(p *ppPersonSpec) { p.memories = ids }
}
func ppPrivacy(privacy DerivedPrivacy) ppPersonOption {
	return func(p *ppPersonSpec) { p.write.Privacy = privacy }
}
func ppBy(author domain.WriteAuthor) ppPersonOption {
	return func(p *ppPersonSpec) { p.author = author }
}

// tryAdd 对应 Swift 的 addPerson：默认继承 L1、由 agent 写入。
func (p *ppStore) tryAdd(name string, opts ...ppPersonOption) (PersonRecord, error) {
	spec := ppPersonSpec{write: PersonWrite{DisplayName: name, Privacy: inherited(l1)}, author: agent}
	for _, o := range opts {
		o(&spec)
	}
	return p.s.CreatePerson(ctxBg, spec.write, spec.sources, spec.memories, spec.author, p.now())
}

func (p *ppStore) add(name string, opts ...ppPersonOption) PersonRecord {
	p.t.Helper()
	record, err := p.tryAdd(name, opts...)
	noError(p.t, err)
	return record
}

// memory 对应 Swift 的 addMemory(_:category:section:privacy:)：默认继承 L1、由 agent 写入。
func (p *ppStore) memory(text, category, section string, privacy ...DerivedPrivacy) string {
	p.t.Helper()
	opts := []memoryOption{memCategory(category), memSection(section)}
	if len(privacy) > 0 {
		opts = append(opts, memPrivacy(privacy[0]))
	}
	return addMemory(p.t, p.s, memoryWrite(text, opts...), nil, agent)
}

func (p *ppStore) tryLink(person, memory string, author domain.WriteAuthor) (PersonLinkOutcome, error) {
	return p.s.LinkPersonMemory(ctxBg, person, memory, author, p.now())
}

func (p *ppStore) link(person, memory string, author domain.WriteAuthor) PersonLinkOutcome {
	p.t.Helper()
	outcome, err := p.tryLink(person, memory, author)
	noError(p.t, err)
	return outcome
}

func (p *ppStore) tryUnlink(person, memory string, author domain.WriteAuthor) (bool, error) {
	return p.s.UnlinkPersonMemory(ctxBg, person, memory, author, p.now())
}

func (p *ppStore) unlink(person, memory string, author domain.WriteAuthor) bool {
	p.t.Helper()
	unlinked, err := p.tryUnlink(person, memory, author)
	noError(p.t, err)
	return unlinked
}

func (p *ppStore) tryUpdate(id string, change PersonChange, author domain.WriteAuthor) (bool, error) {
	return p.s.UpdatePerson(ctxBg, id, change, nil, author, p.now())
}

func (p *ppStore) update(id string, change PersonChange, author domain.WriteAuthor) bool {
	p.t.Helper()
	changed, err := p.tryUpdate(id, change, author)
	noError(p.t, err)
	return changed
}

func (p *ppStore) addSources(id string, author domain.WriteAuthor, sources ...EvidenceTarget) int {
	p.t.Helper()
	added, err := p.s.AddPersonSources(ctxBg, id, sources, author, p.now())
	noError(p.t, err)
	return added
}

func (p *ppStore) setPrivacy(id string, level domain.PrivacyLevel) {
	p.t.Helper()
	noError(p.t, p.s.SetPersonPrivacy(ctxBg, id, level))
}

func (p *ppStore) setMemoryPrivacy(id string, level domain.PrivacyLevel) {
	p.t.Helper()
	noError(p.t, p.s.SetMemoryPrivacy(ctxBg, id, level))
}

// person 读取一份档案；不存在或看不到时为 nil。
func (p *ppStore) person(principal domain.Principal, id string) *PersonRecord {
	p.t.Helper()
	record, err := p.s.Person(ctxBg, principal, id)
	noError(p.t, err)
	return record
}

func (p *ppStore) mustPerson(principal domain.Principal, id string) PersonRecord {
	p.t.Helper()
	record := p.person(principal, id)
	if record == nil {
		p.t.Fatalf("person %s is missing for %s", id, principal.Identifier())
	}
	return *record
}

// level 返回用户本人读到的档案等级（整数写法；未分类是 -1）。
func (p *ppStore) level(id string) int {
	p.t.Helper()
	return levelInt(p.mustPerson(owner, id).PrivacyLevel)
}

// memoryIDs 对应 Swift 的 memoryIds(of:as:)：档案必须读得到；结果按集合比较。
func (p *ppStore) memoryIDs(principal domain.Principal, person string) []string {
	p.t.Helper()
	records, found, err := p.s.MemoriesOfPerson(ctxBg, principal, person)
	noError(p.t, err)
	if !found {
		p.t.Fatalf("person %s is missing for %s", person, principal.Identifier())
	}
	return memoryIDs(records)
}

func (p *ppStore) search(principal domain.Principal, keywords string) []PersonRecord {
	p.t.Helper()
	query := NewPersonQuery()
	query.Keywords = keywords
	records, err := p.s.SearchPeople(ctxBg, principal, query)
	noError(p.t, err)
	return records
}

func (p *ppStore) named(principal domain.Principal, names ...string) []PersonRecord {
	p.t.Helper()
	records, err := p.s.PeopleNamed(ctxBg, principal, names)
	noError(p.t, err)
	return records
}

func (p *ppStore) overview(principal domain.Principal) []PersonOverview {
	p.t.Helper()
	overviews, err := p.s.PeopleOverview(ctxBg, principal)
	noError(p.t, err)
	return overviews
}

func (p *ppStore) linkedTo(principal domain.Principal, memories ...string) map[string][]PersonRecord {
	p.t.Helper()
	result, err := p.s.PeopleLinkedTo(ctxBg, principal, memories)
	noError(p.t, err)
	return result
}

func (p *ppStore) links() map[string][]string {
	p.t.Helper()
	result, err := p.s.PersonLinks(ctxBg, owner)
	noError(p.t, err)
	return result
}

func (p *ppStore) sources(id string) []EvidenceLink {
	p.t.Helper()
	sources, err := p.s.PersonSources(ctxBg, owner, id)
	noError(p.t, err)
	return sources
}

func (p *ppStore) propose(keeping, merging string, reason *string) PersonMergeRecord {
	p.t.Helper()
	record, err := p.s.ProposePersonMerge(ctxBg, keeping, merging, reason, agent, p.now())
	noError(p.t, err)
	return record
}

// merge：用户合并两份档案（proposal 为 nil 时新记一条）。
func (p *ppStore) merge(keeping, merging string, proposal *int64) PersonMergeRecord {
	p.t.Helper()
	record, err := p.s.MergePeople(ctxBg, keeping, merging, user, proposal, p.now())
	noError(p.t, err)
	return record
}

func (p *ppStore) undo(id int64) {
	p.t.Helper()
	noError(p.t, p.s.UndoPersonMerge(ctxBg, id, p.now()))
}

// merges：Swift 的 personMerges(as: .owner) 默认只看待确认的。
func (p *ppStore) merges(involving *string, statuses ...PersonMergeStatus) []PersonMergeRecord {
	p.t.Helper()
	if len(statuses) == 0 {
		statuses = []PersonMergeStatus{PersonMergeProposed}
	}
	records, err := p.s.PersonMerges(ctxBg, owner, statuses, involving)
	noError(p.t, err)
	return records
}

func (p *ppStore) mergedInto(id string) []PersonRecord {
	p.t.Helper()
	records, err := p.s.ProfilesMergedInto(ctxBg, owner, id)
	noError(p.t, err)
	return records
}

func ppPersonIDs(records []PersonRecord) []string {
	out := make([]string, len(records))
	for i, r := range records {
		out[i] = r.ID
	}
	return out
}

func ppOverviewIDs(overviews []PersonOverview) []string {
	out := make([]string, len(overviews))
	for i, o := range overviews {
		out[i] = o.Person.ID
	}
	return out
}

func ppKeys[V any](m map[string]V) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	return out
}

func ppSourceStates(sources []EvidenceLink) []LinkState {
	out := make([]LinkState, len(sources))
	for i, s := range sources {
		out[i] = s.State
	}
	return out
}

func ppEqualAttributes(t *testing.T, what string, got, want map[string]string) {
	t.Helper()
	if len(got) == 0 && len(want) == 0 {
		return
	}
	if !maps.Equal(got, want) {
		t.Fatalf("%s = %v, want %v", what, got, want)
	}
}

// ppUserProtected 对应 Swift 的 isUserProtected：这次写入因为用户修改保护被拒绝。
func ppUserProtected(t *testing.T, what string, err error) {
	t.Helper()
	if !errors.Is(err, domain.ErrUserProtected) {
		t.Fatalf("%s: error = %v, want user-protected", what, err)
	}
}

// ppRefused 对应 Swift 的 #expect(throws: StoreError.self)，并核对错误的种类。
func ppRefused(t *testing.T, what string, err, kind error) {
	t.Helper()
	var se *domain.Error
	if !errors.As(err, &se) {
		t.Fatalf("%s: error = %v, want a store error", what, err)
	}
	if !errors.Is(err, kind) {
		t.Fatalf("%s: error = %v, want %v", what, err, kind)
	}
}

var ppUUID = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// MARK: PersonIdentityTests（身份）

// 同名不同人：存储层不按名字去重，两份档案各有各的标识与关联。
func TestPersonIdentity_TwoPeopleWithTheSameNameStaySeparate(t *testing.T) {
	p := ppOpen(t)
	advisor := p.add("陈晓", ppAttributes(map[string]string{PersonAttributeRelationship: "导师"}))
	dentist := p.add("陈晓", ppAttributes(map[string]string{PersonAttributeRelationship: "牙医"}))
	if advisor.ID == dentist.ID {
		t.Fatalf("both profiles share the id %s", advisor.ID)
	}
	if !ppUUID.MatchString(advisor.ID) {
		t.Fatalf("id %q is not a UUID", advisor.ID)
	}
	meeting := p.memory("与陈晓约定每两周讨论一次论文进度", "social", "约定")
	checkup := p.memory("陈晓建议半年后复查", "health", "就医")
	p.link(advisor.ID, meeting, agent)
	p.link(dentist.ID, checkup, agent)
	sameSet(t, "advisor memories", p.memoryIDs(owner, advisor.ID), []string{meeting})
	sameSet(t, "dentist memories", p.memoryIDs(owner, dentist.ID), []string{checkup})
	// 按名字查，两个人都在结果里：是不是同一个人由调用方判断。
	sameSet(t, "named", ppPersonIDs(p.named(owner, "陈晓")), []string{advisor.ID, dentist.ID})
	equal(t, "search hits", len(p.search(owner, "陈晓")), 2)
}

// 同人不同称呼：别名与显示名称一样可以检索，也算"同名"的提示。
func TestPersonIdentity_AliasesFindTheSamePerson(t *testing.T) {
	p := ppOpen(t)
	person := p.add("Katherine Liu", ppAliases("Kate", "刘老师", " kate "))
	equalSlices(t, "aliases", person.Aliases, []string{"Kate", "刘老师"})
	for _, keyword := range []string{"Kate", "刘老师", "Katherine"} {
		equalSlices(t, "search "+keyword, ppPersonIDs(p.search(owner, keyword)), []string{person.ID})
	}
	equalSlices(t, "named KATE", ppPersonIDs(p.named(owner, "KATE")), []string{person.ID})
	equal(t, "named Kat", len(p.named(owner, "Kat")), 0)
	// 改了显示名称：旧名称留作别名。
	p.update(person.ID, PersonChange{DisplayName: Str("刘凯瑟琳")}, user)
	renamed := p.mustPerson(owner, person.ID)
	equal(t, "display name", renamed.DisplayName, "刘凯瑟琳")
	found := false
	for _, alias := range renamed.Aliases {
		found = found || alias == "Katherine Liu"
	}
	if !found {
		t.Fatalf("aliases = %v, want the old display name among them", renamed.Aliases)
	}
	revisions, err := p.s.PersonRevisions(ctxBg, owner, person.ID)
	noError(t, err)
	names := make([]string, len(revisions))
	for i, r := range revisions {
		names[i] = r.DisplayName
	}
	equalSlices(t, "revision names", names, []string{"Katherine Liu"})
}

// 多人共同参与的事：一条记忆关联多个人；跨分区的记忆都可以关联。
func TestPersonIdentity_OneMemoryCanBelongToSeveralPeopleAcrossCategories(t *testing.T) {
	p := ppOpen(t)
	a := p.add("林溪")
	b := p.add("周远")
	dinner := p.memory("与林溪、周远约好周五聚餐", "social", "约定")
	project := p.memory("林溪负责评测脚本", "work", "Atlas")
	goal := p.memory("和周远一起报名半程马拉松", "goals", "计划")
	for _, pair := range [][2]string{{a.ID, dinner}, {b.ID, dinner}, {a.ID, project}, {b.ID, goal}} {
		equal(t, "link outcome", p.link(pair[0], pair[1], agent), PersonLinked)
	}
	equal(t, "second link", p.link(a.ID, dinner, agent), PersonAlreadyLinked)
	sameSet(t, "a memories", p.memoryIDs(owner, a.ID), []string{dinner, project})
	sameSet(t, "b memories", p.memoryIDs(owner, b.ID), []string{dinner, goal})
	owners := p.linkedTo(owner, dinner, project, goal)
	sameSet(t, "dinner owners", ppPersonIDs(owners[dinner]), []string{a.ID, b.ID})
	equalSlices(t, "project owners", ppPersonIDs(owners[project]), []string{a.ID})
	equal(t, "dinner link count", len(p.links()[dinner]), 2)
	memoryCount := -1
	for _, o := range p.overview(owner) {
		if o.Person.ID == a.ID {
			memoryCount = o.MemoryCount
		}
	}
	equal(t, "a memory count", memoryCount, 2)
}

func TestPersonIdentity_InvalidProfilesAreRefused(t *testing.T) {
	p := ppOpen(t)
	_, err := p.tryAdd("   ")
	ppRefused(t, "blank name", err, domain.ErrInvalidWrite)
	_, err = p.tryAdd(strings.Repeat("长", 200))
	ppRefused(t, "overlong name", err, domain.ErrInvalidWrite)
	// 规则写入者（不经模型的代码路径）不能建人物。
	_, err = p.tryAdd("某人", ppBy(domain.AuthorSystem("rule:test")))
	ppRefused(t, "system author", err, domain.ErrInvalidWrite)
	// Agent 不能直接给定等级，也不能声明 L4。
	_, err = p.tryAdd("某人", ppPrivacy(fixed(l1)))
	ppRefused(t, "fixed level by an agent", err, domain.ErrInvalidWrite)
	_, err = p.tryAdd("某人", ppPrivacy(inherited(l4)))
	ppRefused(t, "declared L4", err, domain.ErrInvalidWrite)
	equal(t, "person rows", rowCount(t, p.s, "person"), 0)
}

// MARK: PersonProtectionTests（用户修改保护）

func TestPersonProtection_AgentsCannotRewriteOrDeleteWhatTheUserTouched(t *testing.T) {
	p := ppOpen(t)
	mine := p.add("苏禾", ppPrivacy(ppUserFixed), ppBy(user))
	edited := p.add("何川")
	p.update(edited.ID, PersonChange{Attributes: map[string]string{PersonAttributeRelationship: "室友"}}, user)
	for _, id := range []string{mine.ID, edited.ID} {
		_, err := p.tryUpdate(id, PersonChange{DisplayName: Str("别的名字")}, agent)
		ppUserProtected(t, "update", err)
		_, err = p.s.DeletePerson(ctxBg, id, agent, p.now())
		ppUserProtected(t, "delete", err)
	}
	// 关联记忆与补充来源不受限。
	mustWrite(t, p.s, capture(0, withText("苏禾：周末一起去爬山吗")))
	block := blockIDsOf(t, p.s, "o-c-0.0")[0]
	memory := p.memory("苏禾约周末爬山", "social", "约定")
	equal(t, "link by agent", p.link(mine.ID, memory, agent), PersonLinked)
	equal(t, "sources added", p.addSources(mine.ID, agent, BlockTarget(block)), 1)
	sources := p.sources(mine.ID)
	equal(t, "sources", len(sources), 1)
	equal(t, "source target", sources[0].Target, BlockTarget(block))
	// 没有被用户动过的档案，Agent 可以改。
	plain := p.add("唐宁")
	equal(t, "agent update", p.update(plain.ID, PersonChange{Aliases: []string{"Tang"}}, agent), true)
}

// 用户解除的关联，Agent 不能再建立；用户建立的关联，Agent 不能解除。
func TestPersonProtection_UserDecisionsAboutAssociationsStick(t *testing.T) {
	p := ppOpen(t)
	person := p.add("苏禾")
	wrong := p.memory("这条其实说的是另一个人", "social", "关系")
	right := p.memory("苏禾是大学同学", "social", "关系")
	p.link(person.ID, wrong, agent)
	equal(t, "unlink by user", p.unlink(person.ID, wrong, user), true)
	equal(t, "memories after unlink", len(p.memoryIDs(owner, person.ID)), 0)
	_, err := p.tryLink(person.ID, wrong, agent)
	ppUserProtected(t, "relink by agent", err)
	if _, linked := p.links()[wrong]; linked {
		t.Fatal("the rejected association is still listed")
	}
	// 记忆本身不受影响。
	requireMemory(t, p.s, owner, wrong)
	// 用户自己可以重新关联。
	equal(t, "relink by user", p.link(person.ID, wrong, user), PersonLinked)

	p.link(person.ID, right, user)
	_, err = p.tryUnlink(person.ID, right, agent)
	ppUserProtected(t, "unlink by agent", err)
	sameSet(t, "memories", p.memoryIDs(owner, person.ID), []string{wrong, right})
	// Agent 建立的关联，Agent 可以解除。
	other := p.memory("苏禾下个月搬家", "social", "重要交流")
	p.link(person.ID, other, agent)
	equal(t, "agent unlinks its own", p.unlink(person.ID, other, agent), true)
	equal(t, "agent relinks its own", p.link(person.ID, other, agent), PersonLinked)
}

// 用户删除的档案不会被 Agent 用同一个名字建回来；关联的记忆留着。
func TestPersonProtection_DeletedProfilesAreNotRecreatedByAgents(t *testing.T) {
	p := ppOpen(t)
	person := p.add("方野", ppAliases("老方"))
	memory := p.memory("方野推荐了一本书", "social", "重要交流")
	p.link(person.ID, memory, agent)
	deleted, err := p.s.DeletePerson(ctxBg, person.ID, user, p.now())
	noError(t, err)
	equal(t, "deleted", deleted, true)
	if p.person(owner, person.ID) != nil {
		t.Fatal("the deleted profile is still readable")
	}
	requireMemory(t, p.s, owner, memory)
	equal(t, "person_memory rows", rowCount(t, p.s, "person_memory"), 0)
	_, err = p.tryAdd("方野")
	ppUserProtected(t, "recreate by name", err)
	_, err = p.tryAdd("老方")
	ppUserProtected(t, "recreate by alias", err)
	// 墓碑里没有名称本身。
	rows, err := p.s.readDB.QueryContext(ctxBg, "SELECT name_key FROM person_tombstone")
	noError(t, err)
	defer rows.Close()
	var stored []string
	for rows.Next() {
		var key string
		noError(t, rows.Scan(&key))
		stored = append(stored, key)
	}
	noError(t, rows.Err())
	equal(t, "tombstones", len(stored), 2)
	for _, key := range stored {
		if strings.Contains(key, "方") || len([]rune(key)) != 64 {
			t.Fatalf("tombstone key %q is not a 64-character hash", key)
		}
	}
	// 用户自己新建不受限，并且解除这条限制。
	p.add("方野", ppPrivacy(ppUserFixed), ppBy(user))
	p.add("方野")
}

// MARK: PersonMergeTests（合并）

type ppMergeScene struct {
	*ppStore
	kept, merged                   PersonRecord
	keptMemory, mergedMemory, both string
}

func ppScene(t *testing.T) ppMergeScene {
	t.Helper()
	p := ppOpen(t)
	sc := ppMergeScene{ppStore: p}
	sc.kept = p.add("Katherine Liu", ppAttributes(map[string]string{PersonAttributeRelationship: "导师"}))
	sc.merged = p.add("Kate", ppAliases("刘老师"), ppAttributes(map[string]string{PersonAttributeOrganization: "东都大学"}))
	sc.keptMemory = p.memory("Katherine 建议把实验拆成两篇", "work", "Atlas")
	sc.mergedMemory = p.memory("Kate 下周二出差", "social", "重要交流")
	sc.both = p.memory("与刘老师约定每两周开一次会", "social", "约定")
	p.link(sc.kept.ID, sc.keptMemory, agent)
	p.link(sc.merged.ID, sc.mergedMemory, agent)
	p.link(sc.kept.ID, sc.both, agent)
	p.link(sc.merged.ID, sc.both, agent)
	return sc
}

// Agent 只能提出建议：档案不变，等用户确认。
func TestPersonMerge_AgentsCanOnlyProposeAMerge(t *testing.T) {
	sc := ppScene(t)
	_, err := sc.s.MergePeople(ctxBg, sc.kept.ID, sc.merged.ID, agent, nil, sc.now())
	ppRefused(t, "merge by an agent", err, domain.ErrInvalidWrite)
	proposal := sc.propose(sc.kept.ID, sc.merged.ID, Str("邮件签名相同"))
	equal(t, "status", proposal.Status, PersonMergeProposed)
	equal(t, "merged profile status", sc.mustPerson(owner, sc.merged.ID).Status, PersonActive)
	sameSet(t, "kept memories", sc.memoryIDs(owner, sc.kept.ID), []string{sc.keptMemory, sc.both})
	// 同一对再提一次（方向相反也算）不产生第二条。
	again := sc.propose(sc.merged.ID, sc.kept.ID, nil)
	equal(t, "same proposal", again.ID, proposal.ID)
	equal(t, "pending proposals", len(sc.merges(nil)), 1)
	// 建议里有 Agent 写的理由：只有用户本人读得到。
	_, err = sc.s.PersonMerges(ctxBg, local, []PersonMergeStatus{PersonMergeProposed}, nil)
	ppRefused(t, "proposals as the engine", err, domain.ErrAccessDenied)
}

func TestPersonMerge_ConfirmingAProposalMergesTheProfiles(t *testing.T) {
	sc := ppScene(t)
	proposal := sc.propose(sc.kept.ID, sc.merged.ID, nil)
	record := sc.merge(sc.kept.ID, sc.merged.ID, &proposal.ID)
	equal(t, "record id", record.ID, proposal.ID)
	equal(t, "record status", record.Status, PersonMergeMerged)
	person := sc.mustPerson(owner, sc.kept.ID)
	equal(t, "display name", person.DisplayName, "Katherine Liu")
	equalSlices(t, "aliases", person.Aliases, []string{"Kate", "刘老师"})
	ppEqualAttributes(t, "attributes", person.Attributes,
		map[string]string{PersonAttributeRelationship: "导师", PersonAttributeOrganization: "东都大学"})
	equalSlices(t, "merged ids", person.MergedIDs, []string{sc.merged.ID})
	sameSet(t, "memories", sc.memoryIDs(owner, sc.kept.ID), []string{sc.keptMemory, sc.mergedMemory, sc.both})
	// 旧标识仍然查得到，指向保留的那份。
	equal(t, "old id resolves", sc.mustPerson(owner, sc.merged.ID).ID, sc.kept.ID)
	// 列表与检索里只剩一份；按旧名称找得到它。
	equalSlices(t, "overview", ppOverviewIDs(sc.overview(owner)), []string{sc.kept.ID})
	equalSlices(t, "search by old alias", ppPersonIDs(sc.search(owner, "刘老师")), []string{sc.kept.ID})
	equalSlices(t, "owners of the shared memory", ppPersonIDs(sc.linkedTo(owner, sc.both)[sc.both]), []string{sc.kept.ID})
	// 被并入的那份不能再单独修改。
	_, err := sc.tryUpdate(sc.merged.ID, PersonChange{DisplayName: Str("x")}, user)
	ppRefused(t, "update of a merged profile", err, domain.ErrInvalidWrite)
}

// 错误合并的撤销：两份档案各自回到合并前的样子；合并之后新建立的关联留在保留的那份上；之后不能再提出合并。
func TestPersonMerge_UndoingAMergeRestoresBothProfiles(t *testing.T) {
	sc := ppScene(t)
	record := sc.merge(sc.kept.ID, sc.merged.ID, nil)
	later := sc.memory("合并之后才记下的一条", "social", "关系")
	sc.link(sc.kept.ID, later, agent)

	sc.undo(record.ID)
	kept := sc.mustPerson(owner, sc.kept.ID)
	restored := sc.mustPerson(owner, sc.merged.ID)
	equal(t, "restored id", restored.ID, sc.merged.ID)
	equal(t, "restored status", restored.Status, PersonActive)
	equal(t, "restored name", restored.DisplayName, "Kate")
	equalSlices(t, "restored aliases", restored.Aliases, []string{"刘老师"})
	ppEqualAttributes(t, "restored attributes", restored.Attributes, map[string]string{PersonAttributeOrganization: "东都大学"})
	equal(t, "kept aliases", len(kept.Aliases), 0)
	ppEqualAttributes(t, "kept attributes", kept.Attributes, map[string]string{PersonAttributeRelationship: "导师"})
	equal(t, "kept merged ids", len(kept.MergedIDs), 0)
	sameSet(t, "kept memories", sc.memoryIDs(owner, sc.kept.ID), []string{sc.keptMemory, sc.both, later})
	sameSet(t, "restored memories", sc.memoryIDs(owner, sc.merged.ID), []string{sc.mergedMemory, sc.both})
	equalSlices(t, "search by alias", ppPersonIDs(sc.search(owner, "刘老师")), []string{sc.merged.ID})
	// 撤销过：用户认为是不同的人。
	distinct, err := sc.s.PeopleMarkedDistinct(ctxBg, sc.merged.ID, sc.kept.ID)
	noError(t, err)
	equal(t, "marked distinct", distinct, true)
	_, err = sc.s.ProposePersonMerge(ctxBg, sc.kept.ID, sc.merged.ID, nil, agent, sc.now())
	ppUserProtected(t, "propose after undo", err)
	// 不能撤销两次。
	ppRefused(t, "second undo", sc.s.UndoPersonMerge(ctxBg, record.ID, sc.now()), domain.ErrNotFound)
	// 用户自己仍然可以再合并。
	sc.merge(sc.kept.ID, sc.merged.ID, nil)
}

func TestPersonMerge_RejectedProposalsAreRemembered(t *testing.T) {
	sc := ppScene(t)
	proposal := sc.propose(sc.kept.ID, sc.merged.ID, nil)
	noError(t, sc.s.RejectPersonMerge(ctxBg, proposal.ID, sc.now()))
	equal(t, "pending proposals", len(sc.merges(nil)), 0)
	equal(t, "rejected involving kept", len(sc.merges(&sc.kept.ID, PersonMergeRejected)), 1)
	_, err := sc.s.ProposePersonMerge(ctxBg, sc.merged.ID, sc.kept.ID, nil, agent, sc.now())
	ppUserProtected(t, "propose after rejection", err)
	equal(t, "merged profile status", sc.mustPerson(owner, sc.merged.ID).Status, PersonActive)
}

// 连续合并：先并 C → B，再并 B → A；撤销第二次时 C 跟着 B 回去。
func TestPersonMerge_ChainedMergesUndoInOrder(t *testing.T) {
	p := ppOpen(t)
	a := p.add("甲")
	b := p.add("乙")
	c := p.add("丙")
	p.merge(b.ID, c.ID, nil)
	second := p.merge(a.ID, b.ID, nil)
	equal(t, "c resolves to a", p.mustPerson(owner, c.ID).ID, a.ID)
	sameSet(t, "a aliases", p.mustPerson(owner, a.ID).Aliases, []string{"乙", "丙"})
	p.undo(second.ID)
	equal(t, "c resolves to b", p.mustPerson(owner, c.ID).ID, b.ID)
	equal(t, "a aliases after undo", len(p.mustPerson(owner, a.ID).Aliases), 0)
	equalSlices(t, "b aliases after undo", p.mustPerson(owner, b.ID).Aliases, []string{"丙"})
}

// 合并记录要说出被并入的是谁：旧档案自己的名称、别名与属性读得出来（Person 只给保留的那份）。
func TestPersonMerge_MergedProfilesKeepTheirOwnNames(t *testing.T) {
	sc := ppScene(t)
	equal(t, "before the merge", len(sc.mergedInto(sc.kept.ID)), 0)
	record := sc.merge(sc.kept.ID, sc.merged.ID, nil)
	old := sc.mergedInto(sc.kept.ID)
	equalSlices(t, "old profiles", ppPersonIDs(old), []string{sc.merged.ID})
	equal(t, "old name", old[0].DisplayName, "Kate")
	equalSlices(t, "old aliases", old[0].Aliases, []string{"刘老师"})
	ppEqualAttributes(t, "old attributes", old[0].Attributes, map[string]string{PersonAttributeOrganization: "东都大学"})
	equal(t, "old status", old[0].Status, PersonMerged)
	equal(t, "old destination", str(old[0].MergedInto), sc.kept.ID)
	// 用旧标识问，答的也是保留的那份名下的旧档案。
	equalSlices(t, "asked by the old id", ppPersonIDs(sc.mergedInto(sc.merged.ID)), []string{sc.merged.ID})
	// 里面有档案的内容：只有用户本人可读。
	_, err := sc.s.ProfilesMergedInto(ctxBg, local, sc.kept.ID)
	ppRefused(t, "old profiles as the engine", err, domain.ErrAccessDenied)
	sc.undo(record.ID)
	equal(t, "after undo", len(sc.mergedInto(sc.kept.ID)), 0)
	equal(t, "unknown person", len(sc.mergedInto("no-such-person")), 0)
}

// 合并之后用户解除的关联，撤销合并也不会回来。
func TestPersonMerge_AssociationsRemovedAfterAMergeStayRemoved(t *testing.T) {
	sc := ppScene(t)
	record := sc.merge(sc.kept.ID, sc.merged.ID, nil)
	equal(t, "unlink", sc.unlink(sc.kept.ID, sc.mergedMemory, user), true)
	sameSet(t, "kept memories", sc.memoryIDs(owner, sc.kept.ID), []string{sc.keptMemory, sc.both})
	sc.undo(record.ID)
	sameSet(t, "restored memories", sc.memoryIDs(owner, sc.merged.ID), []string{sc.both})
}

// 合并之后在编辑器里整份保存：旧档案带来的别名与属性不会被抄进保留的那份，去掉的别名真的去掉；撤销合并后两边各归各。
func TestPersonMerge_EditingAMergedProfileDoesNotCopyWhatTheOldProfileBrought(t *testing.T) {
	sc := ppScene(t)
	record := sc.merge(sc.kept.ID, sc.merged.ID, nil)
	shown := sc.mustPerson(owner, sc.kept.ID)
	equalSlices(t, "shown aliases", shown.Aliases, []string{"Kate", "刘老师"})
	// 编辑器拿到的是合并后的样子：去掉"刘老师"，加一个"K. Liu"，改关系，机构原样保留。
	attributes := maps.Clone(shown.Attributes)
	attributes[PersonAttributeRelationship] = "论文导师"
	sc.update(sc.kept.ID, PersonChange{Aliases: []string{"Kate", "K. Liu"}, Attributes: attributes}, user)
	edited := sc.mustPerson(owner, sc.kept.ID)
	equalSlices(t, "edited aliases", edited.Aliases, []string{"K. Liu", "Kate"})
	ppEqualAttributes(t, "edited attributes", edited.Attributes,
		map[string]string{PersonAttributeRelationship: "论文导师", PersonAttributeOrganization: "东都大学"})
	// 再原样保存一次：没有变化。
	equal(t, "saving unchanged",
		sc.update(sc.kept.ID, PersonChange{Aliases: edited.Aliases, Attributes: edited.Attributes}, user), false)
	// 去掉一个旧档案带来的属性。
	sc.update(sc.kept.ID, PersonChange{Attributes: map[string]string{PersonAttributeRelationship: "论文导师"}}, user)
	ppEqualAttributes(t, "attributes after removal", sc.mustPerson(owner, sc.kept.ID).Attributes,
		map[string]string{PersonAttributeRelationship: "论文导师"})

	sc.undo(record.ID)
	kept := sc.mustPerson(owner, sc.kept.ID)
	restored := sc.mustPerson(owner, sc.merged.ID)
	equalSlices(t, "kept aliases", kept.Aliases, []string{"K. Liu"})
	ppEqualAttributes(t, "kept attributes", kept.Attributes, map[string]string{PersonAttributeRelationship: "论文导师"})
	equal(t, "restored name", restored.DisplayName, "Kate")
	equal(t, "restored aliases", len(restored.Aliases), 0)
	equal(t, "restored attributes", len(restored.Attributes), 0)
}

// 被并入的那份等级更高时，保留的那份抬到同样的等级。
func TestPersonMerge_MergingNeverLowersTheLevel(t *testing.T) {
	p := ppOpen(t)
	open := p.add("公开的称呼", ppPrivacy(inherited(l0)))
	sensitive := p.add("私下的称呼", ppPrivacy(inherited(l2)))
	p.merge(open.ID, sensitive.ID, nil)
	equal(t, "level", p.level(open.ID), int(domain.Sensitive))
}

// MARK: PersonAccessTests（访问控制）

func TestPersonAccess_DownstreamAgentsNeedTheSocialGrantAndAClassifiedProfile(t *testing.T) {
	p := ppOpen(t)
	open := p.add("林溪", ppPrivacy(inherited(l1)))
	sensitive := p.add("周远", ppPrivacy(inherited(l2)))
	unclassified := p.add("唐宁", ppPrivacy(inherited(nil)))
	hidden := p.add("苏禾")
	p.setPrivacy(hidden.ID, domain.CloudProhibited)

	// 没有授权：明确拒绝。
	_, err := p.s.Person(ctxBg, downstream, open.ID)
	ppRefused(t, "person without a grant", err, domain.ErrAccessDenied)
	_, err = p.s.SearchPeople(ctxBg, downstream, NewPersonQuery())
	ppRefused(t, "search without a grant", err, domain.ErrAccessDenied)
	_, err = p.s.PeopleOverview(ctxBg, downstream)
	ppRefused(t, "overview without a grant", err, domain.ErrAccessDenied)
	// 别的分区的授权不算。
	grant(t, p.s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	_, err = p.s.Person(ctxBg, downstream, open.ID)
	ppRefused(t, "person with the work grant only", err, domain.ErrAccessDenied)
	equal(t, "linked people without a grant", len(p.linkedTo(downstream, "m-none")), 0)

	grant(t, p.s, downstream, domain.ScopeMemory("social"), domain.Personal, GrantOptions{})
	equalSlices(t, "downstream search", ppPersonIDs(p.search(downstream, "")), []string{open.ID})
	if p.person(downstream, sensitive.ID) != nil {
		t.Fatal("downstream reads a profile above its ceiling")
	}
	if p.person(downstream, unclassified.ID) != nil {
		t.Fatal("downstream reads an unclassified profile")
	}
	equalSlices(t, "downstream named", ppPersonIDs(p.named(downstream, "周远", "林溪")), []string{open.ID})

	// Amai 自己的引擎：L4 之外的全部，包括未分类的。云端引擎要先有引擎授权。
	sameSet(t, "engine search", ppPersonIDs(p.search(local, "")), []string{open.ID, sensitive.ID, unclassified.ID})
	if p.person(local, hidden.ID) != nil {
		t.Fatal("the engine reads an L4 profile")
	}
	_, err = p.s.SearchPeople(ctxBg, cloudEngine, NewPersonQuery())
	ppRefused(t, "unauthorized cloud engine", err, domain.ErrAccessDenied)
	noError(t, p.s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))
	equal(t, "cloud engine search", len(p.search(cloudEngine, "")), 3)
	// 历史、来源与关联表只有用户本人可读。
	_, err = p.s.PersonRevisions(ctxBg, local, open.ID)
	ppRefused(t, "revisions as the engine", err, domain.ErrAccessDenied)
	_, err = p.s.PersonSources(ctxBg, local, open.ID)
	ppRefused(t, "sources as the engine", err, domain.ErrAccessDenied)
	_, err = p.s.PersonLinks(ctxBg, downstream)
	ppRefused(t, "links as downstream", err, domain.ErrAccessDenied)
}

// 能读到档案不等于能读到它关联的每一条记忆：记忆仍按各自分区的授权与等级过滤。
func TestPersonAccess_LinkedMemoriesAreFilteredByTheirOwnCategoryAndLevel(t *testing.T) {
	p := ppOpen(t)
	person := p.add("林溪", ppPrivacy(inherited(l1)))
	social := p.memory("林溪是研究室同学", "social", "关系", inherited(l1))
	secret := p.memory("林溪私下说的一件事", "social", "重要交流", inherited(l2))
	work := p.memory("林溪负责评测脚本", "work", "Atlas", inherited(l1))
	health := p.memory("和林溪一起去体检", "health", "就医", inherited(l1))
	for _, memory := range []string{social, secret, work, health} {
		p.link(person.ID, memory, agent)
	}
	grant(t, p.s, downstream, domain.ScopeMemory("social"), domain.Personal, GrantOptions{})
	grant(t, p.s, downstream, domain.ScopeMemory("work"), domain.Personal, GrantOptions{})
	sameSet(t, "downstream memories", p.memoryIDs(downstream, person.ID), []string{social, work})
	overviews := p.overview(downstream)
	if len(overviews) == 0 {
		t.Fatal("downstream sees no profile")
	}
	equal(t, "downstream memory count", overviews[0].MemoryCount, 2)
	sameSet(t, "engine memories", p.memoryIDs(local, person.ID), []string{social, secret, work, health})
	// 用户把一条记忆标成 L4：引擎也读不到它，档案本身不受影响。
	p.setMemoryPrivacy(work, domain.CloudProhibited)
	sameSet(t, "engine memories after L4", p.memoryIDs(local, person.ID), []string{social, secret, health})
	equal(t, "owner memories", len(p.memoryIDs(owner, person.ID)), 4)
}

// 档案的等级不低于写入时来源证据的等级；Agent 的改写只升不降；用户可以调低，也可以设成 L4。
func TestPersonAccess_LevelsFollowEvidenceAndOnlyTheUserCanLowerThem(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("林溪的住址\n普通的一行"), withLevels(l2, l1)))
	blocks := blockIDsOf(t, p.s, "o-c-0.0")
	person := p.add("林溪", ppSources(BlockTarget(blocks[1])), ppPrivacy(inherited(l0)))
	equal(t, "level at creation", levelInt(person.PrivacyLevel), int(domain.Personal))
	p.addSources(person.ID, agent, BlockTarget(blocks[0]))
	equal(t, "level after a higher source", p.level(person.ID), int(domain.Sensitive))
	p.update(person.ID, PersonChange{Aliases: []string{"小林"}, Floor: Floor(domain.Shareable)}, agent)
	equal(t, "level after a lower rewrite", p.level(person.ID), int(domain.Sensitive))

	// 用户调低：立即生效。之后 Agent 再改写时，内容按这次声明的等级与来源重新判断——来源更高，等级回到来源的等级。
	p.setPrivacy(person.ID, domain.Shareable)
	equal(t, "level set by the user", p.level(person.ID), int(domain.Shareable))
	p.update(person.ID, PersonChange{Aliases: []string{"小林", "Lin"}, Floor: Floor(domain.Shareable)}, agent)
	equal(t, "level after the next rewrite", p.level(person.ID), int(domain.Sensitive))

	// 没有更高的来源时：不高于用户设的保持不动，更高的抬高。
	plain := p.add("周远")
	p.setPrivacy(plain.ID, domain.Personal)
	p.update(plain.ID, PersonChange{Aliases: []string{"老周"}, Floor: Floor(domain.Shareable)}, agent)
	record := p.mustPerson(owner, plain.ID)
	equal(t, "plain level", levelInt(record.PrivacyLevel), int(domain.Personal))
	if record.PrivacyBasis == nil || *record.PrivacyBasis != domain.BasisUser {
		t.Fatalf("plain basis = %v, want user", record.PrivacyBasis)
	}
	p.update(plain.ID, PersonChange{Aliases: []string{"老周", "Zhou"}, Floor: Floor(domain.Restricted)}, agent)
	equal(t, "plain level after a higher rewrite", p.level(plain.ID), int(domain.Restricted))
	// 用户可以设成 L4：之后引擎读不到这份档案。
	p.setPrivacy(plain.ID, domain.CloudProhibited)
	if p.person(local, plain.ID) != nil {
		t.Fatal("the engine reads an L4 profile")
	}
}

// MARK: PersonPrivacyPropagationTests（等级随来源变化）

// 来源被重新分级：档案的等级在下一次读取时就跟着变，原来读得到的主体不再读得到。
func TestPersonPrivacyPropagation_ReclassifiedEvidenceRaisesTheProfile(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("林溪：下周见")))
	block := blockIDsOf(t, p.s, "o-c-0.0")[0]
	person := p.add("林溪", ppSources(BlockTarget(block)), ppPrivacy(inherited(l0)))
	grant(t, p.s, downstream, domain.ScopeMemory("social"), domain.Personal, GrantOptions{})
	equal(t, "downstream level", levelInt(p.mustPerson(downstream, person.ID).PrivacyLevel), int(domain.Shareable))

	// 模型之后把这个内容块定为 L3：下游读不到档案，检索、同名提示、列表里都没有它。
	_, err := p.s.SetBlockPrivacy(ctxBg, []int64{block}, l3, domain.BasisModel("test-model"), noOpts)
	noError(t, err)
	equal(t, "owner level", p.level(person.ID), int(domain.Restricted))
	if p.person(downstream, person.ID) != nil {
		t.Fatal("downstream still reads the raised profile")
	}
	equal(t, "downstream keyword search", len(p.search(downstream, "林溪")), 0)
	equal(t, "downstream listing", len(p.search(downstream, "")), 0)
	equal(t, "downstream named", len(p.named(downstream, "林溪")), 0)
	equal(t, "downstream overview", len(p.overview(downstream)), 0)
	p.mustPerson(local, person.ID)

	// 本地检测或用户把它标成"不发给云端"：Amai 自己的引擎也读不到这份档案。
	_, err = p.s.SetBlockPrivacy(ctxBg, []int64{block}, l4, domain.BasisUser, noOpts)
	noError(t, err)
	if p.person(local, person.ID) != nil {
		t.Fatal("the engine still reads the L4 profile")
	}
	equal(t, "engine listing", len(p.search(local, "")), 0)
	equal(t, "owner level after L4", p.level(person.ID), int(domain.CloudProhibited))

	// 感知数据的窗口标题被定级，同样算。
	mustWrite(t, p.s, capture(100, withText("周远：好的"), withTitle("与周远的私聊")))
	other := p.add("周远", ppSources(ObservationTarget("o-c-100.0")), ppPrivacy(inherited(l0)))
	p.mustPerson(downstream, other.ID)
	_, err = p.s.SetContextPrivacy(ctxBg, "o-c-100.0", ContextTitle, l2, domain.BasisUser, noOpts)
	noError(t, err)
	if p.person(downstream, other.ID) != nil {
		t.Fatal("downstream still reads the profile after its title was raised")
	}
}

// 作为新建依据的记忆被调高：档案跟着变高（"识别人物"建的档案大多只有记忆作依据）。
func TestPersonPrivacyPropagation_ARaisedBasisMemoryRaisesTheProfile(t *testing.T) {
	p := ppOpen(t)
	basis := p.memory("苏禾是用户的心理咨询师", "social", "关系", inherited(l1))
	later := p.memory("苏禾下周休假", "social", "重要交流", inherited(l1))
	person := p.add("苏禾", ppMemories(basis), ppPrivacy(inherited(l1)))
	p.link(person.ID, later, agent)
	p.mustPerson(local, person.ID)

	// 之后关联的记忆不是档案的依据：它被调高，只是它自己读不到。
	p.setMemoryPrivacy(later, domain.CloudProhibited)
	equal(t, "engine level", levelInt(p.mustPerson(local, person.ID).PrivacyLevel), int(domain.Personal))
	sameSet(t, "engine memories", p.memoryIDs(local, person.ID), []string{basis})

	// 依据被用户标成"不发给云端"：档案同样不再发给云端。
	p.setMemoryPrivacy(basis, domain.CloudProhibited)
	if p.person(local, person.ID) != nil {
		t.Fatal("the engine still reads the profile built on an L4 memory")
	}
	equal(t, "owner level", p.level(person.ID), int(domain.CloudProhibited))

	// 依据被合并进另一条：改为跟着保留的那条。
	p.setMemoryPrivacy(basis, domain.Personal)
	kept := p.memory("苏禾是用户长期合作的心理咨询师", "social", "关系", inherited(l2))
	noError(t, p.s.MergeMemories(ctxBg, kept, []string{basis}, user, p.now()))
	equal(t, "level after the memory merge", p.level(person.ID), int(domain.Sensitive))
}

// 来源被删除或过期之后，档案的等级保持失效前的值——之后再怎么重新计算也不会掉回去。
func TestPersonPrivacyPropagation_DeletedSourcesNeverLowerTheProfile(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("林溪的诊断结果"), withLevels(l2)))
	mustWrite(t, p.s, capture(10_000, withText("林溪：周四见"), withLevels(l0)))
	sensitive := blockIDsOf(t, p.s, "o-c-0.0")[0]
	plain := blockIDsOf(t, p.s, "o-c-10000.0")[0]
	person := p.add("林溪", ppSources(BlockTarget(sensitive)), ppPrivacy(inherited(l0)))
	memory := p.memory("林溪是研究室同学", "social", "关系")
	p.link(person.ID, memory, agent)
	equal(t, "level", p.level(person.ID), int(domain.Sensitive))

	erase(t, p.s, -1, 1, 100_000)
	equalSlices(t, "source states", ppSourceStates(p.sources(person.ID)), []LinkState{LinkSourceDeleted})
	equal(t, "level after the erase", p.level(person.ID), int(domain.Sensitive))
	// 补一个等级更低的来源、Agent 再改写一次：仍然不低于失效前的等级。
	p.addSources(person.ID, agent, BlockTarget(plain))
	p.update(person.ID, PersonChange{AddAliases: []string{"小林"}, Floor: Floor(domain.Shareable)}, agent)
	equal(t, "level after a lower source and rewrite", p.level(person.ID), int(domain.Sensitive))

	// 作为依据的记忆被删除：同样并进下限。
	basis := p.memory("周远的住院记录", "health", "就医", inherited(l3))
	other := p.add("周远", ppMemories(basis), ppPrivacy(inherited(l1)))
	equal(t, "other level", p.level(other.ID), int(domain.Restricted))
	_, err := p.s.DeleteMemory(ctxBg, basis, user)
	noError(t, err)
	equal(t, "other level after the memory is deleted", p.level(other.ID), int(domain.Restricted))
}

// 用户设定的等级不被自动流程改动：来源变低、来源消失、并入别的档案，都保持用户设的更严格的等级。
func TestPersonPrivacyPropagation_AStricterLevelSetByTheUserIsKept(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("林溪：下周见"), withLevels(l2)))
	block := blockIDsOf(t, p.s, "o-c-0.0")[0]
	person := p.add("林溪", ppSources(BlockTarget(block)), ppPrivacy(inherited(l1)))
	memory := p.memory("林溪是研究室同学", "social", "关系")
	p.link(person.ID, memory, agent)
	p.setPrivacy(person.ID, domain.Restricted)

	_, err := p.s.SetBlockPrivacy(ctxBg, []int64{block}, l0, domain.BasisUser, noOpts)
	noError(t, err)
	equal(t, "level after the source is lowered", p.level(person.ID), int(domain.Restricted))
	erase(t, p.s, -1, 1, 100_000)
	equal(t, "level after the source is erased", p.level(person.ID), int(domain.Restricted))
	// Agent 声明更低的等级改写：不生效。
	p.update(person.ID, PersonChange{AddAliases: []string{"小林"}, Floor: Floor(domain.Shareable)}, agent)
	kept := p.mustPerson(owner, person.ID)
	equal(t, "level after a lower rewrite", levelInt(kept.PrivacyLevel), int(domain.Restricted))
	if kept.PrivacyBasis == nil || *kept.PrivacyBasis != domain.BasisUser {
		t.Fatalf("basis = %v, want user", kept.PrivacyBasis)
	}
	// 并入一份等级更低的档案：保持用户设的。并入一份用户设得更严的档案：抬到它的等级。
	lower := p.add("Lin", ppPrivacy(inherited(l0)))
	p.merge(person.ID, lower.ID, nil)
	equal(t, "level after merging a lower profile", p.level(person.ID), int(domain.Restricted))
	secret := p.add("L.", ppPrivacy(inherited(l1)))
	p.setPrivacy(secret.ID, domain.CloudProhibited)
	open := p.add("林同学", ppPrivacy(inherited(l1)))
	p.merge(open.ID, secret.ID, nil)
	if p.person(local, open.ID) != nil {
		t.Fatal("the engine reads a profile that absorbed an L4 one")
	}
}

// 授权被撤销：立即读不到；读不到的记忆关联了谁也不透露。
func TestPersonPrivacyPropagation_RevokedAccessTakesEffectImmediately(t *testing.T) {
	p := ppOpen(t)
	person := p.add("林溪", ppPrivacy(inherited(l1)))
	open := p.memory("林溪是研究室同学", "social", "关系", inherited(l1))
	secret := p.memory("林溪私下说的一件事", "social", "重要交流", inherited(l3))
	health := p.memory("和林溪一起去体检", "health", "就医", inherited(l1))
	for _, memory := range []string{open, secret, health} {
		p.link(person.ID, memory, agent)
	}
	grant(t, p.s, downstream, domain.ScopeMemory("social"), domain.Personal, GrantOptions{})
	grant(t, p.s, downstream, domain.ScopeMemory("health"), domain.Personal, GrantOptions{})
	noError(t, p.s.AuthorizeCloudEngine(ctxBg, "claude", false, at(0)))

	// 读不到的记忆（等级超过上限），不透露它关联了谁。
	sameSet(t, "visible links", ppKeys(p.linkedTo(downstream, open, secret, health)), []string{open, health})
	sameSet(t, "downstream memories", p.memoryIDs(downstream, person.ID), []string{open, health})

	// 撤销健康分区的授权：那条记忆与它的关联一起消失，档案还在。
	noError(t, p.s.RemoveGrant(ctxBg, downstream, domain.ScopeMemory("health")))
	sameSet(t, "links without the health grant", ppKeys(p.linkedTo(downstream, open, secret, health)), []string{open})
	sameSet(t, "memories without the health grant", p.memoryIDs(downstream, person.ID), []string{open})
	// 撤销社交分区的授权：档案与全部关联都读不到。
	noError(t, p.s.RemoveGrant(ctxBg, downstream, domain.ScopeMemory("social")))
	_, err := p.s.Person(ctxBg, downstream, person.ID)
	ppRefused(t, "person without the social grant", err, domain.ErrAccessDenied)
	_, _, err = p.s.MemoriesOfPerson(ctxBg, downstream, person.ID)
	ppRefused(t, "memories without the social grant", err, domain.ErrAccessDenied)
	equal(t, "links without the social grant", len(p.linkedTo(downstream, open)), 0)
	// 撤销云端引擎：同样立即生效。
	p.mustPerson(cloudEngine, person.ID)
	noError(t, p.s.RevokeCloudEngine(ctxBg, "claude"))
	_, err = p.s.Person(ctxBg, cloudEngine, person.ID)
	ppRefused(t, "person as a revoked cloud engine", err, domain.ErrAccessDenied)
	equal(t, "links as a revoked cloud engine", len(p.linkedTo(cloudEngine, open)), 0)
}

// 删除一段时间：记忆因此被删掉、档案又只以这条记忆为依据时，档案一并删除。
func TestPersonPrivacyPropagation_ProfilesBuiltOnlyOnErasedMemoriesGoWithThem(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("路人甲：你好")))
	block := blockIDsOf(t, p.s, "o-c-0.0")[0]
	memory := addMemory(t, p.s, memoryWrite("路人甲打过招呼", memCategory("social"), memSection("重要交流")),
		[]LinkWrite{KeyLink(BlockTarget(block))}, agent)
	person := p.add("路人甲", ppMemories(memory))
	outcome := erase(t, p.s, -1, 1, 100_000)
	equal(t, "deleted memories", outcome.Derived.DeletedMemories, 1)
	equal(t, "deleted people", outcome.Derived.DeletedPeople, 1)
	if p.person(owner, person.ID) != nil {
		t.Fatal("the profile outlived its only basis")
	}
}

// MARK: PersonLifecycleTests（生命周期）

func TestPersonLifecycle_DeletingOrMergingMemoriesKeepsAssociationsConsistent(t *testing.T) {
	p := ppOpen(t)
	person := p.add("林溪")
	gone := p.memory("会被删除的一条", "social", "关系")
	duplicate := p.memory("林溪下周答辩", "social", "重要交流")
	kept := p.memory("林溪的答辩定在下周三", "social", "重要交流")
	p.link(person.ID, gone, agent)
	p.link(person.ID, duplicate, agent)
	_, err := p.s.DeleteMemory(ctxBg, gone, user)
	noError(t, err)
	sameSet(t, "memories after the delete", p.memoryIDs(owner, person.ID), []string{duplicate})
	// 合并记忆：关联跟到保留的那条上。
	noError(t, p.s.MergeMemories(ctxBg, kept, []string{duplicate}, agent, p.now()))
	sameSet(t, "memories after the merge", p.memoryIDs(owner, person.ID), []string{kept})
	links := p.links()
	equal(t, "linked memories", len(links), 1)
	equalSlices(t, "owners of the kept memory", links[kept], []string{person.ID})
	// 撤下的记忆仍然关联着（界面放进历史）。
	_, err = p.s.RetireMemory(ctxBg, kept, user, p.now())
	noError(t, err)
	records, found, err := p.s.MemoriesOfPerson(ctxBg, owner, person.ID)
	noError(t, err)
	equal(t, "person found", found, true)
	equal(t, "linked records", len(records), 1)
	equal(t, "linked record status", records[0].Status, MemoryRetired)
	overviews := p.overview(owner)
	if len(overviews) == 0 {
		t.Fatal("the overview is empty")
	}
	equal(t, "active memory count", overviews[0].MemoryCount, 0)
}

// 用户删除一段时间：来源改成"已被删除"；只来自这段时间、名下又没有记忆的档案一并删除，其余保留。
func TestPersonLifecycle_ErasingATimeRangeInvalidatesSourcesAndRemovesUnsupportedProfiles(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("路人甲：你好")))
	mustWrite(t, p.s, capture(10_000, withText("林溪：论文改好了")))
	erased := blockIDsOf(t, p.s, "o-c-0.0")[0]
	stays := blockIDsOf(t, p.s, "o-c-10000.0")[0]
	passerby := p.add("路人甲", ppSources(BlockTarget(erased)))
	both := p.add("林溪", ppSources(BlockTarget(erased), BlockTarget(stays)))
	withMemory := p.add("周远", ppSources(ObservationTarget("o-c-0.0")))
	memory := p.memory("周远是研究室同学", "social", "关系")
	p.link(withMemory.ID, memory, agent)
	protected := p.add("苏禾", ppSources(BlockTarget(erased)))
	p.update(protected.ID, PersonChange{Aliases: []string{"小苏"}}, user)

	preview, err := p.s.PreviewErase(ctxBg, owner, at(-1), at(1))
	noError(t, err)
	previewed := make([]string, len(preview.DeletedPeople))
	for i, item := range preview.DeletedPeople {
		previewed[i] = item.Text
	}
	equalSlices(t, "previewed people", previewed, []string{"路人甲"})
	p.mustPerson(owner, passerby.ID)

	outcome := erase(t, p.s, -1, 1, 100_000)
	equal(t, "deleted people", outcome.Derived.DeletedPeople, 1)
	if p.person(owner, passerby.ID) != nil {
		t.Fatal("the unsupported profile survived the erase")
	}
	states := make([]string, 0, 2)
	for _, state := range ppSourceStates(p.sources(both.ID)) {
		states = append(states, string(state))
	}
	equalSlices(t, "states of the profile with two sources", sortedStrings(states),
		[]string{string(LinkSourceDeleted), string(LinkValid)})
	equalSlices(t, "states of the profile with a memory", ppSourceStates(p.sources(withMemory.ID)), []LinkState{LinkSourceDeleted})
	p.mustPerson(owner, protected.ID)
	problems, err := p.s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
}

// 到期清理不删档案，只把来源标成已过期。
func TestPersonLifecycle_ExpiryKeepsProfiles(t *testing.T) {
	p := ppOpen(t)
	mustWrite(t, p.s, capture(0, withText("路人甲：你好")))
	block := blockIDsOf(t, p.s, "o-c-0.0")[0]
	person := p.add("路人甲", ppSources(BlockTarget(block)), ppPrivacy(inherited(l2)))
	_, err := p.s.PurgeObservations(ctxBg, at(100))
	noError(t, err)
	equalSlices(t, "source states", ppSourceStates(p.sources(person.ID)), []LinkState{LinkSourceExpired})
	equal(t, "level", p.level(person.ID), int(domain.Sensitive))
}

func TestPersonLifecycle_SourcesMustExist(t *testing.T) {
	p := ppOpen(t)
	_, err := p.tryAdd("某人", ppSources(BlockTarget(999)))
	ppRefused(t, "missing block", err, domain.ErrLinkTargetMissing)
	_, err = p.tryAdd("某人", ppMemories("m-missing"))
	ppRefused(t, "missing memory", err, domain.ErrNotFound)
	equal(t, "person rows", rowCount(t, p.s, "person"), 0)
}

// MARK: PersonMigrationTests（迁移）

// 从上一个版本升级：已有的记忆、活动、关联原样保留，新表可用。
//
// Swift 的原测试先把 GRDB 迁移停在 v5（没有人物的表），再用新版打开。Go 没有逐级迁移：它要么新建基线，
// 要么接管一份恰好 v1–v7 的 GRDB 数据库（见 schema_test.go）。这里保留能表达的部分：已有的数据跨重新打开原样保留，
// 人物功能可用并且重新打开仍然在；另外核对接管的 Swift 时代数据库里人物功能同样可用。
// 没有移植的断言："旧版数据库里没有 person 开头的表"。
func TestPersonMigration_UpgradingKeepsExistingDataIntact(t *testing.T) {
	dir := t.TempDir()
	old := openStoreAt(t, dir)
	mustWrite(t, old, capture(0, withText("与林溪讨论论文")))
	activityID := addActivity(t, old, activityWrite(0), []LinkWrite{KeyLink(ObservationTarget("o-c-0.0"))}, agent)
	memoryID := addMemory(t, old, memoryWrite("林溪是研究室同学", memCategory("social"), memSection("关系")),
		[]LinkWrite{KeyLink(ActivityTarget(activityID))}, agent)
	_, err := old.UpdateMemory(ctxBg, memoryID, MemoryChange{Text: Str("林溪是同一个研究室的同学")}, nil, user, at(10))
	noError(t, err)
	noError(t, old.Close())

	s := openStoreAt(t, dir)
	memory := requireMemory(t, s, owner, memoryID)
	equal(t, "memory text", memory.Text, "林溪是同一个研究室的同学")
	if memory.UserEditedAt == nil {
		t.Fatal("the user's edit was not kept")
	}
	revisions, err := s.MemoryRevisions(ctxBg, owner, memoryID)
	noError(t, err)
	equal(t, "memory revisions", len(revisions), 1)
	links := linksOf(t, s, MemoryRef(memoryID))
	equal(t, "memory links", len(links), 1)
	equal(t, "memory link target", links[0].Target, ActivityTarget(activityID))
	requireActivity(t, s, owner, activityID)
	text, _ := requireObservation(t, s, owner, "o-c-0.0").Text()
	equal(t, "observation text", text, "与林溪讨论论文")
	overviews, err := s.PeopleOverview(ctxBg, owner)
	noError(t, err)
	equal(t, "people", len(overviews), 0)
	problems, err := s.IntegrityProblems(ctxBg)
	noError(t, err)
	equal(t, "integrity problems", len(problems), 0)
	// 新功能可用，并且重新打开仍然在。
	person, err := s.CreatePerson(ctxBg, PersonWrite{DisplayName: "林溪", Privacy: inherited(l1)}, nil, []string{memoryID}, agent, at(20))
	noError(t, err)
	noError(t, s.Close())
	reopened := openStoreAt(t, dir)
	records, found, err := reopened.MemoriesOfPerson(ctxBg, owner, person.ID)
	noError(t, err)
	equal(t, "person found", found, true)
	sameSet(t, "memories of the person", memoryIDs(records), []string{memoryID})
	statistics, err := reopened.DerivedStatistics(ctxBg)
	noError(t, err)
	equal(t, "people", statistics.People, 1)
	equal(t, "person links", statistics.PersonLinks, 1)
}

// 回退：删掉人物的表之后，数据库就是上一版的 schema。
//
// 没有移植：removePeopleSchema（schema 回退）有意不移植到 Go，Go 也不能以旧版的迁移集合打开数据库
// （"人物的表被回退"的 GRDB 数据库在接管时被拒绝，见 TestAdoption_OtherMigrationSetsAreRefusedAndTheFileIsKept）。
// 原测试的每一条断言都依赖这两者之一。
func TestPersonMigration_RollingBackRemovesOnlyThePeopleTables(t *testing.T) {
	t.Skip("removePeopleSchema is deliberately not ported to Go")
}
