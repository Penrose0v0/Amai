package store

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"unicode"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

// 内容涉及的类别与权限（ADR-0024 决定一、docs/permission-categories-design.md）：
//
//   - 活动与屏幕历史的内容，除了这一层自己的授权，还要它涉及的每个类别都对这个客户端开放、等级也不超过那个类别的上限；
//   - 没有判定过的按涉及全部六个类别处理：只有六个类别都开放的客户端读得到；
//   - L1 及以上却没有类别的算 general：否则"没有类别"会成为绕过授权的口子。
//
// 长期记忆、分区笔记与人物不看这里：它们按所在的分区授权。用户本人与 Amai 自己的引擎不受影响。

// topicsByUser 是 activity.topics 里的标记：由用户设定，不再随来源与重新判定变化。
const topicsByUser = 64

// sentenceRule 是切句规则（splitSentences）的版本，写在 topic_parts 的第一项。规则改变时加一：旧的各句类别随之不再使用，按整条判断。
const sentenceRule = 1

// noTopics 用在按分区授权的读取（长期记忆、分区笔记）：那里不看类别。
const noTopics = ""

// effectiveTopics 是一项内容用来判定权限的类别。
func effectiveTopics(level, topics sql.NullInt64) domain.Topics {
	if !topics.Valid {
		return domain.AllTopics
	}
	found := domain.Topics(topics.Int64) & domain.AllTopics
	if found == 0 && level.Int64 > 0 {
		return domain.TopicGeneral
	}
	return found
}

// closedTopics 按等级列出一个客户端没有开放的类别：第 k 项是 k 级的内容涉及了就读不到的类别。
func closedTopics(q querier, principal domain.Principal) (closed [int(domain.MaxDelegated) + 1]domain.Topics, err error) {
	for i, category := range domain.MemoryCategories {
		grant, err := fetchGrant(q, principal, domain.ScopeMemory(category))
		if err != nil {
			return closed, err
		}
		for level := range closed {
			if grant == nil || int64(level) > grant.ceiling() {
				closed[level] |= 1 << i
			}
		}
	}
	return closed, nil
}

// topicCondition 是 effectiveTopics 与 closed 的比较的 SQL 版。
func (v visibility) topicCondition(level, topics string) string {
	if !v.limitsTopics() {
		return "1"
	}
	if topics == noTopics {
		// 受类别限制的读取没有给出类别列：按没有判定处理。
		topics = "NULL"
	}
	return fmt.Sprintf(
		"((CASE WHEN %[2]s IS NULL THEN %[3]d WHEN %[2]s & %[3]d = 0 AND %[1]s > 0 THEN %[4]d ELSE %[2]s & %[3]d END) & "+
			"(CASE %[1]s WHEN 0 THEN %[5]d WHEN 1 THEN %[6]d ELSE %[7]d END)) = 0",
		level, topics, domain.AllTopics, domain.TopicGeneral, v.closed[0], v.closed[1], v.closed[2])
}

func (v visibility) closedAt(level sql.NullInt64) domain.Topics {
	return v.closed[min(level.Int64, int64(domain.MaxDelegated))]
}

func (v visibility) limitsTopics() bool {
	return v.kind == visibleDownstream && v.closed != [int(domain.MaxDelegated) + 1]domain.Topics{}
}

// TopicNeed 说明一个客户端读某一层时，哪些等级的内容要先判定类别才知道能不能读。零值：都不需要
// （用户本人、引擎、六个类别全部开放的客户端，以及判定了也读不到的等级）。
type TopicNeed struct {
	levels [int(domain.MaxDelegated) + 1]bool
}

// Any 报告有没有需要判定的等级。
func (n TopicNeed) Any() bool { return n != TopicNeed{} }

// Includes 报告这个等级的内容要不要判定。
func (n TopicNeed) Includes(level *domain.PrivacyLevel) bool {
	return level != nil && *level >= 0 && int(*level) < len(n.levels) && n.levels[*level]
}

// condition：等级在需要判定之列、类别还没有判定。
func (n TopicNeed) condition(level, topics string) string {
	var levels []string
	for level, needed := range n.levels {
		if needed {
			levels = append(levels, strconv.Itoa(level))
		}
	}
	// COALESCE：没有等级时结果是假，不是 NULL。
	return "(" + topics + " IS NULL AND COALESCE(" + level + ", -1) IN (" + strings.Join(levels, ", ") + "))"
}

func (v visibility) topicNeed() TopicNeed {
	var need TopicNeed
	if v.kind != visibleDownstream {
		return need
	}
	for level := range need.levels {
		// L1 及以上至少有一个类别：六个都没有开放时，判定了也读不到。
		need.levels[level] = int64(level) <= v.ceiling && v.closed[level] != 0 && (level == 0 || v.closed[level] != domain.AllTopics)
	}
	return need
}

// TopicNeed 返回一个客户端读某一层之前要判定哪些内容的类别。没有授权时不需要（反正读不到）。
func (s *Store) TopicNeed(ctx context.Context, principal domain.Principal, scope domain.AccessScope) (TopicNeed, error) {
	var need TopicNeed
	err := s.read(ctx, func(tx *sql.Tx) error {
		vis, ok, err := visibilityIfGranted(tx, principal, scope)
		if err != nil || !ok {
			return err
		}
		need = vis.topicNeed()
		return nil
	})
	return need, err
}

// unionTopics 合并两份判定；没有判定的一份不参与，两份都没有时仍是没有判定。
func unionTopics(a, b sql.NullInt64) sql.NullInt64 {
	switch {
	case !a.Valid:
		return b
	case !b.Valid:
		return a
	default:
		return sql.NullInt64{Int64: a.Int64 | b.Int64, Valid: true}
	}
}

func topicsPointer(v sql.NullInt64) *domain.Topics {
	if !v.Valid {
		return nil
	}
	t := domain.Topics(v.Int64) & domain.AllTopics
	return &t
}

func topicsArg(t *domain.Topics) sql.NullInt64 {
	if t == nil {
		return sql.NullInt64{}
	}
	return sql.NullInt64{Int64: int64(*t & domain.AllTopics), Valid: true}
}

// MARK: 活动

// splitSentences 把活动的摘要切成句子，拼起来与原文逐字节相同。在换行与中日文的句末标点、分号之后切开；
// 半角的句末标点只在后面是空白时切，免得切开网址与小数。
func splitSentences(text string) []string {
	var out []string
	start, ended := 0, false
	previous := rune(0)
	for i, r := range text {
		space := unicode.IsSpace(r)
		if strings.ContainsRune(".!?;", previous) && space {
			ended = true
		}
		if ended && !space && !strings.ContainsRune("。！？；!?;」』”’）)", r) {
			out = append(out, text[start:i])
			start, ended = i, false
		}
		if strings.ContainsRune("\n。！？；", r) {
			ended = true
		}
		previous = r
	}
	if start < len(text) {
		out = append(out, text[start:])
	}
	return out
}

// activityCondition 是活动能不能读的条件：整条可读，或者能按句拆开、标题可读、至少有一句可读。
// 能拆开的活动交付之前要经 visibleActivity 去掉读不到的句子。
func (v visibility) activityCondition(alias string) (string, []any) {
	level, topics, parts := alias+"privacy_level", alias+"topics", alias+"topic_parts"
	whole, args := v.condition(level, topics)
	if !v.limitsTopics() {
		return whole, args
	}
	closed := fmt.Sprintf("(CASE %s WHEN 0 THEN %d WHEN 1 THEN %d ELSE %d END)", level, v.closed[0], v.closed[1], v.closed[2])
	open := func(value string) string {
		return fmt.Sprintf("(CASE WHEN %[1]s = 0 AND %[2]s > 0 THEN %[3]d ELSE %[1]s END) & %[4]s = 0", value, level, domain.TopicGeneral, closed)
	}
	return fmt.Sprintf(`(%[1]s OR (%[2]s IS NOT NULL AND %[2]s <= ? AND %[3]s IS NOT NULL AND json_extract(%[3]s, '$[0]') = %[4]d AND %[5]s
		AND EXISTS (SELECT 1 FROM json_each(%[3]s) part WHERE part.key > 1 AND %[6]s)))`,
		whole, level, parts, sentenceRule, open("json_extract("+parts+", '$[1]')"), open("part.value")), append(args, v.ceiling)
}

// allowsActivity 是 activityCondition 的内存版本：whole 表示整条可读；否则 sentences 列出各句可不可读，都读不到时为 nil。
func (v visibility) allowsActivity(level, topics sql.NullInt64, stored sql.NullString) (whole bool, sentences []bool) {
	if v.allows(level, topics) {
		return true, nil
	}
	parts, ok := decodeTopicParts(stored)
	if !ok || !v.limitsTopics() || !v.allows(level, topicsArg(&parts[0])) {
		return false, nil
	}
	sentences = make([]bool, len(parts)-1)
	for i := range sentences {
		sentences[i] = v.allows(level, topicsArg(&parts[i+1]))
	}
	if !slices.Contains(sentences, true) {
		return false, nil
	}
	return false, sentences
}

// visibleActivity 从一条活动里去掉这个主体读不到的句子；什么都读不到时返回 false。没有任何地方说明去掉过内容。
func (v visibility) visibleActivity(a activityRow) (activityRow, bool) {
	whole, readable := v.allowsActivity(a.level, a.topics, a.parts)
	if whole {
		return a, true
	}
	sentences := splitSentences(a.summary)
	if readable == nil || len(readable) != len(sentences) {
		return a, false
	}
	var kept strings.Builder
	for i, sentence := range sentences {
		if readable[i] {
			kept.WriteString(sentence)
		}
	}
	a.summary, a.trimmed = strings.TrimSpace(kept.String()), true
	// 分类、应用与类别说的是整条活动。
	a.category, a.apps, a.topics = "", "[]", sql.NullInt64{}
	return a, true
}

// decodeTopicParts 读出标题与各句的类别；不是现在的切句规则写下的返回 false。
func decodeTopicParts(stored sql.NullString) ([]domain.Topics, bool) {
	var values []int
	if !stored.Valid || json.Unmarshal([]byte(stored.String), &values) != nil || len(values) < 3 || values[0] != sentenceRule {
		return nil, false
	}
	parts := make([]domain.Topics, len(values)-1)
	for i, value := range values[1:] {
		if value < 0 || value > int(domain.AllTopics) {
			return nil, false
		}
		parts[i] = domain.Topics(value)
	}
	return parts, true
}

// storeActivityTopics 写下一条活动的判定：title 是标题的类别，sentences 是各句的。直接引用的内容块带来的类别并进整条；
// 它们不全在某一句里时，说明有信息没有定位到，不能按句拆开。
func storeActivityTopics(tx *sql.Tx, id string, title domain.Topics, sentences []domain.Topics) error {
	var evidence int64
	if err := tx.QueryRow("SELECT evidence_topics FROM activity WHERE id = ?", id).Scan(&evidence); err != nil {
		return err
	}
	values, own := []int{sentenceRule, int(title)}, title
	for _, topics := range sentences {
		values, own = append(values, int(topics)), own|topics
	}
	var parts sql.NullString
	if len(sentences) > 0 && domain.Topics(evidence)&^own == 0 {
		encoded, err := json.Marshal(values)
		if err != nil {
			return err
		}
		parts = sql.NullString{String: string(encoded), Valid: true}
	}
	_, err := tx.Exec("UPDATE activity SET topics = ?, topic_parts = ? WHERE id = ?", int64(own)|evidence, parts, id)
	return err
}

// gatherEvidenceTopics 把一条活动直接引用的内容块已有的类别累计进来，在证据、内容或证据的类别改变之后调用。
// 整条引用的感知数据不算：同屏无关的内容会让活动几乎总是涉及多个类别（docs/permission-categories-design.md §2.2）。
func gatherEvidenceTopics(tx *sql.Tx, ref DerivedRef) error {
	if !ref.IsActivity() {
		return nil
	}
	cited, err := queryInt64s(tx, `SELECT DISTINCT b.topics FROM link l JOIN block b ON b.id = CAST(l.to_id AS INTEGER)
		WHERE l.from_kind = 'activity' AND l.from_id = ? AND l.to_kind = 'block' AND l.role = 'key' AND l.state = 'valid' AND b.topics > 0`, ref.id)
	if err != nil || len(cited) == 0 {
		return err
	}
	var found int64
	for _, topics := range cited {
		found |= topics & int64(domain.AllTopics)
	}
	_, err = tx.Exec(`UPDATE activity SET evidence_topics = evidence_topics | ?1,
		    topic_parts = CASE WHEN ?1 & ~COALESCE(topics, 0) = 0 THEN topic_parts END,
		    topics = CASE WHEN topics IS NULL OR topics & ?2 <> 0 THEN topics ELSE topics | ?1 END
		WHERE id = ?3 AND evidence_topics | ?1 <> evidence_topics`, found, topicsByUser, ref.id)
	return err
}

// resetActivityTopics：文字变了，原来的判定作废，等下一次读到时重新判定。用户自己改写时，用户设定的保留；
// 别人改写时，用户设定的类别作为底线留下——与隐私等级只升不降相同。
func resetActivityTopics(tx *sql.Tx, id string, byUser bool) error {
	keep := ""
	if byUser {
		keep = fmt.Sprintf(" AND topics & %d = 0", topicsByUser)
	}
	_, err := tx.Exec(fmt.Sprintf(`UPDATE activity SET topics = NULL, topic_parts = NULL,
		    evidence_topics = evidence_topics | CASE WHEN topics & %[1]d <> 0 THEN topics & %[2]d ELSE 0 END
		WHERE id = ? AND topics IS NOT NULL`, topicsByUser, domain.AllTopics)+keep, id)
	return err
}

// SetActivityTopics 是用户手动设定一条活动涉及的类别（不需要模型）；之后不再随来源变化，也不再按句拆开。
// topics 为 nil 时撤掉设定，回到自动判定。
func (s *Store) SetActivityTopics(ctx context.Context, id string, topics *domain.Topics) error {
	if topics != nil && *topics&^domain.AllTopics != 0 {
		return domain.InvalidWrite("unknown topics")
	}
	id = canonicalOrRaw(id)
	var value sql.NullInt64
	if topics != nil {
		value = sql.NullInt64{Int64: int64(*topics) | topicsByUser, Valid: true}
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		// 撤掉设定时，设定之前累计的证据类别仍在；用户设定过的类别不留作底线。
		res, err := tx.Exec("UPDATE activity SET topics = ?, topic_parts = NULL WHERE id = ?", value, id)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return domain.NotFound("activity", id)
		}
		return nil
	})
}

// MARK: 按需判定

// TopicItem 是等待判定类别的一条活动或笔记。
type TopicItem struct {
	Target DerivedClassificationTarget
	// Context：所在位置，与隐私定级相同。
	Context string
	// Title、Sentences：标题（笔记没有）与各句。
	Title     string
	Sentences []string
}

// DerivedMissingTopics 返回这些派生数据里等级在 need 之内、还没有判定类别的。只有活动与每天的笔记有类别。
// 与 UnclassifiedDerived 一样只给用户本人与 Amai 自己的引擎；L4 不在其中（need 只到 L2）。
func (s *Store) DerivedMissingTopics(
	ctx context.Context, principal domain.Principal, targets []DerivedClassificationTarget, need TopicNeed,
) ([]TopicItem, error) {
	if !need.Any() {
		return nil, nil
	}
	var items []TopicItem
	err := s.read(ctx, func(tx *sql.Tx) error {
		if principal.IsDownstream() {
			return domain.AccessDenied(principal, "privacy_classification")
		}
		if _, err := visibilityFor(tx, principal, domain.ScopeEngine); err != nil {
			return err
		}
		for _, target := range targets {
			item := TopicItem{Target: target}
			var body []byte
			var where string
			var err error
			switch target.kind {
			case "activity":
				err = tx.QueryRow("SELECT title, summary, 'activity · ' || day FROM activity WHERE id = ? AND "+need.condition("privacy_level", "topics"),
					target.id).Scan(&item.Title, &body, &where)
			case "note":
				err = tx.QueryRow("SELECT body, 'note · ' || scope FROM note WHERE id = ? AND scope LIKE 'daily:%' AND "+
					need.condition("privacy_level", "topics"), target.id).Scan(&body, &where)
			default:
				continue
			}
			if errors.Is(err, sql.ErrNoRows) {
				continue
			}
			if err != nil {
				return err
			}
			item.Context, item.Sentences = where, splitSentences(string(body))
			items = append(items, item)
		}
		return nil
	})
	return items, err
}

// ApplyDerivedTopics 写回一条活动或笔记的判定。判定期间文字变了、已经被用户设定过的不写，返回 false。
func (s *Store) ApplyDerivedTopics(ctx context.Context, item TopicItem, title domain.Topics, sentences []domain.Topics) (bool, error) {
	if len(sentences) != len(item.Sentences) {
		return false, domain.InvalidWrite("topics do not match the sentences")
	}
	text, written := strings.Join(item.Sentences, ""), false
	err := s.write(ctx, func(tx *sql.Tx) error {
		written = false
		if item.Target.kind == "note" {
			all := domain.Topics(0)
			for _, topics := range sentences {
				all |= topics
			}
			res, err := tx.Exec("UPDATE note SET topics = ? WHERE id = ? AND body = ? AND topics IS NULL", int64(all), item.Target.id, []byte(text))
			if err != nil {
				return err
			}
			n, _ := res.RowsAffected()
			written = n > 0
			return nil
		}
		var unchanged bool
		err := tx.QueryRow("SELECT title = ? AND summary = ? AND topics IS NULL FROM activity WHERE id = ?", item.Title, text, item.Target.id).Scan(&unchanged)
		if errors.Is(err, sql.ErrNoRows) || (err == nil && !unchanged) {
			return nil
		}
		if err != nil {
			return err
		}
		written = true
		return storeActivityTopics(tx, item.Target.id, title, sentences)
	})
	return written, err
}

// ScreenTopics 是一个窗口里若干项的判定。
type ScreenTopics struct {
	ContextID int64
	// ObservationID 在 ContextID 为 0 时用来找上下文。
	ObservationID string
	App, Title    *domain.Topics
	Blocks        map[int64]domain.Topics
}

// ApplyScreenTopics 写回屏幕内容的判定，与同一信息的其他表示合并、传给引用它们的活动。已经判定过的取并集。返回写入的项数。
func (s *Store) ApplyScreenTopics(ctx context.Context, found ScreenTopics) (int, error) {
	written := 0
	err := s.write(ctx, func(tx *sql.Tx) error {
		written = 0
		if found.ContextID == 0 {
			err := tx.QueryRow("SELECT context_id FROM observation WHERE id = ?", canonicalID(found.ObservationID)).Scan(&found.ContextID)
			if errors.Is(err, sql.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
		}
		for column, topics := range map[string]*domain.Topics{"app_topics": found.App, "title_topics": found.Title} {
			if topics == nil {
				continue
			}
			res, err := tx.Exec("UPDATE context SET "+column+" = COALESCE("+column+", 0) | ? WHERE id = ?", int64(*topics&domain.AllTopics), found.ContextID)
			if err != nil {
				return err
			}
			n, _ := res.RowsAffected()
			written += int(n)
		}
		var ids []int64
		for id, topics := range found.Blocks {
			res, err := tx.Exec("UPDATE block SET own_topics = COALESCE(own_topics, 0) | ? WHERE id = ? AND context_id = ?",
				int64(topics&domain.AllTopics), id, found.ContextID)
			if err != nil {
				return err
			}
			if n, _ := res.RowsAffected(); n > 0 {
				ids = append(ids, id)
			}
		}
		slices.Sort(ids)
		written += len(ids)
		return s.settleBlockLevels(tx, ids)
	})
	return written, err
}
