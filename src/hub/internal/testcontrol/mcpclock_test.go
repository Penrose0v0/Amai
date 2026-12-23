//go:build amai_testcontrol

package testcontrol

import (
	"testing"
	"time"
)

func TestMCPClockFromEnv(t *testing.T) {
	env := func(value string) func(string) string {
		return func(key string) string {
			if key == EnvMCPNow {
				return value
			}
			return ""
		}
	}

	clock, err := mcpClockFromEnv(env(""))
	if err != nil || clock != nil {
		t.Fatalf("unset: want no clock and no error, got %v, %v", clock != nil, err)
	}

	clock, err = mcpClockFromEnv(env("2026-11-20T22:00:00+09:00"))
	if err != nil || clock == nil {
		t.Fatalf("valid time: %v", err)
	}
	want := time.Date(2026, 11, 20, 13, 0, 0, 0, time.UTC)
	if got := clock(); !got.Equal(want) {
		t.Fatalf("clock = %v, want %v", got, want)
	}
	// 固定的时刻：不随真实时间走。
	if got := clock(); !got.Equal(want) {
		t.Fatalf("second read = %v, want %v", got, want)
	}

	if _, err := mcpClockFromEnv(env("2026-11-20 22:00")); err == nil {
		t.Fatal("a time without zone must be rejected")
	}
}
