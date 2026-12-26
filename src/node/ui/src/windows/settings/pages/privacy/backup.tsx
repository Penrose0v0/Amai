import { FormContent, FormRow, FormSection } from '@/components/form'
import type { BackupSettings } from '@/gen/amai/v1/settings_pb'
import { formatBytes } from '@/lib/format'
import { t } from '@/lib/i18n'
import { HubSwitchRow } from './hub-switch-row'

/** Hub 的定时备份。要说清楚占多少空间，以及删除的内容会在备份里再留一阵。 */
export function BackupSection({ backup: { enabled, keep, intervalHours, directory }, databaseBytes }: { backup: BackupSettings; databaseBytes: bigint | undefined }) {
  return (
    <FormSection title={t('定时备份')} footer={<p>{note(databaseBytes)}</p>}>
      <HubSwitchRow label={t('定时备份')} checked={enabled} disabled={directory === ''} change={(next) => ({ paths: ['backup.enabled'], settings: { backup: { enabled: next } } })} />
      {directory === '' ? (
        <FormContent className="text-callout text-muted-foreground">{t('Hub 没有配置备份目录，无法定时备份。')}</FormContent>
      ) : (
        <>
          <FormRow label={t('保留')}>{t('最近 {0} 份 · 每 {1} 小时一份', keep, intervalHours)}</FormRow>
          <FormRow label={t('位置')}>
            <span className="max-w-[420px] break-all">{directory}</span>
          </FormRow>
        </>
      )}
    </FormSection>
  )
}

function note(databaseBytes: bigint | undefined): string {
  if (databaseBytes === undefined || databaseBytes === 0n) {
    return t(
      '每份备份是整个数据库的快照，约占一个数据库大小的空间；屏幕画面在同一块磁盘上以克隆方式保存，不额外占用空间。已删除的内容会留在较早的备份里，直到这些备份按份数轮换掉。关闭后不再生成新的备份，已有的备份保留。',
    )
  }
  return t(
    '每份备份是整个数据库的快照，约占一个数据库大小的空间（现在约 {0}）；屏幕画面在同一块磁盘上以克隆方式保存，不额外占用空间。已删除的内容会留在较早的备份里，直到这些备份按份数轮换掉。关闭后不再生成新的备份，已有的备份保留。',
    formatBytes(databaseBytes),
  )
}
