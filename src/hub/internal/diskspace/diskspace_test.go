package diskspace

import (
	"math"
	"path/filepath"
	"testing"
)

func TestFree(t *testing.T) {
	dir := t.TempDir()
	if free, err := Free(dir); err != nil || free <= 0 || free == math.MaxInt64 {
		t.Errorf("Free(%q) = %d, %v", dir, free, err)
	}
	if _, err := Free(filepath.Join(dir, "missing")); err == nil {
		t.Error("a directory that does not exist should be an error, not plenty of space")
	}
}
