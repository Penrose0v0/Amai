/** 这一天的总结与用户写的笔记，两者在契约里都是笔记：总结由 Amai 生成、只读。 */
import { AlignLeft, PencilLine, Plus } from 'lucide-react'
import { Card, CardHeader } from '@/components/card'
import { SelectableRow } from '@/components/list'
import { Markdown } from '@/components/markdown'
import { Button } from '@/components/ui/button'
import type { NoteRecord } from '@/gen/amai/v1/note_pb'
import { t } from '@/lib/i18n'
import { noteItem, type DayItem } from './day'

interface NotesProps {
  notes: readonly NoteRecord[]
  selected: DayItem | undefined
  /** 点一次打开详情，再点一次关闭。 */
  onToggle: (item: DayItem) => void
}

/** 一条总结一张卡片；没有总结时什么都不显示。 */
export function DayDigests({ notes, selected, onToggle }: NotesProps) {
  return notes.map((note) => {
    const item = noteItem(note.id)
    return (
      <Card key={note.id}>
        <SelectableRow compact selected={item === selected} data-item={item} aria-label={t('这一天的总结')} className="py-2.5" onClick={() => onToggle(item)}>
          <span className="mb-2 flex items-center gap-1.5 text-sub font-semibold text-muted-foreground">
            <AlignLeft className="icon-12" strokeWidth={2.5} aria-hidden />
            {t('这一天的总结')}
          </span>
          <Markdown interactive={false} className="leading-relaxed">
            {note.body.trim()}
          </Markdown>
        </SelectableRow>
      </Card>
    )
  })
}

export function DayNotes({ notes, selected, onToggle, onNew }: NotesProps & { onNew: () => void }) {
  return (
    <Card>
      <CardHeader title={t('笔记')} icon={PencilLine}>
        {/* 带图标的按钮以图标的底边为基线：往下挪一点，文字才与标题在同一条线上。 */}
        <Button variant="ghost" className="relative top-[2px]" onClick={onNew}>
          <Plus className="icon-13" aria-hidden />
          {t('新建笔记')}
        </Button>
      </CardHeader>
      {notes.length === 0 ? (
        <p className="px-2.5 pt-0.5 pb-2.5 text-callout text-muted-foreground">{t('这一天还没有笔记。笔记按你写下的原样保存，只有你能修改。')}</p>
      ) : (
        <ul>
          {notes.map((note) => {
            const item = noteItem(note.id)
            return (
              <li key={note.id}>
                <SelectableRow compact selected={item === selected} data-item={item} className="py-[9px]" onClick={() => onToggle(item)}>
                  <Markdown interactive={false}>{note.body.trim()}</Markdown>
                </SelectableRow>
              </li>
            )
          })}
        </ul>
      )}
    </Card>
  )
}
