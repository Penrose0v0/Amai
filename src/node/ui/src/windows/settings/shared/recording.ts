import { RecordingState } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'

export function recordingStateName(state: RecordingState): string {
  switch (state) {
    case RecordingState.RUNNING:
      return t('正在记录')
    case RecordingState.PAUSED:
      return t('已暂停')
    case RecordingState.PERMISSION_MISSING:
      return t('缺少屏幕录制权限')
    case RecordingState.FAILING:
      return t('截图出错，正在重试')
    default:
      return t('正在启动')
  }
}
