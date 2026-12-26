package query

import (
	"errors"
	"mime"
	"net/http"
	"strconv"
	"strings"

	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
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
// 存储的格式是设备上传时的（通常是 HEIC），缺省原样返回；读取方显示不了时用 Accept 说明（`Accept: image/jpeg`），由这里转成 JPEG。
// 转码每次现做，不留缓存：遮挡取决于主体与当前的等级，而解码的并发与时限由 blob.Codec 约束，与缩小的开销相同。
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
	options := store.ImageReadOptions{Accepts: acceptedFormats(r.Header.Values("Accept"))}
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

// acceptedFormats 是 Accept 头里读取方能显示的存储格式。没有这个头，或者连 JPEG 都不接受时为 nil：
// 那样没有可转的格式，照常返回存储的字节。
func acceptedFormats(header []string) []blob.Format {
	if len(header) == 0 || !accepts(header, blob.JPEG.ContentType()) {
		return nil
	}
	var formats []blob.Format
	for _, format := range []blob.Format{blob.JPEG, blob.PNG, blob.HEIC} {
		if accepts(header, format.ContentType()) {
			formats = append(formats, format)
		}
	}
	return formats
}

// accepts 报告 Accept 头（可以有多行）接不接受一种媒体类型：以匹配得最具体的一项为准，它的 q 为 0 表示不接受（RFC 9110 §12.5.1）。
func accepts(header []string, mediaType string) bool {
	family, _, _ := strings.Cut(mediaType, "/")
	accepted, best := false, 0
	for _, item := range strings.Split(strings.Join(header, ","), ",") {
		name, params, err := mime.ParseMediaType(item)
		if err != nil {
			continue
		}
		specificity := 0
		switch name {
		case mediaType:
			specificity = 3
		case family + "/*":
			specificity = 2
		case "*/*":
			specificity = 1
		}
		if specificity > best {
			quality, err := strconv.ParseFloat(params["q"], 64)
			accepted, best = err != nil || quality > 0, specificity
		}
	}
	return accepted
}
