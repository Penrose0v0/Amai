package memorygen

import (
	"context"
	"time"

	"github.com/Penrose0v0/Amai/src/hub/internal/store"
)

// 入库水位：感知数据已经完整入库到的时刻。增量运行不越过它，日终要等它过了当天结束。
//
// # Swift 怎样
//
// AppModel.swift:411-416：采集与入库在同一个进程里，入库是实时的，水位就是"现在"；升级前留下的旧缓冲还没读完时
// 是旧缓冲的游标（LegacySpoolFeeder）。调度器再把它与最早一条还在等事后识别的感知数据的时间取小
// （MemoryGenerationScheduler.swift:281-283）。规划器另外留 3 分钟的稳定窗口（SettleDelay）。
//
// # Go 怎样
//
// Client 会离线、补传、乱序（ADR-0021）。水位改由各设备发件流的确认状态得出（ADR-0021 第 3 条：
// "入库到哪里"由各设备的水位与时间得出，不再是当前时间）：
//
//	水位 = min(现在, 各活跃设备已确认到的时间)，再与最早的待事后识别取小（这一步在调度器里，与 Swift 相同）。
//
//   - **已确认到的时间**（store.DeviceIngestState.ConfirmedThrough）：设备各发件流连续确认水位以内最新一条记录的
//     设备时间。那之前这台设备不会再有新数据；乱序先到的记录在水位之上，不算。
//   - **活跃设备**：未吊销、有发件流，并且最近 OfflineDeviceWait 之内有新记录得到结论。只有活跃设备参与取小。
//     活跃设备的水位以内还没有带时间的记录时（第一条还没到、序号 1 缺着），按"现在 − 等待上限"算。
//   - **等待上限**（OfflineDeviceWait）：一台设备最多把水位拖住这么久。两层意思——超过这么久没有新记录得到结论的
//     设备不再等（离线、关机、Client 退出）；仍在上传、但数据比"现在"落后超过这么久的设备（补传积压），只按
//     "现在 − 等待上限"算，不让别的设备的数据跟着无限滞后。等待期过后才到的数据是晚到的数据，走待补做（ADR-0021 第 7 条）。
//   - **不参与的设备**：已吊销的（不会再有写入）；没有发件流的——登记之后从未上报过的设备，以及不经发件流写入的
//     local 设备（Swift 时代留下的数据、同进程直接写入）。只有这种设备时水位就是"现在"，与 Swift 完全相同。
//   - LegacySpoolFeeder 的分支不移植（旧缓冲读取不迁到 Host，docs/host-client-architecture.md §7.1）。
//
// # 只有一台本机设备时与 Swift 的关系
//
//   - 不经发件流的 local 设备：水位 = 现在，逐值等价。
//   - 经发件流上报的一台设备：水位 = 它最新一条已确认记录的时间。采集的定时兜底默认 10 秒（省电档 30 秒，
//     ScreenCaptureConfiguration.default、PowerProfile.intervalMultiplier），远小于规划器的 SettleDelay（3 分钟），
//     所以设备在采集时这个时间不早于"现在 − SettleDelay"，规划器算出的切片与 Swift 相同（终点取的是两者里较小的
//     "现在 − SettleDelay"）。设备超过 3 分钟没有新记录时（采集档位为 paused、Client 退出、上传中断），切片的终点是
//     最后一条记录的时间而不是"现在 − 3 分钟"——这中间本来就没有这台设备的数据，差别只在终点上那一条留到下一段处理。
//     设备超过等待上限没有消息之后水位回到"现在"。
//
// # 没有做到的
//
// Host 只知道"已经确认到哪里"，不知道设备上还有没有没发出来的记录：一台在线但暂时没有任何记录的设备，
// 与一台刚断线的设备，在等待上限之内无法区分，都会把水位停在它最后一条记录的时间上（至多等待上限那么久）。
// 要消除这段等待，需要 Client 在心跳里上报"本机已封装到的时间 / 最高序号"，存储层目前没有这一项。

// DefaultOfflineDeviceWait 是等待上限的默认值：10 分钟。
//
// 取值依据（"短的宽限期"，docs/host-client-architecture.md §5.6）：
//   - 要盖住正常的上传延迟：Client 重启、升级、网络短暂中断后的重连与退避重试，几分钟之内都属于正常。
//     更短会让这些情况下的数据频繁变成晚到的数据，而补做算法还没有定稿（现在的补做是临时行为）。
//   - 要明显短于一个增量间隔（20 分钟）与日终的宽限期（30 分钟）：一台设备突然离线，最多让一段增量晚半个间隔，
//     不会让日终错过它的宽限期之后再多等一轮。
//   - 等待期之后才到的数据不会丢：它走待补做。所以这个值只影响"第一次生成时有没有带上这台设备的数据"，
//     取小了多一些补做，取大了所有设备的生成都跟着变慢。
const DefaultOfflineDeviceWait = 10 * time.Minute

// IngestWatermark 是一次入库水位的计算结果。只有时间与设备标识。
type IngestWatermark struct {
	// Until：已经完整入库到的时刻（还没有与待事后识别取小）。
	Until time.Time
	// HeldBy：把水位拖在"现在"之前的活跃设备的标识，按存储层给出的顺序。空表示水位就是"现在"。
	HeldBy []string
	// ActiveDevices：参与取小的设备数。
	ActiveDevices int
}

// ComputeIngestWatermark 按各设备的入库进度算出入库水位。纯函数。wait 不为正时用 DefaultOfflineDeviceWait。
func ComputeIngestWatermark(now time.Time, devices []store.DeviceIngestState, wait time.Duration) IngestWatermark {
	if wait <= 0 {
		wait = DefaultOfflineDeviceWait
	}
	watermark := IngestWatermark{Until: now}
	floor := now.Add(-wait)
	for _, device := range devices {
		if device.Revoked || device.Streams == 0 || device.LastConfirmedAt == nil {
			continue
		}
		// 超过等待上限没有新记录得到结论：不再等它。
		if device.LastConfirmedAt.Before(floor) {
			continue
		}
		watermark.ActiveDevices++
		// 水位以内还没有带时间的记录（例如第一条记录还没到、序号 1 缺着）：不知道它完整到了哪里，
		// 按落后太多处理，等到"现在 − 等待上限"。
		confirmed := floor
		// 仍在上传、但落后太多（补传积压）：同样只等到"现在 − 等待上限"。
		if device.ConfirmedThrough != nil && device.ConfirmedThrough.After(floor) {
			confirmed = *device.ConfirmedThrough
		}
		if confirmed.Before(now) {
			watermark.HeldBy = append(watermark.HeldBy, device.DeviceID)
		}
		if confirmed.Before(watermark.Until) {
			watermark.Until = confirmed
		}
	}
	return watermark
}

// StoreIngestWatermark 从存储层读各设备的入库进度并算出入库水位。
func StoreIngestWatermark(ctx context.Context, database *store.Store, now time.Time, wait time.Duration) (IngestWatermark, error) {
	devices, err := database.DeviceIngestStates(ctx)
	if err != nil {
		return IngestWatermark{}, err
	}
	return ComputeIngestWatermark(now, devices, wait), nil
}
