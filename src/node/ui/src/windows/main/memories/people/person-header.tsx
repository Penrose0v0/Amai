/** 人物页最上面的名片：圆形标记、名称、关系与机构、别名、受保护的标记，以及对这份档案的操作。 */
import { useMutation } from '@tanstack/react-query'
import { ChevronDown, Lock } from 'lucide-react'
import { useState } from 'react'
import { Card } from '@/components/card'
import { PrivacyLevelMenu } from '@/components/privacy'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { Spinner, Tooltip } from '@/components/ui/feedback'
import { Menu, MenuContent, MenuItem, MenuSeparator, MenuTrigger } from '@/components/ui/menu'
import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'
import { ConfirmWrite } from './confirm-write'
import { MergePicker } from './merge-picker'
import { Monogram } from './monogram'
import { PersonEditor } from './person-editor'
import { personErrorText } from './person-errors'
import { listNames, personSubtitle, protectionReasons } from './person-text'

interface PersonHeaderProps {
  person: PersonRecord
  /** 关联的记忆数，已撤下的也算；没有读到时为空。 */
  memoryCount: number | undefined
  onDeleted: () => void
}

export function PersonHeader({ person, memoryCount, onDeleted }: PersonHeaderProps) {
  const [task, setTask] = useState<'edit' | 'merge' | 'delete'>()
  const setLevel = useMutation(rpcMutation(PeopleService.method.setPersonPrivacy))
  const finish = () => setTask(undefined)
  return (
    <Card className="flex flex-col gap-3 p-[18px]">
      {/* 名称很长、或者右侧开着详情时放不下一行，操作排到名称下面，不挤压名称。 */}
      <div className="flex flex-wrap items-center gap-x-4 gap-y-3.5">
        <div className="flex min-w-0 grow items-center gap-4">
          <Monogram name={person.displayName} size={64} />
          <Identity person={person} />
        </div>
        <div className="flex items-center gap-2.5">
          <Button onClick={() => setTask('edit')}>{t('编辑')}</Button>
          <PrivacyLevelMenu level={person.privacyLevel} disabled={setLevel.isPending} onSelect={(level) => setLevel.mutate({ id: person.id, level })} />
          <Menu>
            <Tooltip content={t('更多操作')}>
              <MenuTrigger asChild>
                <Button aria-label={t('更多操作')}>
                  {t('更多')}
                  <ChevronDown className="icon-12" aria-hidden />
                </Button>
              </MenuTrigger>
            </Tooltip>
            <MenuContent align="end">
              <MenuItem onSelect={() => setTask('merge')}>{t('合并其他人物…')}</MenuItem>
              <MenuSeparator />
              <MenuItem destructive onSelect={() => setTask('delete')}>
                {t('删除…')}
              </MenuItem>
            </MenuContent>
          </Menu>
          {setLevel.isPending ? <Spinner /> : null}
        </div>
      </div>
      {setLevel.error ? <InlineError error={personErrorText(setLevel.error)} /> : null}
      {task === 'edit' ? <PersonEditor person={person} onClose={finish} /> : null}
      {task === 'merge' ? <MergePicker person={person} onClose={finish} /> : null}
      {task === 'delete' ? (
        <ConfirmWrite
          destructive
          title={t('删除「{0}」的档案？', person.displayName)}
          description={
            memoryCount
              ? t('档案连同它的修改记录与合并记录会被删除，无法恢复。关联的 {0} 条记忆会保留，只是不再关联到这个人。Amai 之后不会自己再用这个名称建立档案。', memoryCount)
              : t('档案连同它的修改记录与合并记录会被删除，无法恢复。记忆不受影响。Amai 之后不会自己再用这个名称建立档案。')
          }
          confirmLabel={t('删除')}
          method={PeopleService.method.deletePerson}
          input={{ id: person.id }}
          onClose={finish}
          onDone={onDeleted}
        />
      ) : null}
    </Card>
  )
}

function Identity({ person }: { person: PersonRecord }) {
  const subtitle = personSubtitle(person)
  const reasons = protectionReasons(person)
  return (
    <div className="flex min-w-0 flex-col gap-1 wrap-anywhere">
      <h1 className="text-display font-semibold select-text">{person.displayName}</h1>
      {subtitle ? <p className="text-muted-foreground">{subtitle}</p> : null}
      {person.aliases.length > 0 ? <p className="text-callout text-muted-foreground select-text">{t('又名 {0}', listNames(person.aliases))}</p> : null}
      {reasons.length > 0 ? (
        <p className="mt-px flex items-baseline gap-[5px] text-caption text-faint-foreground" title={t('Amai 不会自动改写或删除这份档案。')}>
          <Lock className="icon-9" strokeWidth={3} aria-hidden />
          {t('受你的保护（{0}）', listNames(reasons))}
        </p>
      ) : null}
    </div>
  )
}
