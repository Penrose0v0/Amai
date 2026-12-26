/**
 * 取数据的唯一入口：契约里的方法描述加上请求，交给 TanStack Query。
 *
 *   const day = useQuery(rpcQuery(ActivityService.method.listDayActivities, { day }))
 *   const erase = useMutation(rpcMutation(ObservationService.method.eraseRange))
 *
 * 缓存键由服务、方法与请求内容组成；`invalidate` 按服务或方法让相关的查询重读。Hub 上的变更由 changes.ts 统一处理，
 * 页面不用自己轮询。
 */
import {
  create,
  toJson,
  type DescMessage,
  type DescMethodUnary,
  type DescService,
  type JsonValue,
  type MessageInitShape,
  type MessageShape,
} from '@bufbuild/protobuf'
import { infiniteQueryOptions, mutationOptions, queryOptions, type QueryClient, type QueryKey } from '@tanstack/react-query'
import { backend } from './backend'

interface CallOptions {
  signal?: AbortSignal
  timeoutMs?: number
}

/** 调用一个方法。失败时抛出 ConnectError（errors.ts 给出说明文字）。 */
export async function call<I extends DescMessage, O extends DescMessage>(
  method: DescMethodUnary<I, O>,
  input: MessageInitShape<I>,
  options: CallOptions = {},
): Promise<MessageShape<O>> {
  const response = await backend().transport.unary(method, options.signal, options.timeoutMs, undefined, input)
  return response.message
}

function key<I extends DescMessage, O extends DescMessage>(method: DescMethodUnary<I, O>, input: MessageInitShape<I>, kind = 'one') {
  // 消息里有 bigint，不能直接做键；契约的 JSON 写法稳定，也不含缺省值。
  const request: JsonValue = toJson(method.input, create(method.input, input))
  return [method.parent.typeName, method.name, kind, request] as const
}

export function rpcQuery<I extends DescMessage, O extends DescMessage>(method: DescMethodUnary<I, O>, input: MessageInitShape<I>) {
  return queryOptions({
    queryKey: key(method, input),
    queryFn: ({ signal }) => call(method, input, { signal }),
  })
}

/** 按 `page_token` 一页一页读的方法。`nextPageToken` 从一页里取出下一页的标记。 */
export function rpcPagedQuery<I extends DescMessage, O extends DescMessage>(
  method: DescMethodUnary<I, O>,
  input: (pageToken: string) => MessageInitShape<I>,
  nextPageToken: (page: MessageShape<O>) => string,
) {
  return infiniteQueryOptions({
    queryKey: key(method, input(''), 'pages'),
    queryFn: ({ signal, pageParam }) => call(method, input(pageParam), { signal }),
    initialPageParam: '',
    getNextPageParam: (page: MessageShape<O>) => nextPageToken(page) || undefined,
  })
}

export function rpcMutation<I extends DescMessage, O extends DescMessage>(method: DescMethodUnary<I, O>) {
  return mutationOptions({
    mutationKey: [method.parent.typeName, method.name],
    mutationFn: (input: MessageInitShape<I>) => call(method, input),
  })
}

/** 一个服务的全部方法，或其中一个方法。 */
export type QueryScope = DescService | DescMethodUnary

export function scopeKey(scope: QueryScope): QueryKey {
  return scope.kind === 'service' ? [scope.typeName] : [scope.parent.typeName, scope.name]
}

/** 让这些范围里的查询失效：正在显示的立即重读，其余的下次用到时重读。 */
export async function invalidate(client: QueryClient, ...scopes: readonly QueryScope[]): Promise<void> {
  await Promise.all(scopes.map((scope) => client.invalidateQueries({ queryKey: scopeKey(scope) })))
}
