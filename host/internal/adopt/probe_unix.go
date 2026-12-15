//go:build unix

package adopt

import (
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// 有没有其他进程打开着这个数据库（Swift 应用、进程内模式的 amai-mcp、另一个工具）：按 SQLite 自己的锁来判断，
// 不靠进程名。SQLite 在 unix 上用 POSIX 记录锁（fcntl）：
//
//   - WAL 模式下每个打开着数据库的连接都在 -shm 文件的"死人开关"字节（偏移 128，UNIX_SHM_DMS）上持有共享锁，
//     直到关闭。能在这个字节上拿到写锁，就说明没有任何其他进程打开着它；
//   - 回滚日志模式下读者只在读事务期间在数据库文件的 SHARED 区（0x40000002 起 510 字节）上持有共享锁，
//     这里顺带检查（拿不到写锁说明有人正在读写）。
//
// 只是试探：立即放开，不改动任何文件。fcntl 锁属于进程：本进程关闭任何指向同一文件的描述符都会放开本进程的锁，
// 所以要在本进程打开数据库之前调用。

const (
	shmDeadManSwitch = 128
	sharedFirst      = 0x40000002
	sharedSize       = 510
)

// errInUse：另一个进程打开着数据库。
var errInUse = errors.New("adopt: another process has the database open")

func probeExclusive(file string) error {
	if err := probeRange(file+"-shm", shmDeadManSwitch, 1); err != nil {
		return err
	}
	return probeRange(file, sharedFirst, sharedSize)
}

func probeRange(path string, start, length int64) error {
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	defer f.Close()
	lock := unix.Flock_t{Type: unix.F_WRLCK, Whence: 0, Start: start, Len: length}
	if err := unix.FcntlFlock(f.Fd(), unix.F_SETLK, &lock); err != nil {
		if errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EACCES) {
			return errInUse
		}
		return err
	}
	lock.Type = unix.F_UNLCK
	_ = unix.FcntlFlock(f.Fd(), unix.F_SETLK, &lock)
	return nil
}

// freeBytes 是 path 所在文件系统上当前用户可用的字节数。
func freeBytes(path string) (int64, error) {
	var st unix.Statfs_t
	if err := unix.Statfs(path, &st); err != nil {
		return 0, err
	}
	return int64(st.Bavail) * int64(st.Bsize), nil
}
