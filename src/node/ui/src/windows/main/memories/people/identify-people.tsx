/**
 * "识别人物"：让记忆生成的模型把已有的记忆通读一遍，为其中提到的人建立档案并关联。
 *
 * 一次可能要跑很久，所以它不属于任何组件：请求与结果都留在查询客户端里，去看别的分类、换到别的页面都不会中断它，
 * 回来时进行中的状态与结果还在。
 */
import { Code, ConnectError } from '@connectrpc/connect'
import { useMutation, useQueryClient, type MutationState } from '@tanstack/react-query'
import { useCallback, useEffect, useState, useSyncExternalStore } from 'react'
import { Button } from '@/components/ui/button'
import { ConfirmDialog } from '@/components/ui/dialog'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { IdentifyPeopleResult, PeopleService } from '@/gen/amai/v1/people_pb'
import { errorText, isHubUnreachable } from '@/lib/errors'
import { t } from '@/lib/i18n'
import { call } from '@/lib/rpc'

const IDENTIFY = ['identify-people']

/** 模型要通读全部记忆；没有写明时限的调用，Node 只等 30 秒。 */
const TIME_LIMIT_MS = 3_600_000

interface Outcome {
  result: IdentifyPeopleResult
  /** 开始时还没有关联的记忆里，现在有多少条关联上了；没有数出来时为空。 */
  linked?: number
}

/** `unlinked` 是开始时还没有关联到人物的社交记忆。不接受取消的信号：没有人应当因为离开了页面而中断它。 */
async function identify(unlinked: readonly string[]): Promise<Outcome> {
  const { result } = await call(PeopleService.method.identifyPeople, {}, { timeoutMs: TIME_LIMIT_MS })
  if (result !== IdentifyPeopleResult.COMPLETED) return { result }
  try {
    const { links } = await call(PeopleService.method.listPersonLinks, {})
    return { result, linked: unlinked.filter((id) => links[id]?.personIds.length).length }
  } catch {
    // 识别本身已经做完，不能因为没有数出来就说成失败。
    return { result }
  }
}

type Run = MutationState<Outcome, Error, readonly string[]>

/** 看过的结果。离开社交分类再回来时不再显示它；在别处的时候才得到的结果还没有看过，回来时照样显示。 */
const seen = new WeakSet<Run>()

/** 最近一次识别，以及怎样开始一次。没有识别过、或者结果已经看过时 `run` 为空。 */
export function useIdentification(): { run: Run | undefined; start: (unlinked: readonly string[]) => void } {
  const cache = useQueryClient().getMutationCache()
  const run = useSyncExternalStore(
    useCallback((changed) => cache.subscribe(changed), [cache]),
    () => cache.findAll({ mutationKey: IDENTIFY }).at(-1)?.state as Run | undefined,
  )
  const [old] = useState(() => (run && seen.has(run) ? run : undefined))
  useEffect(() => {
    if (run && run.status !== 'pending') seen.add(run)
  }, [run])
  const { mutate } = useMutation({ mutationKey: IDENTIFY, mutationFn: identify, gcTime: Infinity })
  return { run: run === old ? undefined : run, start: mutate }
}

/** 做完时是一句结果；没有做完时 `failure` 是原因。 */
function describe({ status, data, error }: Run): { message: string } | { failure: string } {
  if (status === 'error') return { failure: callFailure(error) }
  switch (data?.result) {
    case IdentifyPeopleResult.COMPLETED:
      if (data.linked === undefined) return { message: t('识别完成。') }
      return { message: data.linked > 0 ? t('已经为 {0} 条社交记忆关联了人物。', data.linked) : t('识别完成，没有找到可以关联的人物。') }
    case IdentifyPeopleResult.INCOMPLETE:
      return { failure: t('这次识别没有做完，已经关联的部分保留着。可以再运行一次继续。') }
    case IdentifyPeopleResult.BUSY:
      return { failure: t('Amai 正在整理记忆，稍后再试。') }
    case IdentifyPeopleResult.MODEL_UNAVAILABLE:
      return { failure: t('记忆生成的模型现在不可用。请在设置里检查模型。') }
    case IdentifyPeopleResult.GENERATION_DISABLED:
      return { failure: t('记忆生成没有开启。在设置里开启之后才能识别人物。') }
    default:
      return { failure: t('识别人物没有成功。') }
  }
}

function callFailure(error: unknown): string {
  // 共用的说明里写着"连上之后会自动恢复"，而识别不会自己接着做。
  if (isHubUnreachable(error)) return t('连不上 Amai Hub。')
  const { code } = ConnectError.from(error)
  return code === Code.Unavailable || code === Code.DeadlineExceeded || code === Code.Unauthenticated ? errorText(error) : t('识别人物没有成功。')
}

/** "有 N 条社交记忆还没有关联到人物 · 识别人物…"，以及进行中、做完与没有做完时的样子。 */
export function IdentifyPeople({ run, start, unlinked }: ReturnType<typeof useIdentification> & { unlinked: readonly string[] }) {
  const [asking, setAsking] = useState(false)
  const running = run?.status === 'pending'
  const outcome = run && !running ? describe(run) : undefined
  const failure = outcome && 'failure' in outcome ? outcome.failure : undefined
  const ask = () => setAsking(true)
  return (
    <div className="flex flex-col gap-1 px-2.5 pb-1 text-callout text-muted-foreground">
      {/* 一直在页面上：读屏软件才会念出后来出现的结果。 */}
      <div role="status" className="empty:hidden">
        {running ? (
          <p className="flex items-center gap-2">
            <Spinner />
            {t('正在从已有的记忆里识别人物…')}
          </p>
        ) : null}
        {outcome && 'message' in outcome ? <p>{outcome.message}</p> : null}
        {failure ? <p className="text-warning">{t('识别没有完成：{0}', failure)}</p> : null}
      </div>
      {unlinked.length === 0 || running ? null : failure ? (
        <Button variant="link" size="inline" className="self-start text-callout" onClick={ask}>
          {t('重试…')}
        </Button>
      ) : (
        <p>
          {t('有 {0} 条社交记忆还没有关联到人物', unlinked.length)}
          <Tooltip content={t('让记忆生成所用的模型从已有的记忆里识别人物')}>
            <Button variant="link" size="inline" className="ml-2.5 text-callout" onClick={ask}>
              {t('识别人物…')}
            </Button>
          </Tooltip>
        </p>
      )}
      <ConfirmDialog
        open={asking}
        onOpenChange={setAsking}
        title={t('从已有的记忆里识别人物？')}
        description={t('Amai 会让记忆生成所用的模型读一遍已有的记忆，为其中提到的人建立档案并关联。用的是你为记忆生成选定的模型——它可能是你已经授权的云端模型，这时记忆的文字会发送给它。')}
        confirmLabel={t('开始识别')}
        onConfirm={() => {
          setAsking(false)
          start(unlinked)
        }}
      />
    </div>
  )
}
