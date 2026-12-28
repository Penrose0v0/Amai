package transport

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"regexp"
	"strconv"
	"time"

	"connectrpc.com/connect"

	"github.com/Penrose0v0/Amai/src/hub/internal/auth"
	"github.com/Penrose0v0/Amai/src/hub/internal/blob"
	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

func slogString(key, value string) slog.Attr    { return slog.String(key, value) }
func slogInt(key string, value int64) slog.Attr { return slog.Int64(key, value) }

// levelFor：调用方造成的失败记在 info（它们是预期中的结果类别），Hub 自己的问题记在 error。
func levelFor(result string) slog.Level {
	switch result {
	case connect.CodeInternal.String(), connect.CodeUnknown.String(), connect.CodeDataLoss.String(), "panic":
		return slog.LevelError
	case connect.CodeUnavailable.String(), connect.CodeResourceExhausted.String():
		return slog.LevelWarn
	default:
		return slog.LevelInfo
	}
}

// httpStatus 是 Connect 错误码对应的 HTTP 状态（普通 HTTP 端点用，与 Connect 协议自己的映射一致）。
func httpStatus(code connect.Code) int {
	switch code {
	case connect.CodeInvalidArgument:
		return http.StatusBadRequest
	case connect.CodeUnauthenticated:
		return http.StatusUnauthorized
	case connect.CodePermissionDenied:
		return http.StatusForbidden
	case connect.CodeNotFound:
		return http.StatusNotFound
	case connect.CodeFailedPrecondition:
		return http.StatusPreconditionFailed
	case connect.CodeResourceExhausted:
		return http.StatusTooManyRequests
	case connect.CodeUnavailable:
		return http.StatusServiceUnavailable
	default:
		return http.StatusInternalServerError
	}
}

// reply 是普通 HTTP 端点的处理结果。
type reply struct {
	status int
	// category：结果类别（进日志与错误响应体）；成功时为空。
	category string
	body     any
	// retryAfter：大于 0 时带 Retry-After 头（秒）。
	retryAfter int
}

func failure(status int, category string) reply { return reply{status: status, category: category} }

// countingBody 统计读了多少字节（日志里的 request_bytes）。
type countingBody struct {
	io.ReadCloser
	n int64
}

func (c *countingBody) Read(p []byte) (int, error) {
	n, err := c.ReadCloser.Read(p)
	c.n += int64(n)
	return n, err
}

// guard 给普通 HTTP 端点套上与 RPC 相同的门槛：panic 恢复、日志、认证、协议版本、并发上限、角色。
func (s *Server) guard(name, role string, handle func(r *http.Request, caller auth.Caller) reply) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		started := time.Now()
		body := &countingBody{ReadCloser: r.Body}
		r.Body = body
		deviceID, result := "", "ok"
		var responseBytes int64
		defer func() {
			if recovered := recover(); recovered != nil {
				result = "panic"
				w.WriteHeader(http.StatusInternalServerError)
			}
			s.logRequest(r.Context(), name, deviceID, result, started, body.n, responseBytes)
		}()
		write := func(out reply) {
			if out.category != "" {
				result = out.category
				if out.body == nil {
					out.body = map[string]string{"error": out.category}
				}
			}
			if out.retryAfter > 0 {
				w.Header().Set("Retry-After", strconv.Itoa(out.retryAfter))
			}
			if out.body == nil || r.Method == http.MethodHead {
				w.WriteHeader(out.status)
				return
			}
			encoded, err := json.Marshal(out.body)
			if err != nil {
				result = "internal"
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(out.status)
			n, _ := w.Write(encoded)
			responseBytes = int64(n)
		}

		ctx, id, release, admitErr := s.admit(r.Context(), r.Header, false, false, s.limits)
		deviceID = id
		if admitErr != nil {
			out := failure(httpStatus(admitErr.Code()), admitErr.Code().String())
			if admitErr.Code() == connect.CodeResourceExhausted {
				out.retryAfter = 1
			}
			write(out)
			return
		}
		defer release()
		caller, _ := auth.CallerFrom(ctx)
		if !caller.Device.HasRole(role) {
			write(failure(http.StatusForbidden, connect.CodePermissionDenied.String()))
			return
		}
		out := handle(r.WithContext(ctx), caller)
		if out.category != "" && revokedDuring(ctx) {
			out = failure(http.StatusUnauthorized, connect.CodeUnauthenticated.String())
		}
		write(out)
	})
}

// MARK: 图像

var sha256Pattern = regexp.MustCompile(`^[0-9a-f]{64}$`)

// putBlob 接收一张图像：PUT /v1/blobs/{sha256}，Content-Type 是图像的媒体类型。
//
// 流式接收，边收边算 SHA-256，超过大小上限即停；与路径里的哈希不符即拒绝，什么都不留下。
// Hub 已经有这张图（在暂存里等着被引用）时不读请求体，直接成功。
func (s *Server) putBlob(r *http.Request, _ auth.Caller) reply {
	sha := r.PathValue("sha256")
	if !sha256Pattern.MatchString(sha) {
		return failure(http.StatusBadRequest, "invalid_sha256")
	}
	contentType := r.Header.Get("Content-Type")
	if _, ok := blob.FormatForContentType(contentType); !ok {
		return failure(http.StatusUnsupportedMediaType, "unsupported_content_type")
	}
	if s.cfg.Blobs.HasStagedImage(sha, contentType) {
		return reply{status: http.StatusOK, body: map[string]any{"sha256": sha, "stored": false}}
	}
	if r.ContentLength > s.cfg.MaxBlobBytes {
		return failure(http.StatusRequestEntityTooLarge, "too_large")
	}
	hasher := sha256.New()
	var buffer bytes.Buffer
	if r.ContentLength > 0 {
		buffer.Grow(int(r.ContentLength))
	}
	// 多读一个字节：正好等于上限的图像可以通过，超过的在这里被发现。
	limited := io.LimitReader(r.Body, s.cfg.MaxBlobBytes+1)
	n, err := io.Copy(io.MultiWriter(hasher, &buffer), limited)
	if err != nil {
		return failure(http.StatusBadRequest, "incomplete_upload")
	}
	if n > s.cfg.MaxBlobBytes {
		return failure(http.StatusRequestEntityTooLarge, "too_large")
	}
	if n == 0 {
		return failure(http.StatusBadRequest, "empty_upload")
	}
	if hex.EncodeToString(hasher.Sum(nil)) != sha {
		return failure(http.StatusBadRequest, "sha256_mismatch")
	}
	staged, err := s.cfg.Blobs.StageImage(r.Context(), sha, contentType, buffer.Bytes())
	if err != nil {
		if errors.Is(err, domain.ErrInvalidWrite) {
			// 不是声明的那种图像、解不开、尺寸超限。
			return failure(http.StatusUnprocessableEntity, "invalid_image")
		}
		if r.Context().Err() != nil {
			return failure(499, "canceled")
		}
		out := failure(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		out.retryAfter = 1
		return out
	}
	return reply{status: http.StatusCreated, body: map[string]any{
		"sha256": staged.SHA256, "stored": true, "bytes": staged.Bytes, "width": staged.Width, "height": staged.Height,
	}}
}

// headBlob：HEAD /v1/blobs/{sha256}。Hub 有这张图（在暂存里）时 200，否则 404。
// 媒体类型用 Accept 或 Content-Type 头给出；没有给时依次试各种支持的类型。
//
// 注意：图像被批次引用之后就不在暂存里了，这里回 404——要不要重传以 Submit 返回的 missing_blobs 为准。
func (s *Server) headBlob(r *http.Request, _ auth.Caller) reply {
	sha := r.PathValue("sha256")
	if !sha256Pattern.MatchString(sha) {
		return failure(http.StatusBadRequest, "invalid_sha256")
	}
	candidates := []string{r.Header.Get("Content-Type"), r.Header.Get("Accept")}
	for _, format := range []blob.Format{blob.HEIC, blob.JPEG, blob.PNG} {
		candidates = append(candidates, format.ContentType())
	}
	for _, contentType := range candidates {
		if contentType != "" && s.cfg.Blobs.HasStagedImage(sha, contentType) {
			return reply{status: http.StatusOK}
		}
	}
	return reply{status: http.StatusNotFound}
}

// MARK: 管理端点（契约里还没有对应的 RPC；给本机命令行与已认证的 owner 用）

// PairingInfo 是配对信息：设备扫码或手输之后据此连接并固定 Hub 的证书。
type PairingInfo struct {
	PairingCode      string   `json:"pairing_code"`
	ExpiresInSeconds int64    `json:"expires_in_seconds"`
	Roles            []string `json:"roles"`
	// Fingerprint：Hub 证书 DER 的 SHA-256（十六进制）；没有开 TLS 监听时为空。
	Fingerprint string   `json:"fingerprint"`
	Addresses   []string `json:"addresses"`
}

type pairingRequest struct {
	Roles []string `json:"roles"`
}

// createPairingCode：POST /v1/admin/pairing-codes。只有 owner 角色的设备（含本机 socket 上的命令行）可以发起。
func (s *Server) createPairingCode(r *http.Request, caller auth.Caller) reply {
	var request pairingRequest
	data, err := io.ReadAll(io.LimitReader(r.Body, 4096))
	if err != nil {
		return failure(http.StatusBadRequest, connect.CodeInvalidArgument.String())
	}
	if len(bytes.TrimSpace(data)) > 0 {
		if err := json.Unmarshal(data, &request); err != nil {
			return failure(http.StatusBadRequest, connect.CodeInvalidArgument.String())
		}
	}
	if len(request.Roles) == 0 {
		request.Roles = []string{auth.RoleSensor, auth.RoleOwner}
	}
	code, expires, err := s.cfg.Auth.CreatePairingCode(caller.Device.ID, request.Roles)
	if err != nil {
		connectErr := authError(err)
		return failure(httpStatus(connectErr.Code()), connectErr.Code().String())
	}
	info := PairingInfo{
		PairingCode:      code,
		ExpiresInSeconds: int64(expires.Sub(s.now()).Seconds()),
		Roles:            request.Roles,
		Addresses:        s.Addresses(),
	}
	if s.cfg.Identity != nil {
		info.Fingerprint = s.cfg.Identity.Fingerprint
	}
	return reply{status: http.StatusOK, body: info}
}

// DeviceRolesInfo 是补角色之后设备的角色。
type DeviceRolesInfo struct {
	DeviceID string   `json:"device_id"`
	Roles    []string `json:"roles"`
}

// grantDeviceRoles：POST /v1/admin/devices/{id}/roles，请求体 {"roles": [...]}，给设备补上角色（与已有的取并集）。
//
// 只接受本地引导令牌（同机、同一用户，即本机设备）：本机 Node 以旧版配对时只申请了 owner，缺少上报需要的 sensor，
// 它用本地令牌把自己的设备补齐，不必重新配对、留下废弃的设备行（docs/host-client-architecture.md §8.7）。
// 本地令牌本来就能申请任意角色的配对码，所以这不扩大它的权限；其他 owner 设备不能用它改别的设备。
func (s *Server) grantDeviceRoles(r *http.Request, caller auth.Caller) reply {
	if !caller.Device.Local {
		return failure(http.StatusForbidden, connect.CodePermissionDenied.String())
	}
	var request pairingRequest
	data, err := io.ReadAll(io.LimitReader(r.Body, 4096))
	if err != nil || json.Unmarshal(data, &request) != nil {
		return failure(http.StatusBadRequest, connect.CodeInvalidArgument.String())
	}
	roles, err := s.cfg.Auth.GrantRoles(r.Context(), r.PathValue("id"), request.Roles)
	if errors.Is(err, auth.ErrUnknownDevice) {
		return failure(http.StatusNotFound, connect.CodeNotFound.String())
	}
	if err != nil {
		connectErr := authError(err)
		return failure(httpStatus(connectErr.Code()), connectErr.Code().String())
	}
	return reply{status: http.StatusOK, body: DeviceRolesInfo{DeviceID: r.PathValue("id"), Roles: roles}}
}

// status：GET /v1/admin/status。不含内容的诊断状态。
func (s *Server) status(r *http.Request, _ auth.Caller) reply {
	if s.cfg.Status == nil {
		return failure(http.StatusNotImplemented, "unavailable")
	}
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
	defer cancel()
	body, err := s.cfg.Status(ctx)
	if err != nil {
		out := failure(http.StatusServiceUnavailable, connect.CodeUnavailable.String())
		out.retryAfter = 1
		return out
	}
	return reply{status: http.StatusOK, body: body}
}

// MARK: 给 Register 挂上的端点用的门槛

// AdminReply 是 Admin 端点的处理结果。Category 不为空表示失败（进日志与错误响应体）；成功时 Body 编码为 JSON。
type AdminReply struct {
	Status   int
	Category string
	Body     any
}

// Admin 给一个管理端点套上与内置管理端点相同的门槛（panic 恢复、日志、认证、协议版本、并发上限、角色），
// 响应是 JSON。日志只有端点名、设备、结果类别、耗时与字节数。
func (s *Server) Admin(name, role string, handle func(r *http.Request, caller auth.Caller) AdminReply) http.Handler {
	return s.guard(name, role, func(r *http.Request, caller auth.Caller) reply {
		out := handle(r, caller)
		return reply{status: out.Status, category: out.Category, body: out.Body}
	})
}

// statusRecorder 记下处理器写出的状态码与字节数（日志用）。
type statusRecorder struct {
	http.ResponseWriter
	status int
	bytes  int64
}

func (w *statusRecorder) WriteHeader(status int) {
	if w.status == 0 {
		w.status = status
	}
	w.ResponseWriter.WriteHeader(status)
}

func (w *statusRecorder) Write(p []byte) (int, error) {
	if w.status == 0 {
		w.status = http.StatusOK
	}
	n, err := w.ResponseWriter.Write(p)
	w.bytes += int64(n)
	return n, err
}

// Flush 让流式响应照常工作。
func (w *statusRecorder) Flush() {
	if flusher, ok := w.ResponseWriter.(http.Flusher); ok {
		flusher.Flush()
	}
}

// Authenticated 给一个普通 HTTP 处理器套上认证、协议版本、并发上限、日志与 panic 恢复，但不检查角色：
// 调用方放进 context（auth.CallerFrom），由处理器按访问主体自己判断（例如查询服务的图像端点）。
func (s *Server) Authenticated(name string, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		started := time.Now()
		body := &countingBody{ReadCloser: r.Body}
		r.Body = body
		recorder := &statusRecorder{ResponseWriter: w}
		deviceID, result := "", "ok"
		defer func() {
			if recovered := recover(); recovered != nil {
				result = "panic"
				if recorder.status == 0 {
					recorder.WriteHeader(http.StatusInternalServerError)
				}
			}
			if result == "ok" && recorder.status >= 400 {
				result = "http_" + strconv.Itoa(recorder.status)
			}
			s.logRequest(r.Context(), name, deviceID, result, started, body.n, recorder.bytes)
		}()
		ctx, id, release, admitErr := s.admit(r.Context(), r.Header, false, false, s.limits)
		deviceID = id
		if admitErr != nil {
			result = admitErr.Code().String()
			if admitErr.Code() == connect.CodeResourceExhausted {
				recorder.Header().Set("Retry-After", "1")
			}
			encoded, _ := json.Marshal(map[string]string{"error": result})
			recorder.Header().Set("Content-Type", "application/json")
			recorder.WriteHeader(httpStatus(admitErr.Code()))
			_, _ = recorder.Write(encoded)
			return
		}
		defer release()
		next.ServeHTTP(recorder, r.WithContext(ctx))
	})
}
