//go:build windows

package memorygen

import (
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

// 读到的是系统不含睡眠的计时，而不是退回的 Go 单调钟（那一个从创建时起算）：从开机算起，不超过开机以来的时间
// （GetTickCount64，含睡眠），两者之差就是睡着的时间；醒着的时候与墙钟走得一样快。
func TestAwakeClock_ReadsTheTimeTheSystemWasAwake(t *testing.T) {
	clock := awakeClock()
	sinceBoot, awake := windows.DurationSinceBoot(), clock()
	const tick = 50 * time.Millisecond // 两个读数各自按时钟中断更新
	if awake < time.Minute || awake > sinceBoot+tick {
		t.Fatalf("awake for %s, booted %s ago", awake, sinceBoot)
	}
	t.Logf("booted %s ago, asleep for %s", sinceBoot.Round(time.Second), (sinceBoot - awake).Round(time.Second))

	start, before := time.Now(), clock()
	time.Sleep(300 * time.Millisecond)
	if drift := time.Since(start) - (clock() - before); drift.Abs() > tick {
		t.Fatalf("the clock drifted by %s in 300 ms", drift)
	}
}
