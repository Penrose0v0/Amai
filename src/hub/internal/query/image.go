package query

import (
	"errors"
	"net/http"
	"strconv"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// ImagePathPrefix 是图像端点的前缀：GET /v1/observations/{id}/image?max_height=<像素>。
const ImagePathPrefix = "/v1/observations/"

// ImageUnavailableHeader 与 ImageDeniedHeader 只在 owner 的 404 响应里出现：没有图像的原因（none、withheld、expired、
// fileMissing、unreadable）与拒绝的原因，取值与 Swift 的 ImageUnavailable / ImageDenial 相同。
const (
	ImageUnavailableHeader = "X-Amai-Image-Unavailable"
	ImageDeniedHeader      = "X-Amai-Image-Denied"
)

// maxImageHeight 是 max_height 的上限。
const maxImageHeight = 4320

// imageHandler 返回一条感知数据的图像，已按请求的主体遮挡与缩放（store.ObservationImage）。
// 对应 MemoryManagementEnvironment.image 与 ObservationBrowserEnvironment.image。
//
// 没有图像、无权读取、图像被拒绝（未授权图像、整体等级不允许、涂不了）、已过期、文件缺失一律 404，响应体不说明原因：
// 被拒绝的主体不会知道这张图在不在（存储层的不变式 31）。用户本人的 404 另外带原因（ImageUnavailableHeader）。认证与 RPC 相同。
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
		// 用户本人另外得到原因（界面据此区分"没能完成脱敏、没有保存""已过期""文件损坏"）。用户本人能读到全部，
		// 说明原因不泄露任何东西；其他主体只看到不可区分的 404（不变式 31）。
		if p.IsOwner() && image != nil {
			switch image.Status {
			case store.ImageUnavailable:
				w.Header().Set(ImageUnavailableHeader, string(image.Unavailable))
			case store.ImageDenied:
				w.Header().Set(ImageDeniedHeader, string(image.Denial))
			}
		}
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
