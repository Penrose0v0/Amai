package app

import (
	"errors"
	"net"
	"path/filepath"
	"testing"
	"time"
)

// 按需启动的 Host：没有连接、持续给定的时长之后 IdleExpired 关闭；有打开着的连接（MCP 转发进程的 keep-alive）时不关闭。
// 运行信息里记为 on_demand；同一个数据目录上第二个 Host 拿不到锁。
func TestIdle_OnDemandHostExpiresOnlyWithoutConnections(t *testing.T) {
	th := startHost(t, func(c *Config) {
		c.ExitWhenIdle = time.Second
		c.TCPAddr = ""
	})
	// 先连上（计时从启动开始：别的检查在 -race 下可能就要用掉一个空闲时长）。
	conn, err := net.Dial("unix", th.host.Transport.SocketPath())
	if err != nil {
		t.Fatal(err)
	}
	info, err := ReadRuntimeInfo(th.dir)
	if err != nil || !info.OnDemand {
		t.Fatalf("runtime info %+v %v", info, err)
	}
	if _, err := Start(ctxBg, quietConfig(th.dir, filepath.Join(filepath.Dir(th.host.Transport.SocketPath()), "other.sock"))); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatalf("a second host on the same data directory: %v", err)
	}

	// 一个连接开着（发过一次请求，keep-alive）：过了空闲时长也不退出。
	if _, err := conn.Write([]byte("GET /v1/nothing HTTP/1.1\r\nHost: amai-host\r\n\r\n")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-th.host.IdleExpired():
		t.Fatal("expired while a connection was open")
	case <-time.After(2500 * time.Millisecond):
	}
	_ = conn.Close()
	select {
	case <-th.host.IdleExpired():
	case <-time.After(5 * time.Second):
		t.Fatal("did not expire after the last connection closed")
	}
}

func TestIdle_RegularHostNeverExpires(t *testing.T) {
	th := startHost(t, func(c *Config) { c.TCPAddr = "" })
	if th.host.IdleExpired() != nil {
		t.Fatal("a regular host has an idle deadline")
	}
	if info, _ := ReadRuntimeInfo(th.dir); info.OnDemand {
		t.Fatal("a regular host is marked on-demand")
	}
}
