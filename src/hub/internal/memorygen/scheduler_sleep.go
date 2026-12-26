package memorygen

import (
	"sync"
	"time"
)

// 系统睡眠的检测。调度器只需要一个"系统累计睡了多久"的读数，并且只比较两次读数的差：上一次查看之后、
// 或一次运行期间，系统睡过没有（MemoryGenerationScheduler.swift:13-15、42-43）。
//
// # Swift 怎样
//
// SystemSleepTime.seconds()（AmaiClock.swift:24-30）是 Darwin 专有的两个时钟之差：
// clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)（含睡眠）减 CLOCK_UPTIME_RAW（不含睡眠）。不依赖睡眠 / 唤醒通知。
//
// # Go 怎样
//
// 同一个思路，换成能在 macOS / Linux / Windows 上都拿到的两个时钟：**墙钟**（含睡眠）与**不含睡眠的单调钟**。
// 两次读数之间，墙钟走过的时间减去单调钟走过的时间就是系统睡着的时间；SleepMeter 把它累计起来，
// 对调度器呈现与 Swift 相同的形状（一个返回累计睡眠时长的函数）。
//
// "不含睡眠的单调钟"各平台实际依赖什么（awakeClock，见 scheduler_sleep_clock_*.go）：
//
//   - macOS：Go 运行时的单调钟（time.Now 带的单调读数）。运行时读的是 mach_absolute_time
//     （runtime/sys_darwin.go 的 nanotime1 → libc_mach_absolute_time），它在系统睡眠期间不前进，
//     与 Swift 用的 CLOCK_UPTIME_RAW 是同一个时钟。**已在本机验证**（2026-12-15，macOS 27.2，Apple Silicon）：
//     同一时刻 runtime.nanotime 与 CLOCK_UPTIME_RAW 的读数相同（1176160.796 秒），而 CLOCK_MONOTONIC_RAW 是
//     1561204.696 秒——差出来的 385043.9 秒就是开机以来的累计睡眠。合盖期间的后台唤醒（DarkWake）里系统是醒着的，
//     两个时钟都在走，与 Swift 的行为一致。
//   - Linux：Go 运行时的单调钟。运行时读的是 clock_gettime(CLOCK_MONOTONIC)（runtime/sys_linux_*.s 的 nanotime1），
//     按 clock_gettime(2) 的说明它不计系统挂起的时间。**依据是运行时源码与手册，没有在 Linux 设备上实测过挂起。**
//   - Windows：**不能**用 Go 运行时的单调钟——它读的是 KUSER_SHARED_DATA 里的中断时间（runtime/time_windows.h 的
//     _INTERRUPT_TIME 0x7ffe0008，即 QueryInterruptTime 的值），睡眠与休眠期间照常前进（golang/go#34130 也说明
//     Windows 上单调计数器包含挂起的时间）。那样墙钟与单调钟之差恒为零，检测不出睡眠。所以 Windows 上改读
//     QueryUnbiasedInterruptTime（kernel32，Windows 7 起），按微软文档它不含睡眠与休眠的时间。
//     **已在 Windows 11 上验证**（2026-12-27）：一台开机 133 小时的机器上，它比含睡眠的 GetTickCount64 少 102 小时，
//     醒着时与墙钟走得一样快。取不到这个函数时退回 Go 的单调钟：读数恒为零，等于没有睡眠检测（被睡眠打断的运行会被
//     计为失败并退避 30 分钟——Swift 在 2026-12-13 之前的行为），不会出错。
//   - 其他平台：按 Go 运行时的单调钟处理，是否含睡眠没有查证。
//
// # 墙钟被调的情形
//
// 墙钟不是单调的（NTP、用户改时间），所以这个办法比 Swift 的两个单调钟之差多一个误差来源：
//
//   - **慢速校正**（NTP 的 slew，上限约 500 ppm）：两次读数之间的差不超过单调钟走过时间的 sleepSlewAllowance（千分之一）
//     时不计入。半小时的运行最多 1.8 秒的校正被忽略；真正的睡眠远大于它。
//   - **往前跳**（NTP 的 step、用户把时间拨快）：看起来与睡眠一样，会被计入。后果有限：调度器把一次查看推迟到下一次
//     （晚一个查看间隔），或者把恰好在这期间失败的一次运行当作"被睡眠打断"而不计失败（游标没有动，照常重跑）。
//   - **往回跳**：差是负的，不计入（累计值不减少）。跳回的幅度大于同一段时间里真正睡着的时间时，这次睡眠会被漏掉：
//     后果是一次本可避免的失败计数与退避，与没有检测时相同。
//
// 读数在调用时才更新，不需要后台的心跳。
const sleepSlewAllowance = 0.001

// sleepJitterAllowance：两个时钟分开读，读数之间相差几百纳秒到微秒（实测连读两次约 250 纳秒）。差不超过它时不计入，
// 免得间隔很短的两次读数也累计出"睡眠"。远小于调度器的 SleepTolerance（1 秒）。
const sleepJitterAllowance = 10 * time.Millisecond

// SleepMeter 估计系统累计睡了多久。可以并发使用。零值不可用，用 NewSleepMeter。
type SleepMeter struct {
	wall  func() time.Time
	awake func() time.Duration

	mu        sync.Mutex
	started   bool
	lastWall  time.Time
	lastAwake time.Duration
	asleep    time.Duration
}

// NewSleepMeter 用系统的时钟创建：墙钟是 time.Now，"不含睡眠的单调钟"按平台选取（见文件开头的说明）。
func NewSleepMeter() *SleepMeter {
	return NewSleepMeterWithClocks(time.Now, awakeClock())
}

// NewSleepMeterWithClocks 用给定的两个时钟创建（测试用，或接入别的时钟来源）。
// wall 是墙钟；awake 是不含睡眠的单调钟，返回自某个固定起点以来走过的时间。
func NewSleepMeterWithClocks(wall func() time.Time, awake func() time.Duration) *SleepMeter {
	return &SleepMeter{wall: wall, awake: awake}
}

// Asleep 返回从第一次调用起累计的睡眠时长。只增不减；调用方只比较两次读数的差。
// 可以直接作为 SchedulerDependencies.SystemSleepTime。
func (m *SleepMeter) Asleep() time.Duration {
	// Round(0) 去掉 time.Time 里的单调读数：之后的相减才是墙钟之差（否则 Sub 用的是单调钟）。
	wall := m.wall().Round(0)
	awake := m.awake()
	m.mu.Lock()
	defer m.mu.Unlock()
	if !m.started {
		m.started, m.lastWall, m.lastAwake = true, wall, awake
		return m.asleep
	}
	wallElapsed := wall.Sub(m.lastWall)
	awakeElapsed := awake - m.lastAwake
	m.lastWall, m.lastAwake = wall, awake
	if awakeElapsed < 0 {
		// 单调钟不会倒退；倒退说明时钟来源换了，这一段不作判断。
		return m.asleep
	}
	slept := wallElapsed - awakeElapsed
	if slept > max(sleepJitterAllowance, time.Duration(float64(awakeElapsed)*sleepSlewAllowance)) {
		m.asleep += slept
	}
	return m.asleep
}

// goMonotonicClock 是 Go 运行时的单调钟：自进程里第一次取它起走过的时间。
func goMonotonicClock() func() time.Duration {
	origin := time.Now()
	return func() time.Duration { return time.Since(origin) }
}
