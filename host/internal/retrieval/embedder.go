package retrieval

import (
	"context"
	"errors"
	"strings"

	"github.com/Penrose0v0/Amai/host/internal/llm"
	"github.com/Penrose0v0/Amai/host/internal/llm/inference"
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

// DefaultEmbeddingModelTag 对应 MLXTextEmbedder.defaultModelTag。
const DefaultEmbeddingModelTag = "mlx-community/Qwen3-Embedding-0.6B-4bit-DWQ"

// EmbedClient 是推理服务客户端里计算向量的那一个方法（*inference.Client 满足它；测试用假实现）。
type EmbedClient interface {
	Embed(ctx context.Context, texts []string, kind inference.EmbedKind, model string) (inference.EmbedResponse, error)
}

// ErrEmbeddingModelMismatch：推理服务用来计算向量的模型不是索引记下的那一个。这样的向量不能与库里的比较。
var ErrEmbeddingModelMismatch = errors.New("retrieval: the inference service answered with a different embedding model")

// InferenceEmbedder 经本地推理服务计算向量。对应 Sources/AmaiInference/MLXTextEmbedder.swift
// （模型在推理服务的进程里；问题与段落的前缀由服务按 kind 添加）。
//
// 推理服务不在本机（跨设备部署）时，送去计算向量的文字会离开本机：这时与对话模型一样先过外发闸门——
// 被检索的段落（记忆与活动的正文）按数据段处理（凭据替换 + 本地 L4 检测，命中的行换成占位说明），
// 问题只做凭据替换。Swift 的向量模型在进程内，没有这一步；推理服务在本机时这里也不做任何改动，向量与 Swift 相同。
type InferenceEmbedder struct {
	client     EmbedClient
	modelTag   string
	identifier string
	available  func() bool
	// offDevice：推理服务不在本机。
	offDevice bool
	gate      llm.EgressGate
}

// endpointReporter 是能报告服务地址的客户端（*inference.Client）。
type endpointReporter interface {
	Endpoint() inference.Endpoint
}

// NewInferenceEmbedder 创建向量模型的客户端。modelTag 为空时用 DefaultEmbeddingModelTag。
// available 报告模型是否已经在推理服务那边就绪（例如从 `/v1/models` 得知已下载）；为 nil 时视为可用。
func NewInferenceEmbedder(client EmbedClient, modelTag string, available func() bool) *InferenceEmbedder {
	if modelTag == "" {
		modelTag = DefaultEmbeddingModelTag
	}
	// 与 MLXTextEmbedder.identifier 相同：`mlx:` 加仓库 id 的最后一段。
	name := modelTag
	if i := strings.LastIndex(modelTag, "/"); i >= 0 && i+1 < len(modelTag) {
		name = modelTag[i+1:]
	}
	embedder := &InferenceEmbedder{client: client, modelTag: modelTag, identifier: "mlx:" + name, available: available, gate: llm.StandardGate}
	if reporter, ok := client.(endpointReporter); ok {
		embedder.offDevice = !reporter.Endpoint().IsOnDevice()
	}
	return embedder
}

// SendsDataOffDevice 报告送去计算向量的文字是否离开本机。
func (e *InferenceEmbedder) SendsDataOffDevice() bool { return e.offDevice }

// Identifier 实现 Embedder。
func (e *InferenceEmbedder) Identifier() string { return e.identifier }

// IsAvailable 实现 Embedder。
func (e *InferenceEmbedder) IsAvailable() bool { return e.available == nil || e.available() }

// SimilarityRange 实现 Embedder。取值来自 MLXTextEmbedder.similarityRange（合成记忆库上的实测：
// 无关内容的相似度中位数约 0.29、九成在 0.40 以下，相关内容平均 0.54）。
func (e *InferenceEmbedder) SimilarityRange() (float32, float32) { return 0.30, 0.62 }

// Embed 实现 Embedder。
func (e *InferenceEmbedder) Embed(ctx context.Context, texts []string, kind EmbeddingKind) ([][]float32, error) {
	if len(texts) == 0 {
		return nil, nil
	}
	wire := inference.EmbedPassage
	if kind == EmbedQuery {
		wire = inference.EmbedQuery
	}
	if e.offDevice {
		screened := make([]string, len(texts))
		for i, text := range texts {
			if kind == EmbedQuery {
				result, err := e.gate.Screen(text)
				if err != nil {
					return nil, err
				}
				screened[i] = result.Text
			} else {
				screened[i] = e.gate.ScreenedData(text, llm.PrivacyContext{})
			}
		}
		texts = screened
	}
	response, err := e.client.Embed(ctx, texts, wire, e.modelTag)
	if err != nil {
		return nil, err
	}
	if response.Identifier != e.identifier {
		return nil, ErrEmbeddingModelMismatch
	}
	return response.Vectors, nil
}
