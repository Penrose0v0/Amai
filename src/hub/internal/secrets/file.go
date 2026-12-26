package secrets

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"sync"

	"github.com/Penrose0v0/Amai/src/hub/internal/files"
)

// File 把每个条目存成目录里的一个文件，权限 0600（目录 0700）。用于没有凭据存储的环境。
// 内容不加密：保护只来自文件权限，所以读取时也检查权限，别人能读的文件不用。
type File struct {
	dir string
	mu  sync.Mutex
}

// NewFile 创建文件存储。目录在第一次写入时创建。
func NewFile(dir string) *File { return &File{dir: dir} }

// ErrInsecurePermissions：条目文件（或它所在的目录）对所有者之外的用户开放了权限。
var ErrInsecurePermissions = errors.New("secrets: file is accessible to other users")

func (f *File) path(name string) (string, error) {
	if !validName(name) {
		return "", ErrInvalidName
	}
	return filepath.Join(f.dir, name), nil
}

func (f *File) Get(name string) ([]byte, error) {
	path, err := f.path(name)
	if err != nil {
		return nil, err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	// Lstat：不跟随符号链接，条目必须是普通文件。
	info, err := os.Lstat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, ErrInsecurePermissions
	}
	if private, err := files.IsPrivate(path); err != nil {
		return nil, err
	} else if !private {
		return nil, ErrInsecurePermissions
	}
	return os.ReadFile(path)
}

func (f *File) Set(name string, data []byte) error {
	path, err := f.path(name)
	if err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := files.EnsurePrivateDirectory(f.dir); err != nil {
		return err
	}
	// 目录可能早就存在、权限更宽：收紧到只有所有者。
	if err := files.EnsurePrivate(f.dir); err != nil {
		return err
	}
	// 先写临时文件再改名：不会留下写了一半的条目。CreateTemp 创建的文件就是 0600。
	temp, err := os.CreateTemp(f.dir, ".tmp-*")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	if _, err := temp.Write(data); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Sync(); err != nil {
		temp.Close()
		return err
	}
	if err := temp.Close(); err != nil {
		return err
	}
	return files.Replace(temp.Name(), path)
}

func (f *File) Delete(name string) error {
	path, err := f.path(name)
	if err != nil {
		return err
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if err := files.Remove(path); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}
