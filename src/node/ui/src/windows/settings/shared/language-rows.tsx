/** 界面语言与记忆语言各一行。设置的通用页与首次使用引导共用。 */
import { FormContent, FormRow } from '@/components/form'
import { InlineError } from '@/components/states'
import { Select } from '@/components/ui/menu'
import { InterfaceLanguage, type Preferences } from '@/gen/amai/node/v1/node_pb'
import { errorText } from '@/lib/errors'
import { useHubSettings, useUpdateHubSettings } from '@/lib/hub-settings'
import { t } from '@/lib/i18n'
import { useUpdatePreferences } from '@/lib/preferences'

/** 语言的名称用它自己的写法，不翻译。 */
const LANGUAGE_NAMES = { 'zh-Hans': '简体中文', en: 'English', ja: '日本語' } as const

const MEMORY_LANGUAGES = Object.entries(LANGUAGE_NAMES).map(([value, label]) => ({ value, label }))

/** 选了立即生效，打开着的窗口都跟着换。 */
export function InterfaceLanguageRow({ preferences }: { preferences: Preferences | undefined }) {
  const update = useUpdatePreferences()
  const shown = update.isPending ? update.variables.interfaceLanguage : preferences?.interfaceLanguage
  return (
    <>
      <FormRow label={t('界面语言')}>
        {({ id }) => (
          <Select
            id={id}
            value={String(shown ?? '')}
            disabled={!preferences || update.isPending}
            onValueChange={(value) => update.mutate({ interfaceLanguage: Number(value) })}
            options={[
              { value: String(InterfaceLanguage.SYSTEM), label: t('跟随系统') },
              { value: String(InterfaceLanguage.ZH_HANS), label: LANGUAGE_NAMES['zh-Hans'] },
              { value: String(InterfaceLanguage.EN), label: LANGUAGE_NAMES.en },
              { value: String(InterfaceLanguage.JA), label: LANGUAGE_NAMES.ja },
            ]}
          />
        )}
      </FormRow>
      {update.isError ? <Failure text={t('保存配置失败：{0}', errorText(update.error))} /> : null}
    </>
  )
}

/** 记忆用哪种语言写，保存在 Hub 上。 */
export function MemoryLanguageRow() {
  const { data, error, isPending, refetch } = useHubSettings()
  const update = useUpdateHubSettings()
  const saved = data?.settings?.memoryLanguage ?? ''
  return (
    <>
      <FormRow label={t('记忆语言')}>
        {({ id }) => (
          <Select
            id={id}
            value={(update.isPending && update.variables.settings.memoryLanguage) || saved}
            disabled={!data || update.isPending}
            placeholder={isPending ? t('正在读取…') : '—'}
            onValueChange={(memoryLanguage) => update.mutate({ paths: ['memory_language'], settings: { memoryLanguage } })}
            options={MEMORY_LANGUAGES}
          />
        )}
      </FormRow>
      {update.isError ? <Failure text={t('保存配置失败：{0}', errorText(update.error))} /> : null}
      {error && !data ? <Failure text={errorText(error)} onRetry={() => void refetch()} /> : null}
    </>
  )
}

function Failure({ text, onRetry }: { text: string; onRetry?: () => void }) {
  return (
    <FormContent>
      <InlineError error={text} onRetry={onRetry} />
    </FormContent>
  )
}
