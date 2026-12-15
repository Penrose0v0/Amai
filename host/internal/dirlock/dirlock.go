// Package dirlock 是数据目录的进程间排他锁：serve、接管、回滚、离线备份与恢复共用同一把锁（<数据目录>/host.lock）。
package dirlock

import "errors"

// FileName 是锁文件在数据目录里的名字。
const FileName = "host.lock"

// ErrHeld：另一个进程正持有这把锁（Host 正在运行，或者正在接管、回滚）。
var ErrHeld = errors.New("dirlock: another process holds the data directory lock")
