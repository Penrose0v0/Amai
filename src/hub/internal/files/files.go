// Package files 收在一处各平台对"替换、删除、落盘、只给自己看"的差别。
//
// POSIX 上它们都是一个系统调用。Windows 上有三点不同，不该由每个写文件的地方各自处理：
//   - 别的进程打开着的文件不能被替换或删除（除非它打开时允许），哪怕只开了几毫秒——界面在读运行信息、
//     杀毒软件在扫描刚写完的文件都会碰上；
//   - 同步一个目录要用能写的句柄，os.Open 打开的不行；
//   - 没有权限位。访问控制是 ACL，新建的文件从所在的目录继承，所以"只给自己看"要落实在目录上。
package files

import (
	"errors"
	"os"
)

// ErrNotPrivate：路径能被这台机器上的其他用户访问，而且收紧不了（例如所在的卷没有访问控制）。
var ErrNotPrivate = errors.New("other users of this computer can access it and its access cannot be restricted")

// Replace 把 from 改名成 to；to 已经存在时替换它。读的一方要么看到原来的内容，要么看到新的。
// 有别的进程正好打开着其中一个文件时等它一小会儿（Windows）。
func Replace(from, to string) error { return replace(from, to) }

// Remove 删除一个文件或空目录；不存在时返回 fs.ErrNotExist，与 os.Remove 相同。
// 有别的进程正好打开着它时等一小会儿（Windows）。
func Remove(path string) error { return remove(path) }

// SyncDirectory 让目录里的新建、改名与删除落盘。
func SyncDirectory(dir string) error { return syncDirectory(dir) }

// CreatePrivateDirectory 新建一个只有当前用户能访问的目录；已经存在时返回 fs.ErrExist，与 os.Mkdir 相同。
// 上级目录必须存在。所在的卷没有访问控制时照常建立。
func CreatePrivateDirectory(dir string) error { return createPrivateDirectory(dir) }

// EnsurePrivateDirectory 确保 dir 存在，并且放进去的文件只有当前用户能访问；缺少的上级一并建立。
// 只用于完全属于 Hub 的目录。
//
// 目录已经存在而且对别人开放时，两类平台的处理不同：POSIX 上 Hub 建的每个文件自己就是 0600，目录保持原样；
// Windows 上文件的访问控制继承自目录，所以收紧目录（连同里面已有的文件），收紧不了时返回 ErrNotPrivate。
func EnsurePrivateDirectory(dir string) error { return ensurePrivateDirectory(dir) }

// IsPrivate 报告一个文件或目录是不是只有当前用户能访问。系统账户与管理员不算"别人"：
// 他们能越过访问控制，在任何平台上都读得到。
func IsPrivate(path string) (bool, error) { return isPrivate(path) }

// EnsurePrivate 确保一个已有的文件或目录只有当前用户能访问：对别人开放时收紧它，收紧不了时返回错误。
func EnsurePrivate(path string) error {
	switch private, err := isPrivate(path); {
	case err != nil:
		return err
	case private:
		return nil
	}
	if err := restrict(path); err != nil {
		return err
	}
	// 没有访问控制的卷可能接受这个设置而不生效：以结果为准。
	private, err := isPrivate(path)
	if err == nil && !private {
		err = &os.PathError{Op: "restrict", Path: path, Err: ErrNotPrivate}
	}
	return err
}
