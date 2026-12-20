package store

import (
	"errors"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

func changeKeys(page ChangePage) map[string]bool {
	out := map[string]bool{}
	for _, c := range page.Changes {
		key := c.Kind + "/" + c.EntityID
		if c.Deleted {
			key += "/deleted"
		}
		out[key] = true
	}
	return out
}

// 每一类写入都在同一个事务里推进序号并记下种类与标识；日志里没有内容。
func TestChanges_EveryWriteAdvancesTheSequenceWithKindAndID(t *testing.T) {
	s := openStore(t)
	start, err := s.ChangeSeq(ctxBg)
	noError(t, err)

	mustWrite(t, s, capture(10, withID("obs-1"), withText("secret line")))
	memory, err := s.CreateMemory(ctxBg, memoryWrite("likes tea"), nil, domain.AuthorUser(), at(20))
	noError(t, err)
	activity := addActivity(t, s, activityWrite(30), nil, domain.AuthorUser())
	note, err := s.CreateNote(ctxBg, CategoryNotes("work"), "a note", verdict(l1), NoteAuthorUser, at(40))
	noError(t, err)
	noError(t, s.SetGrant(ctxBg, domain.External("claude"), domain.ScopeActivity, domain.Personal, GrantOptions{}, at(50)))
	detail := requireObservation(t, s, owner, "o-obs-1")
	_, err = s.SetBlockPrivacy(ctxBg, blockIDs(detail.Blocks), l2, domain.BasisUser, noOpts)
	noError(t, err)
	_, err = s.DeleteMemory(ctxBg, memory.ID, domain.AuthorUser())
	noError(t, err)

	page, err := s.ChangesSince(ctxBg, start, 0)
	noError(t, err)
	keys := changeKeys(page)
	for _, want := range []string{
		"observation/o-obs-1", "activity/" + activity, "note/" + note, "memory/" + memory.ID + "/deleted",
		"grant/external:claude|activity", "observation_privacy/",
	} {
		if !keys[want] {
			t.Fatalf("change %q missing from %v", want, keys)
		}
	}
	for _, c := range page.Changes {
		if c.EntityID == "secret line" || c.EntityID == "likes tea" {
			t.Fatal("the change log holds content")
		}
	}
	// 按序号递增，游标推到当前序号。
	for i := 1; i < len(page.Changes); i++ {
		if page.Changes[i].Seq <= page.Changes[i-1].Seq {
			t.Fatal("changes are not ordered by sequence")
		}
	}
	seq, err := s.ChangeSeq(ctxBg)
	noError(t, err)
	equal(t, "next", page.Next, seq)

	again, err := s.ChangesSince(ctxBg, page.Next, 0)
	noError(t, err)
	equal(t, "no further changes", len(again.Changes), 0)
}

// 回滚的写入不推进序号。
func TestChanges_ARolledBackWriteLeavesNoTrace(t *testing.T) {
	s := openStore(t)
	before, err := s.ChangeSeq(ctxBg)
	noError(t, err)
	_, err = s.UpdateSettings(ctxBg, 0, func(*HostSettings) error { return errors.New("abort") }, at(1))
	if err == nil {
		t.Fatal("expected the change function's error")
	}
	_, err = s.UpdateSettings(ctxBg, 7, func(*HostSettings) error { return nil }, at(1))
	expectError(t, err, ErrSettingsVersionConflict)
	after, err := s.ChangeSeq(ctxBg)
	noError(t, err)
	equal(t, "sequence", after, before)
}

// 同一实体只保留最后一次变更；分页时 HasMore 与游标正确。
func TestChanges_CoalescesPerEntityAndPages(t *testing.T) {
	s := openStore(t)
	start, err := s.ChangeSeq(ctxBg)
	noError(t, err)
	created, err := s.CreateMemory(ctxBg, memoryWrite("v1"), nil, domain.AuthorUser(), at(1))
	noError(t, err)
	for i := range 3 {
		text := "v" + string(rune('2'+i))
		_, err := s.UpdateMemory(ctxBg, created.ID, MemoryChange{Text: &text}, nil, domain.AuthorUser(), at(float64(2+i)))
		noError(t, err)
	}
	noError(t, s.SetGrant(ctxBg, domain.External("a"), domain.ScopeActivity, domain.Personal, GrantOptions{}, at(10)))
	noError(t, s.SetGrant(ctxBg, domain.External("b"), domain.ScopeActivity, domain.Personal, GrantOptions{}, at(11)))

	all, err := s.ChangesSince(ctxBg, start, 0)
	noError(t, err)
	memoryRows := 0
	for _, c := range all.Changes {
		if c.Kind == ChangeMemory && c.EntityID == created.ID {
			memoryRows++
		}
	}
	equal(t, "one row per memory", memoryRows, 1)

	first, err := s.ChangesSince(ctxBg, start, 1)
	noError(t, err)
	equal(t, "page size", len(first.Changes), 1)
	equal(t, "has more", first.HasMore, true)
	rest, err := s.ChangesSince(ctxBg, first.Next, 0)
	noError(t, err)
	equal(t, "rest", len(rest.Changes), len(all.Changes)-1)
	equal(t, "rest is complete", rest.HasMore, false)
}

// 游标早于保留范围或晚于当前序号（从旧快照恢复）时要求整体重读。
func TestChanges_StaleOrFutureCursorRequiresReset(t *testing.T) {
	s := openStore(t)
	seq, err := s.ChangeSeq(ctxBg)
	noError(t, err)
	future, err := s.ChangesSince(ctxBg, seq+5, 0)
	noError(t, err)
	equal(t, "future cursor", future.ResetRequired, true)
	equal(t, "future next", future.Next, seq)

	exec(t, s, "UPDATE change_state SET floor = seq + 100, seq = seq + 200 WHERE id = 1")
	stale, err := s.ChangesSince(ctxBg, seq, 0)
	noError(t, err)
	equal(t, "stale cursor", stale.ResetRequired, true)
	equal(t, "stale next", stale.Next, seq+200)
}

// 日志有容量上限：超过窗口的旧条目被清掉，floor 随之前进。
func TestChanges_LogIsBounded(t *testing.T) {
	s := openStore(t)
	exec(t, s, "UPDATE change_state SET seq = ? WHERE id = 1", changeLogWindow*3-1)
	noError(t, s.SetGrant(ctxBg, domain.External("old"), domain.ScopeActivity, domain.Personal, GrantOptions{}, at(1)))
	// 推进到下一个清理点（序号是 256 的倍数），并越过窗口。
	exec(t, s, "UPDATE change_state SET seq = ? WHERE id = 1", 256*160-1)
	noError(t, s.SetGrant(ctxBg, domain.External("new"), domain.ScopeActivity, domain.Personal, GrantOptions{}, at(2)))
	equal(t, "old entry pruned", count(t, s, "SELECT COUNT(*) FROM change_log WHERE entity_id LIKE 'external:old%'"), 0)
	equal(t, "new entry kept", count(t, s, "SELECT COUNT(*) FROM change_log WHERE entity_id LIKE 'external:new%'"), 1)
	page, err := s.ChangesSince(ctxBg, changeLogWindow*3-1, 0)
	noError(t, err)
	equal(t, "reset after pruning", page.ResetRequired, true)
}

// 设置：缺省值、版本号与乐观并发、校验。
func TestSettings_DefaultsVersionsAndValidation(t *testing.T) {
	s := openStore(t)
	snap, err := s.Settings(ctxBg)
	noError(t, err)
	equal(t, "version", snap.Version, int64(0))
	equal(t, "language", snap.Settings.MemoryLanguage, "zh-Hans")
	equal(t, "image days", *snap.Settings.ImageRetentionDays, DefaultImageRetentionDays)
	equal(t, "generation", snap.Settings.MemoryGenerationEnabled, true)
	if snap.Settings.TextRetentionDays != nil || snap.UpdatedAt != nil {
		t.Fatal("text retention defaults to forever and the settings were never updated")
	}

	days := 14
	updated, err := s.UpdateSettings(ctxBg, 0, func(h *HostSettings) error {
		h.TextRetentionDays = &days
		h.MemoryLanguage = "en"
		return nil
	}, at(5))
	noError(t, err)
	equal(t, "new version", updated.Version, int64(1))
	reread, err := s.Settings(ctxBg)
	noError(t, err)
	equal(t, "persisted days", *reread.Settings.TextRetentionDays, 14)
	equal(t, "persisted language", reread.Settings.MemoryLanguage, "en")
	equal(t, "untouched default", reread.Settings.StoresImages, true)

	_, err = s.UpdateSettings(ctxBg, 0, func(*HostSettings) error { return nil }, at(6))
	expectError(t, err, ErrSettingsVersionConflict)
	bad := -1
	_, err = s.UpdateSettings(ctxBg, 1, func(h *HostSettings) error { h.TextRetentionDays = &bad; return nil }, at(6))
	expectError(t, err, ErrInvalidSettings)

	page, err := s.ChangesSince(ctxBg, 0, 0)
	noError(t, err)
	if !changeKeys(page)["settings/"] {
		t.Fatal("settings change not recorded")
	}
}

// 设置在重新打开之后保留；JSON 的键与 Swift 的 config.json 相同。
func TestSettings_SurviveReopeningWithSwiftKeys(t *testing.T) {
	dir := t.TempDir()
	s := openStoreAt(t, dir)
	_, err := s.UpdateSettings(ctxBg, 0, func(h *HostSettings) error {
		h.MemoryModel = []byte(`{"mode":"apiKey","provider":"anthropic"}`)
		h.CloudEngineImages = true
		return nil
	}, at(1))
	noError(t, err)
	noError(t, s.Close())
	s = openStoreAt(t, dir)
	snap, err := s.Settings(ctxBg)
	noError(t, err)
	equal(t, "model", string(snap.Settings.MemoryModel), `{"mode":"apiKey","provider":"anthropic"}`)
	equal(t, "images", snap.Settings.CloudEngineImages, true)
	equal(t, "version", snap.Version, int64(1))
	equal(t, "swift key", count(t, s, "SELECT COUNT(*) FROM host_settings WHERE document LIKE '%\"consolidationModel\"%'"), 1)
}

// 旧版本的设置文档里有已移除的本机模型标签（`localModelTag`）：照常读出，其余的项不受影响；下次写入时不再写出。
func TestSettings_ReadDocumentsWithTheRemovedLocalModelTag(t *testing.T) {
	s := openStore(t)
	_, err := s.UpdateSettings(ctxBg, 0, func(h *HostSettings) error { h.MemoryLanguage = "ja"; return nil }, at(1))
	noError(t, err)
	exec(t, s, `UPDATE host_settings SET document = json_set(document, '$.localModelTag', 'mlx-community/gemma-4-e4b-it-4bit') WHERE id = 1`)
	snap, err := s.Settings(ctxBg)
	noError(t, err)
	equal(t, "language", snap.Settings.MemoryLanguage, "ja")
	equal(t, "embedding", snap.Settings.Embedding.IsConfigured(), false)
	_, err = s.UpdateSettings(ctxBg, snap.Version, func(h *HostSettings) error { return nil }, at(2))
	noError(t, err)
	equal(t, "tag dropped", count(t, s, "SELECT COUNT(*) FROM host_settings WHERE document LIKE '%localModelTag%'"), 0)
}

// 向量服务：本机（回环地址）直接可用；远程要确认过同一个地址；地址或模型缺一个就是没有配置。
func TestEmbeddingSettings_LocalityAndConfirmation(t *testing.T) {
	cases := []struct {
		settings                   EmbeddingSettings
		configured, remote, usable bool
	}{
		{EmbeddingSettings{}, false, false, false},
		{EmbeddingSettings{BaseURL: "http://localhost:11434/v1"}, false, false, false},
		{EmbeddingSettings{BaseURL: "http://localhost:11434/v1", Model: "m"}, true, false, true},
		{EmbeddingSettings{BaseURL: "http://192.168.1.20:11434/v1", Model: "m"}, true, true, false},
		{EmbeddingSettings{BaseURL: "https://api.openai.com/v1", Model: "m", ConfirmedRemote: "https://api.openai.com/v1"}, true, true, true},
		{EmbeddingSettings{BaseURL: "https://other.example/v1", Model: "m", ConfirmedRemote: "https://api.openai.com/v1"}, true, true, false},
	}
	for _, c := range cases {
		if c.settings.IsConfigured() != c.configured || c.settings.Remote() != c.remote || c.settings.Usable() != c.usable {
			t.Errorf("%+v: %v %v %v", c.settings, c.settings.IsConfigured(), c.settings.Remote(), c.settings.Usable())
		}
	}
}
