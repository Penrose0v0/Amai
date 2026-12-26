import { Unfinished } from '@/components/unfinished'

interface AssistantModelFormProps {
  /** 每次成功保存之后调用。 */
  onApplied?: () => void
}

/**
 * 助手的模型、可以读取的范围与输入的检查。改动先留在草稿里，保存时才生效；开放 L2、把内容发到别处之前请用户确认。
 *
 * 与 `ModelProviderForm` 一样自带 form，放在 `FormPage` 里。设置的助手页与首次使用引导共用。
 */
export function AssistantModelForm(_props: AssistantModelFormProps) {
  return <Unfinished file="settings/pages/assistant/model-form.tsx" />
}
