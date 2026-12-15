//go:build !darwin && !linux

package auth

import "net"

// PeerOf 取得一条连接的对端信息。
//
// 占位：这个平台上还没有实现对端用户的校验（Windows 应当用 named pipe 的 GetNamedPipeClientProcessId 加令牌的用户 SID，
// 或给管道设只允许当前用户的安全描述符）。在实现之前不报告对端用户，本地令牌因此在这些平台上一律被拒绝（fail-closed），
// 同机的 Client 只能走配对与设备密钥登录。
func PeerOf(conn net.Conn) Peer {
	_, unix := conn.(*net.UnixConn)
	return Peer{Unix: unix}
}
