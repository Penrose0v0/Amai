package chatgptplan

import (
	"context"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"time"
)

// Loopback 是只监听 127.0.0.1 的一次性 OAuth 回调服务（SIWC 要求回调地址为 `http://127.0.0.1:<port>/auth/callback`，
// 不能用 localhost；必须在打开浏览器之前开始监听）。收到一次回调后不再接受别的。对应 LoopbackServer。
//
// 它必须跑在浏览器所在的那台机器上：Host 与浏览器同机时由 Session.SignIn 使用；Host 在别的机器时，
// 回调监听在 Client 一侧（Client 可以用自己的实现），这个类型用不上。
//
// 任何本机进程都能向这个端口发请求；防护来自 state 的比对（Session.CompleteSignIn）。
type Loopback struct {
	path     string
	listener net.Listener
	server   *http.Server
	once     sync.Once
	result   chan url.Values
}

// 回调页面的内容：告诉用户可以关掉这个页面了。与 Swift 的 LoopbackServer 相同的文字。
const loopbackPage = "<html><meta charset=utf-8><body style='font-family:-apple-system;padding:40px'><h2>已完成授权</h2><p>可以关闭此页面，回到 Amai。</p></body></html>"

// ListenLoopback 开始监听。首选端口被占用时改用系统分配的端口（只有端口允许变化）。
func ListenLoopback(preferredPort int, path string) (*Loopback, error) {
	listener, err := net.Listen("tcp4", net.JoinHostPort("127.0.0.1", strconv.Itoa(preferredPort)))
	if err != nil {
		if listener, err = net.Listen("tcp4", "127.0.0.1:0"); err != nil {
			return nil, err
		}
	}
	l := &Loopback{path: path, listener: listener, result: make(chan url.Values, 1)}
	l.server = &http.Server{Handler: http.HandlerFunc(l.handle), ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = l.server.Serve(listener) }()
	return l, nil
}

func (l *Loopback) handle(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.Header().Set("Connection", "close")
	if r.URL.Path != l.path {
		w.WriteHeader(http.StatusNotFound)
		_, _ = io.WriteString(w, "<html><body>Not found</body></html>")
		return
	}
	_, _ = io.WriteString(w, loopbackPage)
	// 只有第一次回调算数。
	l.once.Do(func() { l.result <- r.URL.Query() })
}

// Port 返回实际监听的端口。
func (l *Loopback) Port() int { return l.listener.Addr().(*net.TCPAddr).Port }

// RedirectURI 是要交给授权服务的回调地址。
func (l *Loopback) RedirectURI() string {
	return "http://127.0.0.1:" + strconv.Itoa(l.Port()) + l.path
}

// Wait 等待浏览器回调，返回查询参数。超时给出 sign_in_required；ctx 取消时给出 ctx 的错误。
func (l *Loopback) Wait(ctx context.Context, timeout time.Duration) (url.Values, error) {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case query := <-l.result:
		return query, nil
	case <-timer.C:
		return nil, signInRequired("timed out waiting for the browser")
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Close 停止监听。可以多次调用。
func (l *Loopback) Close() {
	// 稍等正在写出的回调页面，然后收回连接。
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if l.server.Shutdown(ctx) != nil {
		_ = l.server.Close()
	}
}
