//go:build unix && !darwin && !linux

package localipc

// 这些系统上还没有取对端用户：本地令牌因此一律被拒绝（fail-closed）。
func peerUID(int) (uint32, bool) { return 0, false }
