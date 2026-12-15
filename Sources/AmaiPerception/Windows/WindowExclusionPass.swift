import AmaiCore
import CoreGraphics
import Foundation

/// 一次整屏截图的窗口级排除：**取清单 → 截图 → 再取清单 → 涂黑**。后台采集（`ScreenCapturer`）与交互式读取
/// （`LiveContextReader`）共用这一段，两边的判定与涂黑因此不会各走各的。
///
/// 用法固定为两步，中间由调用方截图：
///
/// 1. `begin`：截图之前取窗口清单并逐窗口判定。读不到就抛错——无从确认屏幕上没有需要排除的窗口，调用方不得截图。
/// 2. `redact`：截图之后再取一次清单（截图要几十到上百毫秒，这期间才出现、或挪了位置的被排除窗口不在第一次的清单里），
///    两次的排除区域都涂黑。这一次读不到同样抛错，调用方必须丢弃截到的画面。
///
/// 涂不了的画面不在结果里（计入 `Redacted.discarded`），绝不退回未涂黑的原图。
struct WindowExclusionPass {
    /// 截图之前的清单。
    let inventory: WindowInventory

    private let list: any WindowListSource
    private let filter: WindowFilter
    private let privacy: WindowPrivacyPolicy
    private let frontmostPid: pid_t?

    /// 一块显示器涂黑之后的画面，尺寸与截到的相同。
    struct Frame {
        let displayId: UInt32
        let image: CGImage
        /// 窗口清单里没有这块显示器（且屏幕上没有要涂黑的窗口）时为 nil。
        let mapping: DisplayImageMapping?
    }

    struct Redacted {
        var frames: [Frame] = []
        /// 因为无法确认已经涂黑而丢弃的画面数。
        var discarded = 0
    }

    static func begin(
        list: any WindowListSource, filter: WindowFilter, privacy: WindowPrivacyPolicy, frontmostPid: pid_t?
    ) throws -> WindowExclusionPass {
        let inventory = WindowInventory.build(
            from: try list.snapshot(), frontmostPid: frontmostPid, filter: filter, privacy: privacy
        )
        return WindowExclusionPass(
            inventory: inventory, list: list, filter: filter, privacy: privacy, frontmostPid: frontmostPid
        )
    }

    func redact(_ captured: ScreenCapture) throws -> Redacted {
        let afterCapture = WindowInventory.build(
            from: try list.snapshot(), frontmostPid: frontmostPid, filter: filter, privacy: privacy
        )
        let excluded = inventory.excludedRegions + afterCapture.excludedRegions
        var result = Redacted()
        for frame in captured.frames {
            guard let display = inventory.displays.first(where: { $0.displayId == frame.displayId }) else {
                if excluded.isEmpty {
                    result.frames.append(Frame(displayId: frame.displayId, image: frame.image, mapping: nil))
                } else {
                    // 窗口清单里没有这块显示器，而屏幕上有要涂黑的窗口：无法确认这张图上没有它。
                    result.discarded += 1
                }
                continue
            }
            let mapping = DisplayImageMapping(display: display, image: frame.image)
            do {
                let image = try WindowRedaction.blackout(excluded, in: frame.image, mapping: mapping)
                result.frames.append(Frame(displayId: frame.displayId, image: image, mapping: mapping))
            } catch {
                // 涂不了就不能用这张图：不退回未涂黑的原图。
                result.discarded += 1
            }
        }
        return result
    }
}
