//go:build unix

package filestest

import (
	"os"
	"testing"
)

func openToEveryone(t testing.TB, path string) {
	t.Helper()
	info, err := os.Stat(path)
	if err == nil {
		err = os.Chmod(path, info.Mode().Perm()|0o055)
	}
	if err != nil {
		t.Fatal(err)
	}
}
