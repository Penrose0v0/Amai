package store

import (
	"context"
	"database/sql"
	_ "embed"
	"errors"
	"fmt"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/domain"
)

//go:embed migrations/0009_device_grants.sql
var deviceGrantsSQL string

// applyDeviceGrants 是第九条迁移：device_grant 表。
func applyDeviceGrants(tx *sql.Tx, _ float64) error {
	for _, st := range splitSchema(deviceGrantsSQL) {
		if _, err := tx.Exec(st.sql); err != nil {
			return fmt.Errorf("device-grants statement %q: %w", firstLine(st.sql), err)
		}
	}
	return nil
}

// DeviceGrant 是设备操控授权表的一行。
type DeviceGrant struct {
	Principal  string
	DeviceID   string
	Capability domain.DeviceCapability
	Mode       domain.DeviceGrantMode
}

// SetDeviceGrant 授予、修改或撤销（mode 为空）一个外部 Agent 在一台设备上的一项能力。
//
// 命令不能设成直接执行：一条命令能做的事没有边界，要么用户看过内容再批准，要么由 Agent 按它自己的权限决定。输入之后会交回截图，所以以查看为前提：
// 没有授权查看时不能授予输入，撤销查看时一并撤销输入。设备不存在或已吊销时 NotFound。
func (s *Store) SetDeviceGrant(
	ctx context.Context, principal domain.Principal, deviceID string, capability domain.DeviceCapability, mode domain.DeviceGrantMode, now time.Time,
) error {
	if !principal.IsExternal() {
		return domain.InvalidGrant("device control is for external agents; " + principal.Identifier() + " does not take a grant")
	}
	if !capability.Valid() {
		return domain.InvalidGrant("unknown device capability")
	}
	switch mode {
	case "", domain.DeviceAsk, domain.DeviceAgent:
	case domain.DeviceAllow:
		if capability == domain.DeviceCommand {
			return domain.InvalidGrant("a command is approved by the user or decided on by the agent, never just allowed")
		}
	default:
		return domain.InvalidGrant("unknown grant mode")
	}
	return s.write(ctx, func(tx *sql.Tx) error {
		if mode == "" {
			also := capability
			if capability == domain.DeviceView {
				also = domain.DeviceInput
			}
			_, err := tx.Exec("DELETE FROM device_grant WHERE principal = ? AND device_id = ? AND capability IN (?, ?)",
				principal.Identifier(), deviceID, string(capability), string(also))
			return err
		}
		var usable bool
		if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM device WHERE id = ? AND revoked_at IS NULL)", deviceID).Scan(&usable); err != nil {
			return err
		}
		if !usable {
			return domain.NotFound("device", deviceID)
		}
		if capability == domain.DeviceInput {
			var sees bool
			if err := tx.QueryRow("SELECT EXISTS(SELECT 1 FROM device_grant WHERE principal = ? AND device_id = ? AND capability = ?)",
				principal.Identifier(), deviceID, string(domain.DeviceView)).Scan(&sees); err != nil {
				return err
			}
			if !sees {
				return domain.InvalidGrant("input needs permission to view the device as well")
			}
		}
		_, err := tx.Exec(
			`INSERT INTO device_grant (principal, device_id, capability, mode, updated_at) VALUES (?, ?, ?, ?, ?)
			 ON CONFLICT(principal, device_id, capability) DO UPDATE SET mode = excluded.mode, updated_at = excluded.updated_at`,
			principal.Identifier(), deviceID, string(capability), string(mode), toUnix(now))
		return err
	})
}

// DeviceGrantMode 返回一项能力现在的授权方式；没有授权时为空。
func (s *Store) DeviceGrantMode(ctx context.Context, principal, deviceID string, capability domain.DeviceCapability) (domain.DeviceGrantMode, error) {
	var mode domain.DeviceGrantMode
	err := s.read(ctx, func(tx *sql.Tx) error {
		err := tx.QueryRow("SELECT mode FROM device_grant WHERE principal = ? AND device_id = ? AND capability = ?",
			principal, deviceID, string(capability)).Scan(&mode)
		if errors.Is(err, sql.ErrNoRows) {
			return nil
		}
		return err
	})
	return mode, err
}

// DeviceGrants 返回设备操控的全部授权，按主体、设备与能力。
func (s *Store) DeviceGrants(ctx context.Context) ([]DeviceGrant, error) {
	var out []DeviceGrant
	err := s.read(ctx, func(tx *sql.Tx) error {
		var err error
		out, err = queryRows(tx, func(rows *sql.Rows) (DeviceGrant, error) {
			var g DeviceGrant
			return g, rows.Scan(&g.Principal, &g.DeviceID, &g.Capability, &g.Mode)
		}, "SELECT principal, device_id, capability, mode FROM device_grant ORDER BY principal, device_id, capability")
		return err
	})
	return out, err
}
