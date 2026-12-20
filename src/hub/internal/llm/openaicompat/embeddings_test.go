package openaicompat

import (
	"context"
	"math"
	"reflect"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/llm"
	"github.com/Penrose0v0/Amai/src/hub/internal/llm/internal/clienttest"
)

func TestEmbed_SendsTheBatchAndReturnsUnitVectorsInInputOrder(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: `{"object":"list","data":[` +
		`{"object":"embedding","index":1,"embedding":[0,3,4]},{"object":"embedding","index":0,"embedding":[2,0,0]}]}`})
	client := NewEmbeddingClient(EmbeddingConfig{APIKey: "sk-e", Model: "text-embed", BaseURL: server.URL + "/v1/"})
	vectors, err := client.Embed(context.Background(), []string{"甲", "乙"})
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(vectors, [][]float32{{1, 0, 0}, {0, 0.6, 0.8}}) {
		t.Fatalf("vectors = %v", vectors)
	}
	sent := server.Requests()[0]
	if sent.Path != "/v1/embeddings" || sent.Header.Get("authorization") != "Bearer sk-e" ||
		!reflect.DeepEqual(sent.JSON(t), map[string]any{"model": "text-embed", "input": []any{"甲", "乙"}, "encoding_format": "float"}) {
		t.Fatalf("%s %v %v", sent.Path, sent.Header, sent.JSON(t))
	}
}

func TestEmbed_WithoutIndexesTheOrderOfAppearanceCounts(t *testing.T) {
	server := clienttest.NewServer(t, clienttest.Response{Body: `{"data":[{"embedding":[1,0]},{"embedding":[0,2]}]}`})
	vectors, err := NewEmbeddingClient(EmbeddingConfig{Model: "m", BaseURL: server.URL}).Embed(context.Background(), []string{"a", "b"})
	if err != nil || !reflect.DeepEqual(vectors, [][]float32{{1, 0}, {0, 1}}) {
		t.Fatalf("%v %v", vectors, err)
	}
	// 外部模型服务不强制要求 Key：没有 Key 时不带 authorization。
	if got := server.Requests()[0].Header.Get("authorization"); got != "" {
		t.Fatalf("authorization = %q", got)
	}
}

func TestEmbed_RejectsMalformedResponsesAndMapsHTTPErrors(t *testing.T) {
	for name, body := range map[string]string{
		"wrong count":      `{"data":[{"index":0,"embedding":[1]}]}`,
		"mixed dimensions": `{"data":[{"index":0,"embedding":[1,0]},{"index":1,"embedding":[1]}]}`,
		"duplicate index":  `{"data":[{"index":1,"embedding":[1]},{"index":1,"embedding":[1]}]}`,
		"empty vector":     `{"data":[{"index":0,"embedding":[]},{"index":1,"embedding":[1]}]}`,
		"not json":         `nope`,
	} {
		server := clienttest.NewServer(t, clienttest.Response{Body: body})
		if _, err := NewEmbeddingClient(EmbeddingConfig{Model: "m", BaseURL: server.URL}).Embed(context.Background(), []string{"a", "b"}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	server := clienttest.NewServer(t, clienttest.Response{Status: 401, Body: `{"error":{"message":"bad key"}}`})
	_, err := NewEmbeddingClient(EmbeddingConfig{APIKey: "k", Model: "m", BaseURL: server.URL}).Embed(context.Background(), []string{"a"})
	if callError(t, err).Kind != llm.KindUnauthorized {
		t.Fatalf("%v", err)
	}
}

func TestEmbed_MissingKeyOrModelFailsBeforeAnyRequest(t *testing.T) {
	_, err := NewEmbeddingClient(EmbeddingConfig{Model: "m"}).Embed(context.Background(), []string{"a"})
	if callError(t, err).Kind != llm.KindMissingAPIKey {
		t.Errorf("%v", err)
	}
	server := clienttest.NewServer(t)
	_, err = NewEmbeddingClient(EmbeddingConfig{BaseURL: server.URL}).Embed(context.Background(), []string{"a"})
	if callError(t, err).Kind != llm.KindMissingModel || len(server.Requests()) != 0 {
		t.Errorf("%v", err)
	}
	if vectors, err := NewEmbeddingClient(EmbeddingConfig{}).Embed(context.Background(), nil); vectors != nil || err != nil {
		t.Errorf("empty input: %v %v", vectors, err)
	}
	if v := unit([]float64{0, 0}); math.IsNaN(float64(v[0])) {
		t.Error("a zero vector became NaN")
	}
}
