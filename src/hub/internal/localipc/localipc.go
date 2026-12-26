// Package localipc 是同一台机器上的进程到 Hub 的通道：Unix 上是 Unix socket，Windows 上是命名管道。
// 同机信任（本地令牌，internal/auth）建立在它只接受同一个用户的连接上，所以两边都由系统保证这一点：
//
//   - Unix：端点是 socket 文件的路径（<数据目录>/host.sock），权限 0600；对端的用户由内核给出（LOCAL_PEERCRED、SO_PEERCRED）。
//   - Windows：端点是管道名（\\.\pipe\amai-hub-…）。安全描述符只允许当前用户，也拒绝经网络来的连接。管道的名字全机可见，
//     别的用户可以抢先建一个同名的管道，所以客户端连上之后先核对管道的属主，不是自己时什么都不发送（[Dial]）。
//
// 端点写在 <数据目录>/host.json 的 socket 里，客户端从那里得知，不自己推导。
package localipc

import (
	"errors"
	"strings"
)

// ErrInvalidAddress：端点不能用（socket 路径超过系统上限、不是管道名）。
var ErrInvalidAddress = errors.New("localipc: invalid address")

// URL 是端点在 mcp_listen、host.json 的 mcp 与 `amai-hub mcp --url` 里的写法：unix:<路径>、pipe:<管道名>。
func URL(address string) string { return Network + ":" + address }

// ParseURL 取出 [URL] 写法里的端点；其他地址（http、https）返回 false。
func ParseURL(text string) (address string, ok bool) { return strings.CutPrefix(text, Network+":") }
