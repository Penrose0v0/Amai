//go:build !unix

package app

// lockDataDir 占位：这个平台上还没有实现数据目录的进程间排他锁（Windows 应当用 LockFileEx）。
// 在实现之前，同一个数据目录上启动两个 Host 不会被这里拦住。
func lockDataDir(string) (unlock func(), err error) {
	return func() {}, nil
}
