package retrieval

import (
	"context"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
)

// EmbeddingKind 区分"问题"与"被检索的段落"：检索用的模型通常要求两者加不同的前缀。对应 TextEmbeddingKind。
type EmbeddingKind int

const (
	EmbedQuery EmbeddingKind = iota
	EmbedPassage
)

// Embedder 把文字变成向量，供语义检索使用。对应 Sources/AmaiCore/TextEmbedding.swift 的 TextEmbedder。
// 实现可替换；没有可用的实现时检索退回纯关键词。实现必须可以并发使用。
type Embedder interface {
	// Identifier 是模型标识。向量按它分开存放：换模型后旧向量不再参与比较，而是重新计算。
	Identifier() string
	// IsAvailable 报告现在是否可用。不可用时调用方不等待，直接走关键词检索。
	IsAvailable() bool
	// SimilarityRange 是余弦相似度的有效区间：下界是"毫不相关的两段文字"的典型值，上界是"明确相关"的典型值。
	// 各模型的相似度刻度差别很大，检索时按这个区间换算成 0…1 的得分，门槛才有意义。
	SimilarityRange() (low, high float32)
	// Embed 返回与输入一一对应的单位向量。
	Embed(ctx context.Context, texts []string, kind EmbeddingKind) ([][]float32, error)
}

// EmbedClient 是外部向量服务的客户端（*openaicompat.EmbeddingClient 满足它；测试用假实现）。
type EmbedClient interface {
	Embed(ctx context.Context, texts []string) ([][]float32, error)
	BaseURL() string
	Model() string
}

// qwen3QueryInstruction 是 Qwen3-Embedding 对问题要求的任务说明（与原来的内置向量模型 MLXTextEmbedder 相同，ADR-0011）。
// 段落不加前缀。
const qwen3QueryInstruction = "Instruct: Given a question about the user's past activities and notes, retrieve the memory entries that answer it\nQuery:"

// ServiceEmbedder 经外部向量服务（OpenAI 兼容的 `/embeddings`：云端 API、Ollama、llama.cpp 等）计算向量
// （docs/project-structure-plan.md §5）。
//
// 服务不在本机（domain.IsOnDeviceURL）时，送去计算向量的文字会离开本机：与对话模型一样先过外发闸门——
// 被检索的段落（记忆与活动的正文）按数据段处理（凭据替换 + 本地 L4 检测，命中的行换成占位说明），问题只做凭据替换。
// 远程服务还要用户确认之后才会被构造（由装配的一方判断）。
type ServiceEmbedder struct {
	client      EmbedClient
	identifier  string
	queryPrefix string
	offDevice   bool
	gate        llm.EgressGate
}

// NewServiceEmbedder 创建外部向量服务的 embedder。
func NewServiceEmbedder(client EmbedClient) *ServiceEmbedder {
	model := strings.TrimSpace(client.Model())
	embedder := &ServiceEmbedder{
		client: client, identifier: EmbeddingIdentifier(model),
		offDevice: !domain.IsOnDeviceURL(client.BaseURL()), gate: llm.StandardGate,
	}
	// Qwen3-Embedding 系列（Ollama 的 `qwen3-embedding`、Hugging Face 的 `Qwen3-Embedding-0.6B` 等）沿用原来的问题前缀；
	// 其他模型不加前缀。
	if strings.Contains(strings.ToLower(model), "qwen3-embedding") {
		embedder.queryPrefix = qwen3QueryInstruction
	}
	return embedder
}

// EmbeddingIdentifier 是向量在索引里的模型标识。换模型（模型名变了）时旧向量不再参与比较，在下一次补算时清掉、全部重算。
func EmbeddingIdentifier(model string) string { return "embed:" + strings.TrimSpace(model) }

// SendsDataOffDevice 报告送去计算向量的文字是否离开本机。
func (e *ServiceEmbedder) SendsDataOffDevice() bool { return e.offDevice }

// Identifier 实现 Embedder。
func (e *ServiceEmbedder) Identifier() string { return e.identifier }

// IsAvailable 实现 Embedder：构造出来就是可用的。服务暂时不可用时 Embed 报错，检索退回关键词、补算下次再试。
func (e *ServiceEmbedder) IsAvailable() bool { return true }

// SimilarityRange 实现 Embedder。沿用 Qwen3-Embedding-0.6B 在合成记忆库上的实测（无关内容的相似度中位数约 0.29、
// 九成在 0.40 以下，相关内容平均 0.54）。其他模型的刻度没有实测（已知局限，见 docs/project-structure-plan.md §5）。
func (e *ServiceEmbedder) SimilarityRange() (float32, float32) { return 0.30, 0.62 }

// Embed 实现 Embedder。
func (e *ServiceEmbedder) Embed(ctx context.Context, texts []string, kind EmbeddingKind) ([][]float32, error) {
	if len(texts) == 0 {
		return nil, nil
	}
	prepared := make([]string, len(texts))
	for i, text := range texts {
		if e.offDevice {
			if kind == EmbedQuery {
				result, err := e.gate.Screen(text)
				if err != nil {
					return nil, err
				}
				text = result.Text
			} else {
				text = e.gate.ScreenedData(text, llm.PrivacyContext{})
			}
		}
		if kind == EmbedQuery {
			text = e.queryPrefix + text
		}
		prepared[i] = text
	}
	return e.client.Embed(ctx, prepared)
}
