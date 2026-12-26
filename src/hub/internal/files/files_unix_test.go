//go:build unix

package files

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/files/filestest"
)

// 已有的目录保持原来的权限位：里面的文件各自是 0600。
func TestEnsurePrivateDirectory_LeavesAnExistingDirectoryAlone(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "existing")
	if err := os.Mkdir(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	filestest.OpenToEveryone(t, dir)
	if err := EnsurePrivateDirectory(dir); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Stat(dir); err != nil || info.Mode().Perm() != 0o755 {
		t.Errorf("mode = %v, %v", info.Mode(), err)
	}
}
