import { QueryClientProvider } from '@tanstack/react-query'
import { fireEvent, render, screen, waitFor } from '@testing-library/react'
import { createRouterTransport } from '@connectrpc/connect'
import { expect, test } from 'vitest'
import { setBackend } from '@/lib/backend'
import { createQueryClient } from '@/lib/query-client'
import { ObservationImage } from './observation-image'

/** 一张画面，问原因时得到 `reason()`。 */
function show(reason: () => string | null) {
  setBackend({ imageUrl: (target) => `image/${target}`, imageFailure: () => Promise.resolve(reason()), transport: createRouterTransport(() => undefined) })
  const client = createQueryClient()
  render(
    <QueryClientProvider client={client}>
      <ObservationImage id="obs" maxHeight={360} alt="画面" fallback={(issue) => <p>{issue}</p>} />
    </QueryClientProvider>,
  )
  // 重新连上时 changes.ts 做的事。
  const reconnect = () => client.invalidateQueries({ predicate: ({ state }) => state.status === 'error' })
  return { reconnect }
}

const fail = () => fireEvent.error(screen.getByRole('img'))

test('an image that could not be fetched is shown once the hub is back', async () => {
  let reason: string | null = null
  const { reconnect } = show(() => reason)
  fail()
  expect(await screen.findByText('unavailable')).toBeInTheDocument()
  await reconnect()
  expect(screen.getByText('unavailable')).toBeInTheDocument()
  reason = 'stored'
  await reconnect()
  expect(await screen.findByRole('img')).toHaveAttribute('src', 'image/obs?max_height=360')
})

test('an image the page cannot draw is not tried over and over', async () => {
  const { reconnect } = show(() => 'stored')
  fail()
  expect(await screen.findByText('unavailable')).toBeInTheDocument()
  await reconnect()
  await waitFor(() => expect(screen.queryByRole('img')).not.toBeInTheDocument())
})

test('says why there is no image', async () => {
  show(() => 'withheld')
  fail()
  expect(await screen.findByText('withheld')).toBeInTheDocument()
})
