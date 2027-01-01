import { MemoryEngineReadiness, type MemoryGenerationStatus } from '@/gen/amai/v1/status_pb'
import { t } from '@/lib/i18n'

/** 记忆生成现在的状态，一句话。「模型」与「运行状态」两页的说法相同。 */
export function generationState({ enabled, engineReadiness }: MemoryGenerationStatus): string {
  if (!enabled) return t('未开启')
  switch (engineReadiness) {
    case MemoryEngineReadiness.READY:
      return t('运行中')
    case MemoryEngineReadiness.NOT_CONFIGURED:
      return t('还没有选择记忆模型')
    case MemoryEngineReadiness.CLOUD_NOT_CONFIRMED:
      return t('等待确认发送范围')
    default:
      return t('记忆模型不可用')
  }
}
