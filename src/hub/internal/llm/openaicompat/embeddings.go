package openaicompat

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/cloudhttp"
)

// EmbeddingConfig 配置向量接口（`POST {base}/embeddings`）的客户端。OpenAI、Ollama、llama.cpp 的 `llama-server`、
// LM Studio 等都提供这个接口。
type EmbeddingConfig struct {
	// 为空时不发 authorization（外部模型服务可以不要求 Key）。
	APIKey string
	// 没有缺省模型，必须给出。
	Model string
	// 为空时用 DefaultBaseURL（那时必须有 Key）。
	BaseURL string
	// nil 时用不跟随重定向的共享客户端。
	HTTPClient *http.Client
	// 一次请求的总超时；0 时为 60 秒。
	Timeout time.Duration
}

// EmbeddingClient 计算向量。可以并发使用。
type EmbeddingClient struct {
	config EmbeddingConfig
}

// NewEmbeddingClient 创建向量接口的客户端。
func NewEmbeddingClient(config EmbeddingConfig) *EmbeddingClient {
	if config.BaseURL == "" {
		config.BaseURL = DefaultBaseURL
	}
	if config.HTTPClient == nil {
		config.HTTPClient = cloudhttp.NewHTTPClient()
	}
	if config.Timeout <= 0 {
		config.Timeout = 60 * time.Second
	}
	return &EmbeddingClient{config: config}
}

// BaseURL 是服务地址（判断本机还是远程用）。
func (c *EmbeddingClient) BaseURL() string { return c.config.BaseURL }

// Model 是模型名。
func (c *EmbeddingClient) Model() string { return c.config.Model }

// errBadEmbeddingResponse：响应不是约定的格式，或向量的个数、维度不对。
var errBadEmbeddingResponse = errors.New("openaicompat: the embeddings response is not in the expected format")

// Embed 返回与输入一一对应的单位向量（服务给出的向量不一定归一化，这里统一归一化）。
func (c *EmbeddingClient) Embed(ctx context.Context, texts []string) ([][]float32, error) {
	if len(texts) == 0 {
		return nil, nil
	}
	if c.config.APIKey == "" && c.config.BaseURL == DefaultBaseURL {
		return nil, &llm.CallError{Kind: llm.KindMissingAPIKey}
	}
	if c.config.Model == "" {
		return nil, &llm.CallError{Kind: llm.KindMissingModel}
	}
	body, err := json.Marshal(map[string]any{"model": c.config.Model, "input": texts, "encoding_format": "float"})
	if err != nil {
		return nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err}
	}
	ctx, cancel := context.WithTimeout(ctx, c.config.Timeout)
	defer cancel()
	headers := map[string]string{"content-type": "application/json"}
	if c.config.APIKey != "" {
		headers["authorization"] = "Bearer " + c.config.APIKey
	}
	request, err := cloudhttp.NewRequest(ctx, cloudhttp.JoinURL(c.config.BaseURL, "embeddings"), body, headers)
	if err != nil {
		return nil, &llm.CallError{Kind: llm.KindBadRequest, Err: err}
	}
	response, err := c.config.HTTPClient.Do(request)
	if err != nil {
		return nil, &llm.CallError{Kind: llm.KindNetwork, Err: err}
	}
	defer response.Body.Close()
	data, err := io.ReadAll(io.LimitReader(response.Body, 256<<20))
	if err != nil {
		return nil, &llm.CallError{Kind: llm.KindNetwork, Err: err}
	}
	if response.StatusCode < 200 || response.StatusCode > 299 {
		return nil, cloudhttp.StandardError(response.StatusCode, data)
	}
	var decoded struct {
		Data []struct {
			Index     int       `json:"index"`
			Embedding []float64 `json:"embedding"`
		} `json:"data"`
	}
	if err := json.Unmarshal(data, &decoded); err != nil || len(decoded.Data) != len(texts) {
		return nil, errBadEmbeddingResponse
	}
	// 有的服务不给 index（全是 0）：按出现的顺序。
	indexed := false
	for _, item := range decoded.Data {
		indexed = indexed || item.Index != 0
	}
	vectors := make([][]float32, len(texts))
	dimension := -1
	for position, item := range decoded.Data {
		index := position
		if indexed {
			index = item.Index
		}
		if index < 0 || index >= len(texts) || vectors[index] != nil || len(item.Embedding) == 0 {
			return nil, errBadEmbeddingResponse
		}
		if dimension >= 0 && len(item.Embedding) != dimension {
			return nil, errBadEmbeddingResponse
		}
		dimension = len(item.Embedding)
		vectors[index] = unit(item.Embedding)
	}
	return vectors, nil
}

func unit(vector []float64) []float32 {
	var norm float64
	for _, v := range vector {
		norm += v * v
	}
	norm = math.Sqrt(norm)
	out := make([]float32, len(vector))
	for i, v := range vector {
		if norm > 0 {
			v /= norm
		}
		out[i] = float32(v)
	}
	return out
}
