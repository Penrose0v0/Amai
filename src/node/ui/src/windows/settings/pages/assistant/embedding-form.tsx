import { Unfinished } from '@/components/unfinished'

interface EmbeddingFormProps {
  /** 保存成功或选择不使用之后调用。 */
  onDone?: () => void
}

/** 检索用的向量服务（可选）。自带 form，放在 `FormPage` 里。设置的助手页与首次使用引导共用。 */
export function EmbeddingForm(_props: EmbeddingFormProps) {
  return <Unfinished file="settings/pages/assistant/embedding-form.tsx" />
}
