//go:build windows

package files

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"syscall"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// 等一个打开着的文件多久。界面读运行信息、杀毒软件扫描一个小文件都在几十毫秒之内；
// 真的没有权限时报的是同一个错误，不能等太久。
const (
	inUseLimit   = 2 * time.Second
	inUseMaxWait = 50 * time.Millisecond
)

// whileInUse 重复一个因为文件正打开着而失败的操作，直到成功、出现别的错误或到时限。
func whileInUse(operation func() error, inUse ...syscall.Errno) error {
	deadline := time.Now().Add(inUseLimit)
	wait := time.Millisecond
	for {
		err := operation()
		var code syscall.Errno
		if err == nil || !errors.As(err, &code) || time.Now().Add(wait).After(deadline) {
			return err
		}
		known := false
		for _, candidate := range inUse {
			known = known || code == candidate
		}
		if !known {
			return err
		}
		time.Sleep(wait)
		wait = min(wait*2, inUseMaxWait)
	}
}

func replace(from, to string) error {
	// 目标打开着时报"拒绝访问"，源打开着时报"共享冲突"。
	return whileInUse(func() error { return os.Rename(from, to) }, windows.ERROR_SHARING_VIOLATION, windows.ERROR_ACCESS_DENIED)
}

func remove(path string) error {
	return whileInUse(func() error { return os.Remove(path) }, windows.ERROR_SHARING_VIOLATION)
}

// syncDirectory：FlushFileBuffers 要求句柄有写权限；目录还要用 FILE_FLAG_BACKUP_SEMANTICS 打开。
func syncDirectory(dir string) error {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return &os.PathError{Op: "open", Path: dir, Err: err}
	}
	handle, err := windows.CreateFile(name, windows.GENERIC_WRITE,
		windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE|windows.FILE_SHARE_DELETE, nil,
		windows.OPEN_EXISTING, windows.FILE_FLAG_BACKUP_SEMANTICS, 0)
	if err != nil {
		return &os.PathError{Op: "open", Path: dir, Err: err}
	}
	defer windows.CloseHandle(handle)
	err = windows.FlushFileBuffers(handle)
	// FAT 与 exFAT 不支持同步目录：那里没有更多可做的。
	if err != nil && !errors.Is(err, windows.ERROR_INVALID_FUNCTION) && !errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
		return &os.PathError{Op: "sync", Path: dir, Err: err}
	}
	return nil
}

// privateDescriptor 是只有当前用户、系统与管理员能访问的安全描述符。P：不从上级目录继承；
// OICI：目录里的文件与子目录都继承它。
func privateDescriptor(directory bool) (*windows.SECURITY_DESCRIPTOR, error) {
	user, err := currentUser()
	if err != nil {
		return nil, err
	}
	inherit := ""
	if directory {
		inherit = "OICI"
	}
	grant := "(A;" + inherit + ";FA;;;"
	return windows.SecurityDescriptorFromString("D:P" + grant + user.String() + ")" + grant + "SY)" + grant + "BA)")
}

func currentUser() (*windows.SID, error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return nil, err
	}
	return user.User.Sid, nil
}

func createPrivateDirectory(dir string) error {
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	descriptor, err := privateDescriptor(true)
	if err != nil {
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	attributes := windows.SecurityAttributes{SecurityDescriptor: descriptor}
	attributes.Length = uint32(unsafe.Sizeof(attributes))
	err = windows.CreateDirectory(name, &attributes)
	runtime.KeepAlive(descriptor)
	if err != nil {
		return &os.PathError{Op: "mkdir", Path: dir, Err: err}
	}
	return nil
}

func ensurePrivateDirectory(dir string) error {
	if err := os.MkdirAll(filepath.Dir(filepath.Clean(dir)), 0o700); err != nil {
		return err
	}
	if err := createPrivateDirectory(dir); err != nil {
		if !errors.Is(err, fs.ErrExist) {
			return err
		}
		info, statErr := os.Stat(dir)
		if statErr != nil {
			return statErr
		}
		if !info.IsDir() {
			return &os.PathError{Op: "mkdir", Path: dir, Err: syscall.ENOTDIR}
		}
	}
	return EnsurePrivate(dir)
}

// isPrivate 看 DACL 里有没有给别人的允许条目，包括只供继承的（里面的文件会带上它）。
func isPrivate(path string) (bool, error) {
	descriptor, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		return false, &os.PathError{Op: "read the access control list of", Path: path, Err: err}
	}
	if descriptor == nil {
		return false, nil // 所在的卷没有访问控制。
	}
	list, _, err := descriptor.DACL()
	if errors.Is(err, windows.ERROR_OBJECT_NOT_FOUND) || (err == nil && list == nil) {
		return false, nil // 没有 DACL：任何人都能访问。
	}
	if err != nil {
		return false, &os.PathError{Op: "read the access control list of", Path: path, Err: err}
	}
	user, err := currentUser()
	if err != nil {
		return false, err
	}
	for i := range uint32(list.AceCount) {
		var entry *windows.ACCESS_ALLOWED_ACE
		if err := windows.GetAce(list, i, &entry); err != nil {
			return false, &os.PathError{Op: "read the access control list of", Path: path, Err: err}
		}
		switch entry.Header.AceType {
		case windows.ACCESS_DENIED_ACE_TYPE:
			continue
		case windows.ACCESS_ALLOWED_ACE_TYPE:
		default:
			return false, nil // 带条件的条目：这里不解释，按对别人开放处理。
		}
		who := (*windows.SID)(unsafe.Pointer(&entry.SidStart))
		if !who.Equals(user) && !who.IsWellKnown(windows.WinLocalSystemSid) && !who.IsWellKnown(windows.WinBuiltinAdministratorsSid) &&
			!who.IsWellKnown(windows.WinCreatorOwnerSid) && !who.IsWellKnown(windows.WinCreatorOwnerRightsSid) {
			return false, nil
		}
	}
	runtime.KeepAlive(descriptor)
	return true, nil
}

// restrict 换掉 DACL。系统随后把可继承的条目传给目录里已有的文件与子目录。
func restrict(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	descriptor, err := privateDescriptor(info.IsDir())
	if err != nil {
		return err
	}
	list, _, err := descriptor.DACL()
	if err != nil {
		return err
	}
	err = windows.SetNamedSecurityInfo(path, windows.SE_FILE_OBJECT,
		windows.DACL_SECURITY_INFORMATION|windows.PROTECTED_DACL_SECURITY_INFORMATION, nil, nil, list, nil)
	runtime.KeepAlive(descriptor)
	if err != nil {
		return &os.PathError{Op: "restrict access to", Path: path, Err: err}
	}
	return nil
}
