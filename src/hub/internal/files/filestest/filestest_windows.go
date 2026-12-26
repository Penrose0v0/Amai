//go:build windows

package filestest

import (
	"testing"

	"golang.org/x/sys/windows"
)

func openToEveryone(t testing.TB, path string) {
	t.Helper()
	// WD：Everyone。OICI：目录里的文件与子目录也继承它。
	descriptor, err := windows.SecurityDescriptorFromString("D:(A;OICI;FA;;;WD)")
	if err != nil {
		t.Fatal(err)
	}
	list, _, err := descriptor.DACL()
	if err != nil {
		t.Fatal(err)
	}
	if err := windows.SetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION, nil, nil, list, nil); err != nil {
		t.Fatal(err)
	}
}
