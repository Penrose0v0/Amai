package localipc

import (
	"context"
	"io"
	"net"
	"os"
	"runtime"
	"strings"
	"testing"
	"time"
)

// shortDir：Unix socket 的路径有长度上限，t.TempDir() 在 macOS 上太深。
func shortDir(t *testing.T) string {
	t.Helper()
	root := "/tmp"
	if runtime.GOOS == "windows" {
		root = ""
	}
	dir, err := os.MkdirTemp(root, "ami-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

// accept 接受一条连接，把收到的第一段原样送回，返回对端信息。
func accept(t *testing.T, ln net.Listener) <-chan [2]string {
	t.Helper()
	peers := make(chan [2]string, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		user, local := PeerUser(conn)
		kind := "remote"
		if local {
			kind = "local"
		}
		buf := make([]byte, 5)
		_, _ = io.ReadFull(conn, buf)
		_, _ = conn.Write(buf)
		peers <- [2]string{kind, user}
	}()
	return peers
}

func echo(t *testing.T, conn net.Conn) {
	t.Helper()
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := conn.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 5)
	if _, err := io.ReadFull(conn, buf); err != nil || string(buf) != "hello" {
		t.Fatalf("echo %q %v", buf, err)
	}
}

// 真实的连接：服务端得到的对端用户就是当前用户；TCP 连接不是本机通道，没有对端用户。
func TestListenAndDial_TheServerKnowsThePeerUser(t *testing.T) {
	address := Default(shortDir(t))
	ln, err := Listen(address)
	if err != nil {
		t.Fatal(err)
	}
	defer Remove(address)
	defer ln.Close()
	if ln.Addr().Network() != Network {
		t.Errorf("network %q, want %q", ln.Addr().Network(), Network)
	}
	peers := accept(t, ln)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	conn, err := Dial(ctx, address)
	if err != nil {
		t.Fatal(err)
	}
	echo(t, conn)
	if got := <-peers; CurrentUser() == "" || got != [2]string{"local", CurrentUser()} {
		t.Errorf("peer %v, want local %q", got, CurrentUser())
	}

	tcp, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer tcp.Close()
	peers = accept(t, tcp)
	client, err := net.Dial("tcp", tcp.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	echo(t, client)
	if got := <-peers; got != [2]string{"remote", ""} {
		t.Errorf("tcp peer %v", got)
	}
}

func TestURL_RoundTripsAndLeavesNetworkAddressesAlone(t *testing.T) {
	address := Default(shortDir(t))
	if got, ok := ParseURL(URL(address)); !ok || got != address {
		t.Errorf("ParseURL(URL(%q)) = %q, %v", address, got, ok)
	}
	for _, other := range []string{"", "off", "127.0.0.1:47800", "https://hub.example:47800/mcp"} {
		if _, ok := ParseURL(other); ok {
			t.Errorf("%q was taken for a local endpoint", other)
		}
	}
}

// 不同的数据目录有不同的端点，MCP 的端点与主端点不同；都能直接用来监听。
func TestDefaults_AreDistinctAndUsable(t *testing.T) {
	first, second := shortDir(t), shortDir(t)
	addresses := []string{
		Default(first), Default(second), DefaultMCP(first, Default(first)), DefaultMCP(second, Default(second)),
	}
	seen := map[string]bool{}
	for _, address := range append(addresses, DefaultMCP(first, "")) {
		if err := Check(address); err != nil {
			t.Error(err)
		}
		seen[strings.ToLower(address)] = true
	}
	if len(seen) < len(addresses) {
		t.Errorf("endpoints collide: %v", addresses)
	}
}
