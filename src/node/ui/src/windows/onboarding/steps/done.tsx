import { Brain, GalleryVerticalEnd, PanelBottom, PanelTop, RotateCw, Sparkles, TriangleAlert } from 'lucide-react'
import { QuietNotice } from '@/components/states'
import { PermissionKind, PermissionState, type NodeStatus } from '@/gen/amai/node/v1/node_pb'
import { AssistantReadiness } from '@/gen/amai/v1/settings_pb'
import { useHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { platform } from '@/lib/platform'
import { usePreferences } from '@/lib/preferences'
import type { ModelDecision } from '../progress'
import { InfoRow, StepPage } from '../step-page'

interface DoneStepProps {
  status: NodeStatus
  memoryModel: ModelDecision
  /** 刚授予的权限要重新启动才生效，完成时会重新启动一次。 */
  relaunches: boolean
}

export function DoneStep({ status: { hub, permissions }, memoryModel, relaunches }: DoneStepProps) {
  const hotKey = usePreferences()?.chatHotKey
  const assistantReady = useHubSettings().data?.assistantStatus?.readiness === AssistantReadiness.READY
  const cannotRecord = permissions.some(({ kind, state }) => kind === PermissionKind.SCREEN_RECORDING && state === PermissionState.NOT_GRANTED)
  return (
    <StepPage title={t('准备好了')} subtitle={t('Amai 住在菜单栏里，开始记录后会在后台安静运行。')}>
      <InfoRow icon={platform() === 'windows' ? PanelBottom : PanelTop} title={t('菜单栏')}>
        {t('点 Amai 图标可以暂停或继续记录、打开 Amai、进入设置。')}
      </InfoRow>
      <InfoRow icon={GalleryVerticalEnd} title={t('屏幕记录')}>
        {t('打开 Amai 的「屏幕记录」页，可以按时间和应用查看、搜索、删除记录下来的内容。')}
      </InfoRow>
      <InfoRow icon={Brain} title={t('活动与记忆')}>
        {hub?.remote
          ? t('由「{0}」上的 Amai 整理，在两台 Mac 上都可以查看。', hub.name)
          : memoryModel === 'applied'
            ? t('开始记录后，Amai 大约每 20 分钟把新的屏幕记录整理成活动记录，每天结束后整理成长期记忆，分在综合、工作、社交、健康、财务、目标几类里。')
            : t('还没有选择记忆模型，Amai 会先只保存屏幕记录。在设置的「模型」里选好之后，才会生成活动记录与长期记忆。')}
      </InfoRow>
      {assistantReady && hotKey ? (
        <InfoRow icon={Sparkles} title={t('助手')}>
          {t('按 {0} 打开对话；先选中文字再打开，可以翻译、润色或解释。', hotKey.title)}
        </InfoRow>
      ) : null}
      {cannotRecord ? (
        <p className="flex items-start gap-1.5 text-body text-warning">
          <TriangleAlert className="relative top-[2px] icon-15 shrink-0" aria-hidden />
          {t('还没有屏幕录制权限。可以先完成设置；授权之前 Amai 不会记录，菜单里会提示你去授权。')}
        </p>
      ) : null}
      {relaunches ? <QuietNotice icon={RotateCw}>{t('为了让刚才的设置生效，Amai 会重新启动一次。')}</QuietNotice> : null}
    </StepPage>
  )
}
