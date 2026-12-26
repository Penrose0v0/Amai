/** 导出到文件夹时会遇到的情况。由测试与浏览器控制台设定（`amaiMock.exports`）；缺省是选了一个文件夹、全部写成。 */
import type { ExportConflictReason } from '@/gen/amai/node/v1/export_pb'

export class ExportScenario {
  /** 用户在系统的选择框里怎么做：选了一个文件夹、取消、选了自动导出在用的那一个。 */
  choice: 'folder' | 'cancel' | 'reserved' = 'folder'
  /** 写文件失败（磁盘满了、没有权限）。 */
  failing = false
  /** 文件夹里已有、不会被覆盖的文件；用户同意替换之后就不再是冲突。 */
  conflicts: { path: string; reason: ExportConflictReason }[] = []
  /** 手写内容里有没合上的区块、因而只写了手写内容的文件。 */
  suppressed: string[] = []
  /** 在文件管理器里显示过的路径，相对导出文件夹；空字符串是文件夹本身。 */
  readonly revealed: string[] = []
}
