package app

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/assistant"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/mcpserver"
	"github.com/Penrose0v0/Amai/src/hub/internal/retrieval"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 检索索引（docs/project-structure-plan.md §5）：助手与对外 MCP 用同一套混合检索，每个访问主体一个索引文件——
// 索引里的记录由主体的授权决定，共用一个文件会互相覆盖。
//
//   - 助手：index/assistant-recall.sqlite（与之前相同）。
//   - 对外 MCP 的客户端：index/recall/<主体标识的散列>.sqlite，第一次检索时创建。
//
// 都是可重建的缓存：打不开时删掉重建。启动时打开已有的全部文件，删除后的清理（retrieval.Cleaner）覆盖每一个；
// 恢复备份、回滚接管时整个目录一起丢弃。

// recallFile 是一个打开的索引文件。
type recallFile struct {
	file  *store.RecallIndex
	index *retrieval.Index
}

// recallIndexes 持有全部打开的索引文件。
type recallIndexes struct {
	dir string
	log *slog.Logger

	mu sync.Mutex
	// assistant 是助手的索引；打不开时为 nil（助手不带记忆回答）。
	assistant *recallFile
	// principals 按文件名（principalRecallFileName）。
	principals map[string]*recallFile
	closed     bool
}

// openRecallFile 打开（必要时创建）一个索引文件；打不开时删掉重建，仍然不行时返回错误。
func openRecallFile(ctx context.Context, path string, log *slog.Logger) (*recallFile, error) {
	file, err := store.OpenRecallIndex(ctx, path, store.RecallIndexOptions{Logger: log})
	if err != nil {
		log.Warn("recall index unusable; rebuilding it", "error_type", errorType(err))
		for _, suffix := range []string{"", "-wal", "-shm"} {
			_ = os.Remove(path + suffix)
		}
		if file, err = store.OpenRecallIndex(ctx, path, store.RecallIndexOptions{Logger: log}); err != nil {
			return nil, err
		}
	}
	return &recallFile{file: file, index: retrieval.NewIndex(file, log)}, nil
}

// openRecallIndexes 打开助手的索引，以及之前已经建过的各个主体的索引。
func openRecallIndexes(ctx context.Context, indexDir string, log *slog.Logger) *recallIndexes {
	r := &recallIndexes{dir: indexDir, log: log, principals: map[string]*recallFile{}}
	if file, err := openRecallFile(ctx, filepath.Join(indexDir, store.RecallIndexFileName), log); err != nil {
		log.Error("recall index unavailable; the assistant answers without memory", "error_type", errorType(err))
	} else {
		r.assistant = file
	}
	entries, err := os.ReadDir(filepath.Join(indexDir, store.PrincipalRecallDirectory))
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		log.Warn("recall indexes of other principals unreadable", "error_type", errorType(err))
	}
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".sqlite") {
			continue
		}
		file, err := openRecallFile(ctx, filepath.Join(indexDir, store.PrincipalRecallDirectory, entry.Name()), log)
		if err != nil {
			log.Warn("a recall index is unavailable", "error_type", errorType(err))
			continue
		}
		r.principals[entry.Name()] = file
	}
	return r
}

// principalRecallFileName 是一个主体的索引文件名：标识的散列（标识里有 `:` 等字符，也不必出现在文件名里）。
func principalRecallFileName(principal domain.Principal) string {
	sum := sha256.Sum256([]byte(principal.Identifier()))
	return hex.EncodeToString(sum[:8]) + ".sqlite"
}

// assistantIndex 是助手的索引；没有时为 nil。
func (r *recallIndexes) assistantIndex() *retrieval.Index {
	if r == nil || r.assistant == nil {
		return nil
	}
	return r.assistant.index
}

// forPrincipal 是一个主体的索引，第一次用到时创建。
func (r *recallIndexes) forPrincipal(ctx context.Context, principal domain.Principal) (*retrieval.Index, error) {
	name := principalRecallFileName(principal)
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.closed {
		return nil, errors.New("app: the recall indexes are closed")
	}
	if file, ok := r.principals[name]; ok {
		return file.index, nil
	}
	dir := filepath.Join(r.dir, store.PrincipalRecallDirectory)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	file, err := openRecallFile(ctx, filepath.Join(dir, name), r.log)
	if err != nil {
		return nil, err
	}
	r.principals[name] = file
	return file.index, nil
}

// all 是全部打开的索引（删除后的清理用）。
func (r *recallIndexes) all() []*retrieval.Index {
	if r == nil {
		return nil
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	var out []*retrieval.Index
	if r.assistant != nil {
		out = append(out, r.assistant.index)
	}
	for _, file := range r.principals {
		out = append(out, file.index)
	}
	return out
}

func (r *recallIndexes) close() {
	if r == nil {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	r.closed = true
	if r.assistant != nil {
		_ = r.assistant.file.Close()
		r.assistant = nil
	}
	for name, file := range r.principals {
		_ = file.file.Close()
		delete(r.principals, name)
	}
}

// scrubDeleted 把用户删除的内容从每一个索引里清掉。compactFile 见 retrieval.Cleaner.ScrubDeleted。
func (h *Host) scrubDeleted(ctx context.Context, compactFile bool) (int, error) {
	var removed int
	var errs []error
	for _, index := range h.recalls.all() {
		n, err := retrieval.NewCleaner(h.Store, index).ScrubDeleted(ctx, compactFile)
		removed += n
		if err != nil {
			errs = append(errs, err)
		}
	}
	return removed, errors.Join(errs...)
}

// MARK: 对外 MCP 的检索来源

// mcpRecall 给每个对外 MCP 的客户端一个检索来源（assistant.DatabaseSource）：与助手同一套同步、混合检索与按需分类，
// 只是访问主体是客户端自己（external:mcp:<客户端>）、索引是它自己的文件。设置（向量服务、主时区）、凭据或客户端的授权
// 变了就重建。客户端的数量就是签发过令牌的数量，不另设上限。
type mcpRecall struct {
	h *Host

	mu      sync.Mutex
	sources map[string]mcpRecallSource
}

type mcpRecallSource struct {
	key    string
	source *assistant.DatabaseSource
}

// searchMemoryTrigger 写进分类事件的触发来源（与 mcpserver 对 search_memory 的按需分类相同）。
const searchMemoryTrigger = "downstream:search_memory"

// source 实现 mcpserver.Options.Recall。
func (m *mcpRecall) source(ctx context.Context, principal domain.Principal) (mcpserver.RecallSource, error) {
	h := m.h
	index, err := h.recalls.forPrincipal(ctx, principal)
	if err != nil {
		return nil, err
	}
	snap, err := h.Store.Settings(ctx)
	if err != nil {
		return nil, err
	}
	access, err := assistant.ReadAccessFor(ctx, h.Store, principal)
	if err != nil {
		return nil, err
	}
	// 凭据（向量服务的 API Key）变化时助手的 epoch 加一：同一个信号。
	key := strconv.FormatInt(h.assistant.epoch.Load(), 10) + "|" + strconv.FormatInt(snap.Version, 10) + "|" + accessKey(access)
	m.mu.Lock()
	defer m.mu.Unlock()
	if cached, ok := m.sources[principal.Identifier()]; ok && cached.key == key {
		return cached.source, nil
	}
	source := assistant.NewDatabaseSource(h.Store, index, assistant.RecallCategories(access), false, assistant.DatabaseSourceOptions{
		Principal: principal, Embedder: h.embedder(snap.Settings), Location: namedLocation(snap.Settings.PrimaryTimeZone),
		Logger: h.log, Now: h.now,
		Classification: assistant.ServiceClassification{
			Service: h.Privacy, Resolve: h.classifierAvailability, Store: h.Store, Trigger: searchMemoryTrigger, Principal: principal,
		},
	})
	if m.sources == nil {
		m.sources = map[string]mcpRecallSource{}
	}
	m.sources[principal.Identifier()] = mcpRecallSource{key: key, source: source}
	return source, nil
}

// all 是用过的各个检索来源（补算向量用）。
func (m *mcpRecall) all() []*assistant.DatabaseSource {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]*assistant.DatabaseSource, 0, len(m.sources))
	for _, cached := range m.sources {
		out = append(out, cached.source)
	}
	return out
}
