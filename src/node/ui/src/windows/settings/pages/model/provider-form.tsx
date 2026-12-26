import { Unfinished } from '@/components/unfinished'

interface ModelProviderFormProps {
  /** 不预选来源，也不显示"当前生效"：引导里由用户自己选定，已有的配置或缺省值看起来会像是替用户选好了。 */
  requiresChoice?: boolean
  /** 保存模型的同时开启记忆生成：引导里选好模型就是要用它。设置页里开关单独控制。 */
  enablesGeneration?: boolean
  /** 每次成功保存之后调用。 */
  onApplied?: () => void
}

/**
 * 「记忆模型」：选择来源、填写参数、测试连接，把内容发到别处的来源在保存之前请用户确认发送范围。
 *
 * 由几个 `FormSection` 组成，外面套一个 form（回车即保存）：放在 `FormPage` 里，不要放进另一个 form。
 * 设置的模型页与首次使用引导共用。
 */
export function ModelProviderForm(_props: ModelProviderFormProps) {
  return <Unfinished file="settings/pages/model/provider-form.tsx" />
}
