package auth

import (
	"slices"
	"testing"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 旧版本机 Client 配对时只申请了 owner：补上 sensor 之后，已签发的令牌立即带上新角色，重新载入后仍在；
// 只补不减、不新增设备，吊销的设备不能补。
func TestGrantRoles_AddsMissingRolesWithoutReplacingTheDevice(t *testing.T) {
	f := newFixture(t)
	d := f.pair(RoleOwner)
	token := f.login(d)
	caller, err := f.auth.Authenticate(token, tcpPeer)
	if err != nil || caller.Device.HasRole(RoleSensor) {
		t.Fatalf("before granting: %+v, %v", caller, err)
	}

	roles, err := f.auth.GrantRoles(ctxBg, d.id, []string{RoleSensor})
	if err != nil || !slices.Equal(roles, []string{RoleSensor, RoleOwner}) {
		t.Fatalf("grant: %v, %v", roles, err)
	}
	caller, err = f.auth.Authenticate(token, tcpPeer)
	if err != nil || !caller.Device.HasRole(RoleSensor) || !caller.Device.HasRole(RoleOwner) {
		t.Fatalf("after granting: %+v, %v", caller, err)
	}
	// 重复调用无副作用。
	if roles, err := f.auth.GrantRoles(ctxBg, d.id, []string{RoleSensor, RoleOwner}); err != nil || len(roles) != 2 {
		t.Fatalf("second grant: %v, %v", roles, err)
	}
	// 持久：重新载入设备表之后仍在，设备数不变。
	reloaded := f.newService(nil)
	devices, _ := reloaded.Devices()
	paired := 0
	for _, device := range devices {
		switch device.ID {
		case d.id:
			paired++
			if !device.HasRole(RoleSensor) || !device.HasRole(RoleOwner) {
				t.Fatalf("reloaded roles %v", device.Roles)
			}
		case store.LocalDeviceID:
		default:
			t.Fatalf("unexpected device %s", device.ID)
		}
	}
	if paired != 1 {
		t.Fatalf("paired devices %d", paired)
	}

	_, err = f.auth.GrantRoles(ctxBg, "dev-nobody", []string{RoleSensor})
	expectIs(t, err, ErrUnknownDevice)
	_, err = f.auth.GrantRoles(ctxBg, d.id, []string{"admin"})
	expectIs(t, err, ErrInvalidArgument)
	if err := f.auth.Revoke(ctxBg, d.id); err != nil {
		t.Fatal(err)
	}
	_, err = f.auth.GrantRoles(ctxBg, d.id, []string{RoleSensor})
	expectIs(t, err, ErrUnknownDevice)
}
