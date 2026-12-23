package retrieval

import (
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"log/slog"
	"math"
	"strings"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
	"github.com/Penrose0v0/Amai/src/hub/internal/textrules"
)

// Index 是助手的检索索引：建在 store.RecallIndex 之上，负责分词、内容哈希、向量的补算与混合检索。
// 对应 MemoryIndex（actor）。可以并发使用。
type Index struct {
	db  *store.RecallIndex
	log *slog.Logger
}

// NewIndex 包住一个打开的检索索引。logger 为 nil 时用 slog.Default()。
func NewIndex(db *store.RecallIndex, logger *slog.Logger) *Index {
	if logger == nil {
		logger = slog.Default()
	}
	return &Index{db: db, log: logger}
}

// Record 是一条来自主数据库的记录（长期记忆、活动），作为一个块进入索引。对应 MemoryIndex.IndexedRecord。
type Record struct {
	// Ref 是记录的标识（MemoryRef / ActivityRef），检索结果原样带回。
	Ref string
	// File 是分区对应的路径（`work.md`、`daily/2026-11-28.md`）：分区与日期范围的过滤按它进行。
	File    string
	Heading string
	Content string
	// Day 是活动所在的日期（当天 00:00）；长期记忆为 nil。
	Day *time.Time
}

// SyncResult 对应 MemoryIndex.RefreshResult。
type SyncResult = store.RecallSyncResult

// EmbeddingText 是送去计算向量的文字：标题加正文。对应 MemoryChunker.embeddingText。
func EmbeddingText(heading, content string) string {
	if heading == "" {
		return content
	}
	return heading + "\n" + content
}

// TextHash 是文字的哈希：SHA-256 的前 16 字节，小写十六进制。对应 MemoryChunker.hash。
func TextHash(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:16])
}

// RecordHash 是一条记录在索引里的内容哈希（也是向量缓存的键）：向量文本的哈希加所在的文件。
// 对应 MemoryIndex.syncRecords 里的 `MemoryChunker.hash(text) + "|" + record.file`。
func RecordHash(record Record) string {
	return TextHash(EmbeddingText(record.Heading, record.Content)) + "|" + record.File
}

// EstimatedTokens 估算 token 数：U+2E80 及以上的码位每个 1，其余每 4 个 1。对应 MemoryChunker.estimatedTokens。
func EstimatedTokens(text string) int {
	wide, narrow := 0, 0
	for _, r := range text {
		if r >= 0x2E80 {
			wide++
		} else {
			narrow++
		}
	}
	return wide + (narrow+3)/4
}

// RemovalGeneration 返回删除清理的次数。读主数据库之前取它，写入时交回（SyncRecords 的 readAt）。
func (x *Index) RemovalGeneration() int { return x.db.RemovalGeneration() }

// SyncRecords 让索引里的块与 records 一致：内容没变的保留（向量按内容哈希复用），变了的重建，不在其中的删除。
//
// records 是在代际 readAt 时读出的：之后发生过删除清理的话什么都不写，applied 为 false，调用方应当重新读取。
// 索引只是检索用的缓存：调用方拿到检索结果后要回主数据库按访问主体重新读取，不能把这里的文字当作真相。
func (x *Index) SyncRecords(ctx context.Context, records []Record, readAt int) (result SyncResult, applied bool, err error) {
	rows := make([]store.RecallRecord, len(records))
	for i, record := range records {
		text := EmbeddingText(record.Heading, record.Content)
		rows[i] = store.RecallRecord{
			Ref: record.Ref, File: record.File, Heading: record.Heading, Content: record.Content, Day: record.Day,
			Terms: strings.Join(textrules.IndexTerms(text), " "),
			Hash:  TextHash(text) + "|" + record.File,
		}
	}
	return x.db.SyncRecords(ctx, rows, readAt)
}

// RemoveRecordsNotIn 删掉索引里主数据库已经没有的记录（existing 是仍然存在的记录的标识），连同不再被引用的向量。
// 只删不加。返回删掉的块数。
func (x *Index) RemoveRecordsNotIn(ctx context.Context, existing map[string]bool) (int, error) {
	return x.db.RemoveRecordsNotIn(ctx, existing)
}

// ScrubDeletedContent 重建全文索引并截断 WAL，让被删内容不再留在索引文件里；清不干净时返回 domain.ErrResidueNotCleared。
// compactFile 另外重写整个文件（启动时用）。
func (x *Index) ScrubDeletedContent(ctx context.Context, compactFile bool) error {
	return x.db.ScrubDeletedContent(ctx, compactFile)
}

// Holds 报告索引里这条记录现在的文字是不是给出的这一份。
func (x *Index) Holds(ctx context.Context, record Record) (bool, error) {
	return x.db.HoldsRecord(ctx, record.Ref, RecordHash(record))
}

// Refs 返回索引里全部记录的标识。
func (x *Index) Refs(ctx context.Context) ([]string, error) { return x.db.Refs(ctx) }

// EmbeddingStatus 是向量的补算进度。对应 MemoryIndex.EmbeddingStatus。
type EmbeddingStatus struct {
	Chunks   int
	Embedded int
}

// EmbeddingStatus 返回不同内容的块数与其中在 model 下已有向量的个数。
func (x *Index) EmbeddingStatus(ctx context.Context, model string) (EmbeddingStatus, error) {
	chunks, embedded, err := x.db.EmbeddingStatus(ctx, model)
	return EmbeddingStatus{Chunks: chunks, Embedded: embedded}, err
}

// Swift 的默认参数：每批 16 块，一次最多 2000 块。
const (
	DefaultEmbedBatchSize = 16
	DefaultEmbedLimit     = 2000
)

// EmbedPending 给还没有向量的块补算向量。分批进行，每批之间可以被取消；返回这次算了多少块。
// 向量模型不可用时什么都不做。对应 MemoryIndex.embedPending。
//
// 向量按（模型，内容哈希）存放：换过模型时旧模型的向量在这里清掉、全部重算；维度由向量的长度体现，
// 检索时长度与问题向量不一致的向量不参与比较。
func (x *Index) EmbedPending(ctx context.Context, embedder Embedder, batchSize, limit int) (int, error) {
	if embedder == nil || !embedder.IsAvailable() {
		return 0, nil
	}
	if batchSize <= 0 {
		batchSize = DefaultEmbedBatchSize
	}
	if limit <= 0 {
		limit = DefaultEmbedLimit
	}
	model := embedder.Identifier()
	// 不再对应任何块的向量（内容改了、删了，或换过模型）直接清掉，索引不会无限增长。
	if err := x.db.PruneEmbeddings(ctx, model); err != nil {
		return 0, err
	}
	done := 0
	for done < limit {
		if err := ctx.Err(); err != nil {
			return done, err
		}
		pending, err := x.db.PendingEmbeddings(ctx, model, batchSize)
		if err != nil {
			return done, err
		}
		if len(pending) == 0 {
			break
		}
		texts := make([]string, len(pending))
		for i, item := range pending {
			texts[i] = EmbeddingText(item.Heading, item.Content)
		}
		vectors, err := embedder.Embed(ctx, texts, EmbedPassage)
		if err != nil {
			return done, err
		}
		if len(vectors) != len(pending) {
			break
		}
		embeddings := make([]store.RecallEmbedding, len(pending))
		for i, item := range pending {
			embeddings[i] = store.RecallEmbedding{Hash: item.Hash, Vector: EncodeVector(vectors[i])}
		}
		if err := x.db.StoreEmbeddings(ctx, model, embeddings); err != nil {
			return done, err
		}
		done += len(pending)
	}
	return done, nil
}

// EncodeVector 把向量编码成小端 float32 的原始字节。对应 MemoryIndex.encode（Apple Silicon 是小端）。
func EncodeVector(vector []float32) []byte {
	out := make([]byte, 4*len(vector))
	for i, v := range vector {
		binary.LittleEndian.PutUint32(out[4*i:], math.Float32bits(v))
	}
	return out
}

// MARK: 删除后的清理

// DerivedIDs 是清理用到的主数据库接口。*store.Store 满足它。
type DerivedIDs interface {
	DerivedRecordIDs(ctx context.Context, principal domain.Principal) (memories, activities map[string]bool, err error)
}

// Cleaner 在用户删除数据之后清理检索索引。对应 Sources/AmaiAssistant/RecallIndexCleaner.swift。
//
// 索引里有记忆与活动的正文、分词与向量。索引的同步只在助手被使用时运行，所以删除不能等它：
// **删除的编排与 Hub 启动时都要调用 ScrubDeleted**，把主数据库已经没有的记录从索引里删掉，
// 再重建全文索引、截断 WAL，让被删内容不再留在索引文件里。
//
// 不依赖助手的配置：没有选模型、没有任何授权时也能清理。只删不加——哪些记录该进索引仍由助手的同步按授权决定；
// 没被删除的块原样保留（连同向量），检索结果不变。
type Cleaner struct {
	database DerivedIDs
	index    *Index
}

// NewCleaner 只用主数据库与索引构造，与助手的任何对象无关。
func NewCleaner(database DerivedIDs, index *Index) *Cleaner {
	return &Cleaner{database: database, index: index}
}

// ScrubDeleted 返回从索引里删掉的记录数。清不干净（WAL 截不断）时返回 domain.ErrResidueNotCleared；
// 主数据库的删除在此之前已经完成，不受影响。compactFile：另外重写索引文件，清掉旧版本留在空闲页里的内容，启动时用。
func (c *Cleaner) ScrubDeleted(ctx context.Context, compactFile bool) (int, error) {
	// 先读主数据库、再删索引：读到的一定是删除之后的状态。
	memories, activities, err := c.database.DerivedRecordIDs(ctx, domain.Owner())
	if err != nil {
		return 0, err
	}
	// 标识的写法与同步相同。
	existing := make(map[string]bool, len(memories)+len(activities))
	for id := range memories {
		existing[MemoryRef(id)] = true
	}
	for id := range activities {
		existing[ActivityRef(id)] = true
	}
	removed, err := c.index.RemoveRecordsNotIn(ctx, existing)
	if err != nil {
		return 0, err
	}
	if err := c.index.ScrubDeletedContent(ctx, compactFile); err != nil {
		return removed, err
	}
	if removed > 0 {
		c.index.log.Info("recall index scrubbed", "removed", removed)
	}
	return removed, nil
}
