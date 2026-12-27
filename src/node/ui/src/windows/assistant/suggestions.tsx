/** 不用打字的几种提问。选中了文字时是处理选中的文字，没有时是问屏幕与记忆。 */
import { useMutation } from '@tanstack/react-query'
import { AlignLeft, CircleQuestionMark, Clock, Languages, List, Sparkles, WandSparkles, type LucideIcon } from 'lucide-react'
import { Button } from '@/components/ui/button'
import type { PanelFocus } from '@/gen/amai/node/v1/assistant_pb'
import { NodeService, PermissionKind } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'
import { dragsPanel } from './panel'

interface Suggestion {
  icon: LucideIcon
  label: string
  prompt: string
}

function forSelection(): Suggestion[] {
  return [
    { icon: Languages, label: t('翻译所选内容'), prompt: t('请把我选中的内容翻译成中文。') },
    {
      icon: WandSparkles,
      label: t('润色所选内容'),
     
      prompt: t('请润色我选中的文字：修正语法、错别字和不通顺的地方，保持原来的语言、意思和语气，不添加新内容。只输出润色后的文字。'),
    },
    { icon: CircleQuestionMark, label: t('解释所选内容'), prompt: t('请解释我选中的内容。') },
    { icon: AlignLeft, label: t('概括所选内容'), prompt: t('请帮我概括我选中的内容。') },
  ]
}

function forScreen(): Suggestion[] {
  return [
    { icon: AlignLeft, label: t('概括屏幕上的内容'), prompt: t('请帮我概括屏幕上正在显示的内容。') },
    { icon: Clock, label: t('我今天做了什么'), prompt: t('我今天都做了什么？') },
    { icon: List, label: t('我最近在忙哪些项目'), prompt: t('我最近在忙哪些项目？') },
  ]
}

/** 还没有开始的对话。 */
export function Welcome({ focus, onAsk }: { focus: PanelFocus | undefined; onAsk: (question: string) => void }) {
  return (
    <div className="min-h-0 flex-1 overflow-y-auto">
      {/* 居中靠的是最小高度：窗口很矮时内容从顶上开始滚动，不会被切掉一截。 */}
      <div {...dragsPanel()} className="flex min-h-full flex-col items-center justify-center px-6 py-3">
        <Sparkles className="icon-26 text-link [@media(max-height:470px)]:hidden" strokeWidth={1.4} aria-hidden />
        <p className="mt-4 text-title3 font-medium [@media(max-height:470px)]:mt-0">{t('有什么想问的？')}</p>
        <p className="mt-1 text-center text-callout text-balance text-muted-foreground">{t('选一个开始，或直接打字提问。')}</p>
        <ul className="mt-5 flex w-full max-w-[400px] flex-col gap-2 [@media(max-height:470px)]:mt-3 [@media(max-height:470px)]:gap-1.5">
          {(focus?.hasSelection ? forSelection() : forScreen()).map(({ icon: Icon, label, prompt }) => (
            <li key={prompt}>
              <button
                type="button"
                className="flex w-full items-center gap-2.5 rounded-full border border-card-border bg-muted px-3.5 py-2.5 text-left text-body hover:bg-secondary-hover windows:rounded-compact [@media(max-height:470px)]:py-1.5"
                onClick={() => onAsk(prompt)}
              >
                <Icon className="icon-14 text-muted-foreground" aria-hidden />
                {label}
              </button>
            </li>
          ))}
        </ul>
        {focus?.accessibilityMissing ? <SelectionUnreadable /> : null}
      </div>
    </div>
  )
}

/** 没有辅助功能权限时读不到选中的文字，翻译、润色就没有内容可以处理：说明原因，不让用户以为是没选好。 */
function SelectionUnreadable() {
  const grant = useMutation({ mutationFn: () => call(NodeService.method.requestPermission, { kind: PermissionKind.ACCESSIBILITY }) })
  return (
    <p className="mt-3 text-center text-callout text-balance text-muted-foreground">
      {t('没有辅助功能权限，读不到选中的文字。')}
      <Button variant="link" size="inline" className="ml-1.5 text-callout" disabled={grant.isPending} onClick={() => grant.mutate()}>
        {t('授权…')}
      </Button>
    </p>
  )
}
