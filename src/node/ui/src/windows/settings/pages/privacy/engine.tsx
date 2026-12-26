import { FormContent, FormRow, FormSection } from '@/components/form'
import { type GetSettingsResponse, type HostSettings, ModelSource } from '@/gen/amai/v1/settings_pb'
import { t } from '@/lib/i18n'
import { serviceName } from '../model/config'
import { HubSwitchRow } from './hub-switch-row'

/** Amai 自己的记忆生成引擎能处理什么。引擎在「模型」里选，选定云端模型就是允许它处理，所以这里只有一个图像的开关。 */
export function EngineSection({ hub, settings }: { hub: GetSettingsResponse; settings: HostSettings }) {
  return (
    <FormSection
      title={t('Amai 的记忆生成')}
      footer={<p>{t('图像默认不发给云端引擎，开启后生成记忆时可以附上脱敏后的屏幕画面。引擎使用本机模型时，内容不会离开这台 Mac。')}</p>}
    >
      <FormContent>
        {t(
          'Amai 用记忆生成引擎把感知数据整理成活动记录和记忆。引擎是本机模型，或者你在模型设置里选定的云端模型：选定云端模型，就表示允许它处理除 L4 以外的全部内容，包括未分类的内容。L4 的内容绝不会发送给云端模型。',
        )}
      </FormContent>
      <FormRow label={t('当前引擎')}>{engineName(hub, settings)}</FormRow>
      <HubSwitchRow
        label={t('允许把图像发给云端引擎')}
        checked={settings.cloudEngineImages}
        change={(cloudEngineImages) => ({ paths: ['cloud_engine_images'], settings: { cloudEngineImages } })}
      />
    </FormSection>
  )
}

function engineName({ memoryEngine }: GetSettingsResponse, { memoryModel }: HostSettings): string {
  if (!memoryModel || memoryModel.source === ModelSource.UNSPECIFIED) return t('还没有选择记忆模型')
  return memoryEngine?.cloud ? t('云端模型 · {0}', serviceName(memoryModel)) : t('本机模型')
}
