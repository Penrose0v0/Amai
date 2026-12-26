import { useQuery } from '@tanstack/react-query'
import { AppWindow, Brain, Cloud, Lock } from 'lucide-react'
import { InlineError } from '@/components/states'
import { type HubConnection, NodeService } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { rpcQuery } from '@/lib/rpc'
import { InfoRow, StepPage } from '../step-page'

/** 开始记录之前要让用户知道的四件事：记下什么、不记什么、拿来做什么、发到哪里。 */
export function PrivacyStep({ hub }: { hub: HubConnection | undefined }) {
  const { data: settings, error, refetch } = useQuery(rpcQuery(NodeService.method.getPerceptionSettings, {}))
  const remote = hub?.remote ?? false
  return (
    <StepPage
      title={t('Amai 会记录什么')}
      subtitle={
        remote
          ? t('记录的内容保存在你连接的那台 Mac 上。你可以随时暂停记录，也可以查看和删除已经记录的内容。')
          : t('记录的内容保存在这台 Mac 上。你可以随时暂停记录，也可以查看和删除已经记录的内容。')
      }
    >
      {settings ? (
        <InfoRow icon={AppWindow} title={t('屏幕')}>
          {t(
            '每 {0} 秒看一次屏幕上的窗口，记下应用名、窗口标题和窗口里的文字，并保存一张涂掉敏感内容的画面。文字默认一直保留，画面默认保留 30 天。没有涂掉的原始画面只在临时缓冲里保留最多 {1} 小时，用来补做文字识别。',
            settings.intervalSeconds,
            Math.floor(settings.spoolMaxAgeSeconds / 3600),
          )}
        </InfoRow>
      ) : error ? (
        <InlineError error={error} onRetry={() => void refetch()} />
      ) : null}
      <InfoRow icon={Lock} title={t('不会记录')}>
        {t('输入密码时、密码管理器等被排除的应用、浏览器的无痕窗口，以及暂停期间。识别出的密码、密钥等凭据在保存前被涂掉。')}
      </InfoRow>
      <InfoRow icon={Brain} title={t('记忆')}>
        {hub?.remote
          ? t('「{0}」上的 Amai 把屏幕记录整理成活动记录和长期记忆。你可以在主窗口查看、修改、删除。', hub.name)
          : t('Amai 用你在后面选的模型，把屏幕记录整理成活动记录和长期记忆。你可以在主窗口查看、修改、删除，也会导出一份 Markdown。')}
      </InfoRow>
      <InfoRow icon={Cloud} title={t('数据去向')}>
        {hub?.remote
          ? t('屏幕记录涂掉敏感内容之后，经加密的连接直接存到「{0}」，不经过其他服务器；连不上的时候先存在这台 Mac 上。生成记忆用的模型由那台 Mac 上的设置决定。', hub.name)
          : t(
              '屏幕记录与记忆都保存在本机。只有当你选择云端模型时，生成记忆所需的屏幕文字才会发送给你选的服务；密码、密钥和密码管理器里的内容不会发送。选择在这台 Mac 上运行的模型服务时，没有内容离开这台 Mac。',
            )}
      </InfoRow>
    </StepPage>
  )
}
