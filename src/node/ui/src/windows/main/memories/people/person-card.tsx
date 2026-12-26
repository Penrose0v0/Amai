/** 人物名片，以及排列名片的网格。人物列表与搜索结果共用。 */
import { Lock } from 'lucide-react'
import type { ReactNode } from 'react'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { useBoard } from '../board'
import { Monogram } from './monogram'
import { listNames, personSubtitle } from './person-text'

/** 按宽度自动排成两到三列。 */
export function PersonGrid({ children }: { children: ReactNode }) {
  return <ul className="grid grid-cols-[repeat(auto-fill,minmax(250px,1fr))] gap-3.5">{children}</ul>
}

/** 点开是这个人的页面。高度固定，一排名片才整齐；放不下的别名截断，完整的在人物页上。`caption` 是关联了多少条记忆与最近是哪一天。 */
export function PersonCard({ person, caption }: { person: PersonRecord; caption: string | undefined }) {
  const { openPerson } = useBoard()
  const subtitle = personSubtitle(person)
  return (
    <li className="min-w-0">
      <button
        type="button"
        data-person-id={person.id}
        className="flex h-20 w-full items-center gap-3 rounded-card border border-card-border bg-card px-3.5 text-left hover:border-input"
        onClick={() => openPerson(person.id)}
      >
        <Monogram name={person.displayName} size={44} />
        <span className="flex min-w-0 flex-1 flex-col gap-[3px]">
          <span className="flex items-baseline gap-2">
            <span className="max-w-full shrink-0 truncate text-headline">{person.displayName} </span>
            {person.aliases.length > 0 ? <span className="min-w-0 truncate text-callout text-muted-foreground">{listNames(person.aliases)}</span> : null}
          </span>
          {subtitle ? <span className="truncate text-callout text-muted-foreground">{subtitle}</span> : null}
          <span className="flex items-center gap-[5px] text-caption text-faint-foreground">
            {caption ? <span className="truncate">{caption}</span> : null}
            {person.userProtected ? (
              <span className="shrink-0" title={t('受你的保护')}>
                <Lock role="img" aria-label={t('受你的保护')} className="icon-9" strokeWidth={3} />
              </span>
            ) : null}
          </span>
        </span>
      </button>
    </li>
  )
}

const RETRY_MS = 50

/**
 * 把焦点放到列表或搜索结果里这个人的名片上。刚新建的人要等列表重新读取之后才有名片，所以等一会儿（默认最多一秒）；
 * 这期间用户已经把焦点放到别处，就不再管。
 */
export function focusPersonCard(personId: string, attempts = 20): void {
  if (document.activeElement !== document.body) return
  const card = [...document.querySelectorAll<HTMLElement>('[data-person-id]')].find(({ dataset }) => dataset.personId === personId)
  if (card) card.focus({ preventScroll: true })
  else if (attempts > 1) setTimeout(() => focusPersonCard(personId, attempts - 1), RETRY_MS)
}
