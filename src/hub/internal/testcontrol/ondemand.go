//go:build amai_testcontrol

package testcontrol

import (
	"context"
	"database/sql"
	"iter"
	"net/url"
	"path/filepath"
	"sync/atomic"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/privacy"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	tcv1 "github.com/Penrose0v0/Amai/src/hub/internal/testcontrol/gen/amai/v1"
)

// 对外 MCP 首次读取的评测（docs/benchmark.md §7.12）：数正式的按需分类发出的模型调用，读出逐条事件与分类覆盖，复制数据库。

// EnvMCPClassifier 选择正式的按需分类用的分类器。取值 "scripted" 时用 ScriptedClassifier（不调用模型）。
// 与 EnvClassifier 分开：那一个只影响测试控制服务自己的分类入口。
const EnvMCPClassifier = "AMAI_HUB_TEST_MCP_CLASSIFIER"

// modelCallCounter 数按需分类实际发出的模型调用（含失败的）。事件记录里只有条目数与用量，没有调用次数。
type modelCallCounter struct{ calls atomic.Int64 }

func (c *modelCallCounter) wrap(model llm.Model) llm.Model {
	return countedModel{Model: model, counter: c}
}

type countedModel struct {
	llm.Model
	counter *modelCallCounter
}

func (m countedModel) Stream(ctx context.Context, request llm.Request) iter.Seq2[llm.Event, error] {
	m.counter.calls.Add(1)
	return m.Model.Stream(ctx, request)
}

// scripted 是不调用模型的替身：每一批算一次调用。
func (c *modelCallCounter) scripted() privacy.Availability {
	return privacy.Available(countedClassifier{ScriptedClassifier{}, c}, "").WithTopics(countedClassifier{ScriptedTopics{}, c})
}

type countedClassifier struct {
	privacy.Classifier
	counter *modelCallCounter
}

func (c countedClassifier) Classify(ctx context.Context, batch privacy.Batch) (privacy.Result, error) {
	c.counter.calls.Add(1)
	return c.Classifier.Classify(ctx, batch)
}

func (s *service) GetOnDemandClassification(
	ctx context.Context, req *connect.Request[tcv1.GetOnDemandClassificationRequest],
) (*connect.Response[tcv1.GetOnDemandClassificationResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	maxLevel := req.Msg.GetMaxLevel()
	if maxLevel < 0 || maxLevel > int32(domain.MaxDelegated) {
		return nil, invalid("max_level is not a level a reader can be granted")
	}
	events, err := s.classificationEvents(ctx, req.Msg.GetAfterEventId())
	if err != nil {
		return nil, fail(err)
	}
	coverage, err := s.classificationCoverage(ctx, domain.PrivacyLevel(maxLevel))
	if err != nil {
		return nil, fail(err)
	}
	out := &tcv1.GetOnDemandClassificationResponse{ModelCalls: s.onDemandCalls.calls.Load()}
	for _, e := range events {
		out.Events = append(out.Events, &tcv1.ClassificationEvent{
			Id: e.ID, Trigger: e.Trigger, Classifier: e.Classifier, Contexts: int32(e.Contexts), Requested: int32(e.Requested),
			Classified: int32(e.Classified), Joined: int32(e.Joined), Outcome: e.Outcome, LatencyMilliseconds: int32(e.LatencyMilliseconds),
			InputTokens: int64(e.InputTokens), CachedInputTokens: int64(e.CachedInputTokens), OutputTokens: int64(e.OutputTokens),
		})
	}
	for _, c := range coverage {
		out.Coverage = append(out.Coverage, &tcv1.ClassificationCoverage{
			Layer: c.Layer, Total: int32(c.Total), Leveled: int32(c.Leveled), WithTopics: int32(c.WithTopics), Settled: int32(c.Settled),
		})
	}
	return connect.NewResponse(out), nil
}

func (s *service) SnapshotDatabase(
	ctx context.Context, req *connect.Request[tcv1.SnapshotDatabaseRequest],
) (*connect.Response[tcv1.SnapshotDatabaseResponse], error) {
	if err := requireOwner(ctx); err != nil {
		return nil, err
	}
	if !filepath.IsAbs(req.Msg.GetPath()) {
		return nil, invalid("path must be absolute")
	}
	if err := s.hub.Store.Backup(ctx, req.Msg.GetPath()); err != nil {
		return nil, fail(err)
	}
	return connect.NewResponse(&tcv1.SnapshotDatabaseResponse{}), nil
}

// MARK: 读取

// readDatabase 在一个只读的连接上读一次主数据库。查询只有评测用得到，不加进正式的存储层；同一个进程里另开的连接，读到的是已提交的内容。
func (s *service) readDatabase(ctx context.Context, body func(tx *sql.Tx) error) error {
	u := url.URL{Scheme: "file", Path: filepath.Join(s.dataDir, store.DatabaseFileName)}
	db, err := sql.Open("sqlite", u.String()+"?mode=ro&_pragma=query_only(ON)&_pragma=busy_timeout(5000)")
	if err != nil {
		return err
	}
	defer db.Close()
	tx, err := db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	return body(tx)
}

// classificationEvent 是一次按需分类请求的记录。
type classificationEvent struct {
	store.PrivacyClassificationEvent
	ID int64
}

// classificationEvents 返回编号大于 after 的事件，按编号。
func (s *service) classificationEvents(ctx context.Context, after int64) ([]classificationEvent, error) {
	var out []classificationEvent
	err := s.readDatabase(ctx, func(tx *sql.Tx) error {
		rows, err := tx.Query(
			`SELECT id, trigger, COALESCE(principal, ''), COALESCE(classifier, ''), contexts, requested, classified, joined, outcome,
			        COALESCE(error, ''), latency_ms, input_tokens, output_tokens, cached_input_tokens
			 FROM privacy_classification_event WHERE id > ? ORDER BY id`, after)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var e classificationEvent
			if err := rows.Scan(&e.ID, &e.Trigger, &e.Principal, &e.Classifier, &e.Contexts, &e.Requested, &e.Classified, &e.Joined,
				&e.Outcome, &e.Error, &e.LatencyMilliseconds, &e.InputTokens, &e.OutputTokens, &e.CachedInputTokens); err != nil {
				return err
			}
			out = append(out, e)
		}
		return rows.Err()
	})
	return out, err
}

// classificationCoverage 是一层数据的分类情况（testcontrol.proto 的 ClassificationCoverage）。
type classificationCoverage struct {
	Layer                               string
	Total, Leveled, WithTopics, Settled int
}

// classificationCoverage 数出各层有多少条有等级、判定过类别，以及上限为 maxLevel、只开放一部分类别的读取方不用再等判定。
func (s *service) classificationCoverage(ctx context.Context, maxLevel domain.PrivacyLevel) ([]classificationCoverage, error) {
	layers := []struct{ name, from, level, topics string }{
		{"memory", "memory WHERE status = 'active'", "privacy_level", ""},
		{"activity", "activity WHERE COALESCE(privacy_level, 0) < 4", "privacy_level", "topics"},
		{"block", "block WHERE COALESCE(privacy_level, 0) < 4", "privacy_level", "topics"},
		{"title", "context WHERE window_title IS NOT NULL AND COALESCE(title_level, 0) < 4", "title_level", "title_topics"},
	}
	out := make([]classificationCoverage, 0, len(layers))
	err := s.readDatabase(ctx, func(tx *sql.Tx) error {
		for _, l := range layers {
			topics, settled := "0", l.level+" IS NOT NULL"
			if l.topics != "" {
				topics = l.topics + " IS NOT NULL"
				settled = "COALESCE(" + l.level + " > ?1 OR (" + l.level + " IS NOT NULL AND " + l.topics + " IS NOT NULL), 0)"
			}
			c := classificationCoverage{Layer: l.name}
			// ?1 总在语句里出现：长期记忆那一条不用它，参数个数也要对上。
			if err := tx.QueryRow(
				"SELECT COUNT(*), COALESCE(SUM("+l.level+" IS NOT NULL), 0), COALESCE(SUM("+topics+"), 0), COALESCE(SUM("+settled+"), 0) FROM "+l.from+
					" AND ?1 IS NOT NULL", int64(maxLevel),
			).Scan(&c.Total, &c.Leveled, &c.WithTopics, &c.Settled); err != nil {
				return err
			}
			out = append(out, c)
		}
		return nil
	})
	return out, err
}
