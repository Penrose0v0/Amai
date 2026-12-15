package app

import (
	"net"
	"net/http"
	"sync"
	"time"
)

// 按需启动的 Host（`amai-host serve --exit-when-idle <时长>`，由 `amai-host mcp --start-host` 在 App 没有运行时起来）：
// 本机 socket 与对外 MCP 的 socket 上一个连接都没有、并且这样持续了给定的时长之后，Host 自行退出。
//
// 以"打开着的连接"计：MCP 转发进程（每个外部客户端一个）的 keep-alive 连接开着，Host 就一直在；最后一个转发进程退出
// （或它的空闲连接被 Host 关掉）之后开始计时。之后再来的请求由转发进程重新把 Host 起来。

type idleTracker struct {
	mu      sync.Mutex
	open    int
	since   time.Time
	now     func() time.Time
	after   time.Duration
	expired chan struct{}
	fired   bool
	stop    chan struct{}
}

func newIdleTracker(after time.Duration, now func() time.Time) *idleTracker {
	t := &idleTracker{after: after, now: now, since: now(), expired: make(chan struct{}), stop: make(chan struct{})}
	go t.watch()
	return t
}

func (t *idleTracker) watch() {
	interval := t.after / 4
	if interval > 5*time.Second {
		interval = 5 * time.Second
	}
	if interval < 50*time.Millisecond {
		interval = 50 * time.Millisecond
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-t.stop:
			return
		case <-ticker.C:
			t.mu.Lock()
			if !t.fired && t.open == 0 && t.now().Sub(t.since) >= t.after {
				t.fired = true
				close(t.expired)
			}
			t.mu.Unlock()
		}
	}
}

func (t *idleTracker) opened() {
	t.mu.Lock()
	t.open++
	t.mu.Unlock()
}

func (t *idleTracker) closed() {
	t.mu.Lock()
	t.open--
	if t.open == 0 {
		t.since = t.now()
	}
	t.mu.Unlock()
}

func (t *idleTracker) close() {
	select {
	case <-t.stop:
	default:
		close(t.stop)
	}
}

// connState 是 http.Server.ConnState 的钩子：新连接计入，关闭（或被接管）时移出。不包装连接本身——
// 传输层要从 *net.UnixConn 取对端凭据。
func (t *idleTracker) connState(_ net.Conn, state http.ConnState) {
	switch state {
	case http.StateNew:
		t.opened()
	case http.StateClosed, http.StateHijacked:
		t.closed()
	}
}

// IdleExpired 在按需启动的 Host 空闲到期时关闭；没有设置 ExitWhenIdle 时永远不关闭。
func (h *Host) IdleExpired() <-chan struct{} {
	if h.idle == nil {
		return nil
	}
	return h.idle.expired
}
