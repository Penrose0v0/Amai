package main

import (
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// 换上的时区有 IANA 名，并且此刻的偏移与系统报告的相同。
func TestLocalZone_IsNamedAndMatchesTheSystem(t *testing.T) {
	name := systemTimeZone()
	if name == "" {
		t.Fatal("the system gave no time zone")
	}
	location, err := time.LoadLocation(name)
	if err != nil {
		t.Fatalf("%q is not a time zone Go knows: %v", name, err)
	}
	if time.Local.String() != name {
		t.Errorf("time.Local is %q, want %q", time.Local, name)
	}
	var info windows.Timezoneinformation
	kind, err := windows.GetTimeZoneInformation(&info)
	if err != nil {
		t.Fatal(err)
	}
	bias := info.Bias
	switch kind {
	case 1: // TIME_ZONE_ID_STANDARD
		bias += info.StandardBias
	case 2: // TIME_ZONE_ID_DAYLIGHT
		bias += info.DaylightBias
	}
	if _, offset := time.Now().In(location).Zone(); offset != -int(bias)*60 {
		t.Errorf("%s is at %d seconds, the system says %d", name, offset, -int(bias)*60)
	}
}
