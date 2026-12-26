/** Amai 自己的一个文件夹：名称、说明，以及在系统的文件管理器里打开它。 */
import { useMutation } from '@tanstack/react-query'
import type { ReactNode } from 'react'
import { FormContent, FormRow } from '@/components/form'
import { InlineError } from '@/components/states'
import { Button } from '@/components/ui/button'
import { NodeService, type Folder } from '@/gen/amai/node/v1/node_pb'
import { t } from '@/lib/i18n'
import { rpcMutation } from '@/lib/rpc'

export function FolderRow({ label, description, folder }: { label: string; description?: ReactNode; folder: Folder }) {
  const reveal = useMutation(rpcMutation(NodeService.method.revealFolder))
  return (
    <>
      <FormRow label={label} description={description}>
        <Button aria-label={`${t('在访达中显示')}: ${label}`} disabled={reveal.isPending} onClick={() => reveal.mutate({ folder })}>
          {t('在访达中显示')}
        </Button>
      </FormRow>
      {reveal.isError ? (
        <FormContent>
          <InlineError error={reveal.error} />
        </FormContent>
      ) : null}
    </>
  )
}
