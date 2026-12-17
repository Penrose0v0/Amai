import AmaiHostReadPath
import AmaiMemoryUI
import Foundation
import Testing

/// 定时备份的开关经 Host 读写（开关 hostReadPath 打开时的隐私设置页）。Host 的启动方式与一体形态相同：
/// 没有显式给出备份目录（监管器不传），备份目录取缺省的 `<数据目录>-backups`，定时备份默认关闭。
@Suite("Host scheduled backups", .serialized, .enabled(if: HostTestSupport.goAvailable, "needs go to build amai-host"))
struct HostScheduledBackupTests {
    @Test("the privacy settings read and write the scheduled-backup switch through the Host; it is off by default")
    @MainActor
    func switchThroughTheHost() async throws {
        // AdoptedHost 缺省关掉备份目录；这里去掉那个设置（空值等于没有给出），与一体形态一样用缺省的位置。
        let host = try await AdoptedHost(copying: nil, extraEnvironment: ["AMAI_HOST_BACKUP_DIR": ""])
        let directory = host.dataDirectory.path + "-backups"
        // 开启时 Host 立即检查一次并生成一份备份（写在数据目录旁边）：Host 停下之后一并删掉。
        defer {
            host.stop()
            try? FileManager.default.removeItem(atPath: directory)
        }
        let readPath = host.readPath()
        let model = PrivacySettingsModel(env: .host(readPath))
        await model.load()
        #expect(model.scheduledBackup == .loaded(.init(enabled: false, keep: 7, intervalHours: 24, directory: directory)))

        await model.setScheduledBackup(true)
        #expect(model.scheduledBackupError == nil)
        #expect(model.scheduledBackup == .loaded(.init(enabled: true, keep: 7, intervalHours: 24, directory: directory)))
        // 存在 Host 的设置表里：另一个连接读到的也是开启，本机命令行看到的是同一项。
        #expect(try await host.readPath().scheduledBackup().enabled)
        #expect(try host.command(["settings"]).contains("定时备份：开"))

        await model.setScheduledBackup(false)
        #expect(try await readPath.scheduledBackup().enabled == false)
        #expect(try host.command(["settings"]).contains("定时备份：关"))
    }
}
