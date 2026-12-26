package localipc

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"strings"
	"sync"

	"github.com/Microsoft/go-winio"
	"golang.org/x/sys/windows"
)

// Network 是监听的 net.Addr.Network()，也是 [URL] 的前缀。
const Network = "pipe"

const pipePrefix = `\\.\pipe\`

// Default 是数据目录对应的缺省端点。名字由数据目录的路径算出（不分大小写）：不同的数据目录上的 Hub 可以同时运行。
func Default(dataDir string) string {
	sum := sha256.Sum256([]byte(strings.ToLower(filepath.Clean(dataDir))))
	return pipePrefix + "amai-hub-" + hex.EncodeToString(sum[:8])
}

// DefaultMCP 是对外 MCP 缺省的端点：在 address 的名字后面加后缀；没有 address 时用数据目录对应的那一个。
func DefaultMCP(dataDir, address string) string {
	if address == "" {
		address = Default(dataDir)
	}
	return address + "-mcp"
}

// Resolve 检查配置里写的端点。管道名没有相对写法，原样返回。
func Resolve(address string) (string, error) { return address, Check(address) }

// Check 检查端点能不能用：\\.\pipe\<名字>，名字里没有反斜杠，总长不超过 256。
func Check(address string) error {
	if len(address) <= len(pipePrefix) || !strings.EqualFold(address[:len(pipePrefix)], pipePrefix) ||
		strings.Contains(address[len(pipePrefix):], `\`) || len(address) > 256 {
		return fmt.Errorf(`%w: %q is not a pipe name (\\.\pipe\<name>, at most 256 characters)`, ErrInvalidAddress, address)
	}
	return nil
}

// Listen 创建只有当前用户可以连接的管道。同名的管道已经存在时失败，不抢占。
func Listen(address string) (net.Listener, error) {
	if err := Check(address); err != nil {
		return nil, err
	}
	user := CurrentUser()
	if user == "" {
		return nil, errors.New("localipc: cannot determine the current user")
	}
	ln, err := winio.ListenPipe(address, &winio.PipeConfig{
		// 属主写明是当前用户：以管理员身份运行的进程创建的对象缺省属于 Administrators 组，客户端就认不出是自己。
		// 访问控制表不继承，只有当前用户一项。
		SecurityDescriptor: "O:" + user + "D:P(A;;GA;;;" + user + ")",
		// 没有缓冲时，每次写都要等对方来读。
		InputBufferSize: pipeBufferBytes, OutputBufferSize: pipeBufferBytes,
	})
	if errors.Is(err, windows.ERROR_ACCESS_DENIED) || errors.Is(err, windows.ERROR_ALREADY_EXISTS) || errors.Is(err, windows.ERROR_PIPE_BUSY) {
		return nil, fmt.Errorf("localipc: another process is already listening on %s", address)
	}
	if err != nil {
		return nil, fmt.Errorf("localipc: listen on %s: %w", address, err)
	}
	return ln, nil
}

const pipeBufferBytes = 64 << 10

// ErrNotOwned：管道不是当前用户建的。可能是别的用户抢先占用了这个名字，不能把令牌交给它。
var ErrNotOwned = errors.New("localipc: the pipe belongs to another user")

// Dial 连接一个端点，并确认它是当前用户创建的；管道的实例都被占用时等到有空的为止（或 ctx 结束）。
// 对方得不到连接者的身份（匿名的模拟级别），不能冒用它。
func Dial(ctx context.Context, address string) (net.Conn, error) {
	conn, err := winio.DialPipeContext(ctx, address)
	if err != nil {
		return nil, err
	}
	if err := checkOwner(conn); err != nil {
		_ = conn.Close()
		return nil, err
	}
	return conn, nil
}

func checkOwner(conn net.Conn) error {
	file, ok := conn.(interface{ Fd() uintptr })
	if !ok {
		return errors.New("localipc: the pipe has no handle")
	}
	descriptor, err := windows.GetSecurityInfo(windows.Handle(file.Fd()), windows.SE_KERNEL_OBJECT, windows.OWNER_SECURITY_INFORMATION)
	if err != nil {
		return fmt.Errorf("localipc: read the owner of the pipe: %w", err)
	}
	owner, _, err := descriptor.Owner()
	if err != nil {
		return fmt.Errorf("localipc: read the owner of the pipe: %w", err)
	}
	if user := CurrentUser(); user == "" || owner == nil || owner.String() != user {
		return ErrNotOwned
	}
	return nil
}

// PrepareDirectory：管道不在文件系统里，没有要建的目录。
func PrepareDirectory(string) error { return nil }

// Remove：管道随最后一个句柄关闭而消失，没有留下的文件。
func Remove(string) {}

// CurrentUser 是本进程的用户（SID），写法与 [PeerUser] 相同；取不到时为空。
func CurrentUser() string { return currentUser() }

var currentUser = sync.OnceValue(func() string {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return ""
	}
	return user.User.Sid.String()
})

// PeerUser 是 [Listen] 接受的连接的对端用户。不是本机通道的连接（TCP）时 local 为 false。
//
// 管道的访问控制表里只有当前用户一项，打开它时内核已经核对过对方的令牌：能连上的就是同一个用户的进程，不需要再查询对方的进程
// （按进程号去查反而不可靠：对方可能已经退出，号码也会被别的进程用上）。
func PeerUser(conn net.Conn) (user string, local bool) {
	if conn.LocalAddr().Network() != Network {
		return "", false
	}
	return CurrentUser(), true
}
