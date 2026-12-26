import { PeopleService } from '@/gen/amai/v1/people_pb'
import type { MemoryRecord, PersonRecord } from '@/gen/amai/v1/records_pb'
import { t } from '@/lib/i18n'
import { ConfirmWrite } from './confirm-write'

/** 解除一条记忆与一个人的关联：人物页的右键菜单与记忆的详情里都可以做。 */
export function UnlinkMemory({ person, memory, onClose }: { person: PersonRecord; memory: MemoryRecord; onClose: () => void }) {
  return (
    <ConfirmWrite
      title={t('解除这条记忆与「{0}」的关联？', person.displayName)}
      description={t('记忆本身会保留，只是不再出现在「{0}」的页面上。Amai 之后不会自己再把它关联回去；你随时可以在这条记忆的详情里重新关联。', person.displayName)}
      confirmLabel={t('解除关联')}
      method={PeopleService.method.unlinkPersonMemory}
      input={{ personId: person.id, memoryId: memory.id }}
      onClose={onClose}
    />
  )
}
