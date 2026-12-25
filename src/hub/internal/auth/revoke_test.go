package auth

import (
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 吊销一台 owner 设备：正在进行的请求（Alive）中止，它签发而没有用掉的配对码作废，它也不能再签发。
// 别的设备（包括用它签发的配对码早先配对的）与别人签发的配对码不受影响。
func TestRevocation_EndsItsRequestsAndTheCodesItIssued(t *testing.T) {
	f := newFixture(t)
	owner, other := f.pair(RoleOwner), f.pair(RoleSensor)
	pair := func(code string) (Device, error) {
		return f.auth.Pair(ctxBg, code, publicBytes(t, newKey(t)), "d", "macos")
	}
	code := func(issuer string) string {
		t.Helper()
		c, _, err := f.auth.CreatePairingCode(issuer, []string{RoleSensor})
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	earlier, err := pair(code(owner.id))
	if err != nil {
		t.Fatal(err)
	}
	stolen, fromLocal := code(owner.id), code(store.LocalDeviceID)
	ownerAlive := f.auth.Alive(owner.id)
	if ownerAlive.Err() != nil {
		t.Fatal("ended before the revocation")
	}

	// 重复吊销没有副作用。
	for range 2 {
		if err := f.auth.Revoke(ctxBg, owner.id); err != nil {
			t.Fatal(err)
		}
	}
	if ownerAlive.Err() == nil || f.auth.Alive(owner.id).Err() == nil || f.auth.Alive("dev-nobody").Err() == nil {
		t.Fatal("a revoked or unknown device still counts as alive")
	}
	for _, id := range []string{other.id, earlier.ID, store.LocalDeviceID} {
		if f.auth.Alive(id).Err() != nil {
			t.Fatalf("%s was cut off", id)
		}
	}
	_, err = pair(stolen)
	expectIs(t, err, ErrPermissionDenied)
	_, _, err = f.auth.CreatePairingCode(owner.id, []string{RoleOwner})
	expectIs(t, err, ErrPermissionDenied)
	if _, err := pair(fromLocal); err != nil {
		t.Fatalf("a code issued by another device: %v", err)
	}
	// 重新载入后仍然是吊销的。
	restarted := f.newService(nil)
	if restarted.Alive(owner.id).Err() == nil || restarted.Alive(other.id).Err() != nil {
		t.Fatal("the reloaded device table is wrong")
	}
}

// 不存在的设备：报错，什么都不变。
func TestRevocation_OfAnUnknownDeviceFails(t *testing.T) {
	f := newFixture(t)
	if err := f.auth.Revoke(ctxBg, "dev-nobody"); err == nil {
		t.Fatal("revoking an unknown device succeeded")
	}
}
