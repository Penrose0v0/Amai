import AmaiHubReadPath
import AmaiMemoryUI
import Foundation
import Testing

/// 定时备份的开关经 Hub 读写（开关 hostReadPath 打开时的隐私设置页）。Hub 的启动方式与一体形态相同：
/// 没有显式给出备份目录（监管器不传），备份目录取缺省的 `<数据目录>-backups`，定时备份默认关闭。
@Suite("Hub scheduled backups", .serialized, .enabled(if: HubTestSupport.goAvailable, "needs go to build amai-hub"))
struct HubScheduledBackupTests {
    @Test("the privacy settings read and write the scheduled-backup switch through the Hub; it is off by default")
    @MainActor
    func switchThroughTheHub() async throws {
        // AdoptedHub 缺省关掉备份目录；这里去掉那个设置（空值等于没有给出），与一体形态一样用缺省的位置。
        let hub = try await AdoptedHub(copying: nil, extraEnvironment: ["AMAI_HUB_BACKUP_DIR": ""])
        let directory = hub.dataDirectory.path + "-backups"
        // 开启时 Hub 立即检查一次并生成一份备份（写在数据目录旁边）：Hub 停下之后一并删掉。
        defer {
            hub.stop()
            try? FileManager.default.removeItem(atPath: directory)
        }
        let readPath = hub.readPath()
        let model = PrivacySettingsModel(env: .hub(readPath))
        await model.load()
        #expect(model.scheduledBackup == .loaded(.init(enabled: false, keep: 7, intervalHours: 24, directory: directory)))

        await model.setScheduledBackup(true)
        #expect(model.scheduledBackupError == nil)
        #expect(model.scheduledBackup == .loaded(.init(enabled: true, keep: 7, intervalHours: 24, directory: directory)))
        // 存在 Hub 的设置表里：另一个连接读到的也是开启，本机命令行看到的是同一项。
        #expect(try await hub.readPath().scheduledBackup().enabled)
        #expect(try hub.command(["settings"]).contains("定时备份：开"))

        await model.setScheduledBackup(false)
        #expect(try await readPath.scheduledBackup().enabled == false)
        #expect(try hub.command(["settings"]).contains("定时备份：关"))
    }
}
