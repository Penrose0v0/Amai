package query

import (
	"errors"
	"net/http"
	"strconv"

	"github.com/Penrose0v0/Amai/host/internal/domain"
	"github.com/Penrose0v0/Amai/host/internal/store"
)

// ImagePathPrefix 是图像端点的前缀：GET /v1/observations/{id}/image?max_height=<像素>。
const ImagePathPrefix = "/v1/observations/"

// maxImageHeight 是 max_height 的上限。
const maxImageHeight = 4320

// imageHandler 返回一条感知数据的图像，已按请求的主体遮挡与缩放（store.ObservationImage）。
// 对应 MemoryManagementEnvironment.image 与 ObservationBrowserEnvironment.image。
//
// 没有图像、无权读取、图像被拒绝（未授权图像、整体等级不允许、涂不了）、已过期、文件缺失一律 404，响应体不说明原因：
// 被拒绝的主体不会知道这张图在不在（存储层的不变式 31）。认证与 RPC 相同。
type imageHandler struct{ *server }

func (h imageHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	p, ok := h.principals.PrincipalFrom(r.Context())
	if !ok || !p.IsValid() {
		http.Error(w, "not authenticated", http.StatusUnauthorized)
		return
	}
	id := r.PathValue("id")
	if id == "" {
		http.NotFound(w, r)
		return
	}
	options := store.ImageReadOptions{}
	if raw := r.URL.Query().Get("max_height"); raw != "" {
		height, err := strconv.Atoi(raw)
		if err != nil || height <= 0 {
			http.Error(w, "max_height must be a positive integer", http.StatusBadRequest)
			return
		}
		options.MaxHeight = min(height, maxImageHeight)
	}
	image, err := h.store.ObservationImage(r.Context(), p, id, options)
	if err != nil {
		if errors.Is(err, domain.ErrAccessDenied) {
			http.NotFound(w, r)
			return
		}
		h.log.Error("query: image read failed", "error_type", errorType(err))
		http.Error(w, "internal error", http.StatusInternalServerError)
		return
	}
	if image == nil || image.Status != store.ImageAvailable {
		http.NotFound(w, r)
		return
	}
	header := w.Header()
	header.Set("Content-Type", image.ContentType())
	header.Set("Content-Length", strconv.Itoa(len(image.Data)))
	header.Set("X-Amai-Masked-Regions", strconv.Itoa(image.Masked))
	// 遮挡取决于主体与当前的等级：不让中间层缓存。
	header.Set("Cache-Control", "private, no-store")
	header.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(image.Data)
}
