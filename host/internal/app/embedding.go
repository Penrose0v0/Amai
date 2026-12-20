package app

import (
	"github.com/Penrose0v0/Amai/host/internal/llm/openaicompat"
	"github.com/Penrose0v0/Amai/host/internal/retrieval"
	"github.com/Penrose0v0/Amai/host/internal/secrets"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// embedder 是按设置构造的外部向量服务（docs/project-structure-plan.md §5）。没有配置、或服务是远程的而用户还没有确认时为 nil：
// 检索只用关键词。API Key 可以没有（本机的 Ollama、llama.cpp 等不要求）。
func (h *Host) embedder(settings store.HostSettings) retrieval.Embedder {
	if !settings.Embedding.Usable() {
		return nil
	}
	key, _ := secrets.APIKey(h.secrets, secrets.NameEmbedding)
	return retrieval.NewServiceEmbedder(openaicompat.NewEmbeddingClient(openaicompat.EmbeddingConfig{
		APIKey: key, Model: settings.Embedding.Model, BaseURL: settings.Embedding.BaseURL,
	}))
}
