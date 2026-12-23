package auth

import (
	"bytes"
	"testing"
	"time"
)

// 导出的密钥在重启（重新读出身份）之后不变，不同用途、不同身份各不相同。
func TestHubIdentity_DerivedKeysAreStableAndSeparate(t *testing.T) {
	now := time.Unix(1_792_378_800, 0)
	key := func(dir, label string) []byte {
		t.Helper()
		identity, err := LoadOrCreateIdentity(dir, now)
		if err != nil {
			t.Fatal(err)
		}
		derived, err := identity.DeriveKey(label)
		if err != nil || len(derived) != 32 {
			t.Fatalf("derived %d bytes: %v", len(derived), err)
		}
		return derived
	}
	dir := t.TempDir()
	first := key(dir, "a")
	if !bytes.Equal(first, key(dir, "a")) {
		t.Fatal("the key changed after reloading the identity")
	}
	if bytes.Equal(first, key(dir, "b")) || bytes.Equal(first, key(t.TempDir(), "a")) {
		t.Fatal("keys for different labels or identities are equal")
	}
}
