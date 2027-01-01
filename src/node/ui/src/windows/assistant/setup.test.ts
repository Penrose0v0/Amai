import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { expect, test } from 'vitest'
import { AgentStateSchema, AgentStatus, BackendLogin } from '@/gen/amai/node/v1/agent_pb'
import { ConversationSchema } from '@/gen/amai/node/v1/assistant_pb'
import { agentLabel, setupOf } from './setup'

const agent = (state: MessageInitShape<typeof AgentStateSchema>) => create(AgentStateSchema, state)
const settings = (login: BackendLogin, installed = true) => ({ defaultBackend: 'claude', backends: [{ name: 'claude', installed, login }] })

test.each([
  ['nothing is known yet', undefined, undefined],
  ['none is chosen', agent({ status: AgentStatus.NOT_SET_UP }), { kind: 'not set up' }],
  ['it is disabled', agent({ status: AgentStatus.DISABLED, settings: settings(BackendLogin.OWN) }), { kind: 'disabled' }],
  ['the backend is not installed', agent({ status: AgentStatus.CONNECTED, settings: settings(BackendLogin.OWN, false) }), { kind: 'backend', backend: 'claude' }],
  ['the backend is not signed in', agent({ status: AgentStatus.CONNECTED, settings: settings(BackendLogin.NONE) }), { kind: 'backend', backend: 'claude' }],
  ['signing in shows only when it is used', agent({ status: AgentStatus.CONNECTED, settings: settings(BackendLogin.UNSPECIFIED) }), undefined],
  ['it has never been reached', agent({ status: AgentStatus.CONNECTING }), undefined],
  ['it cannot be reached right now', agent({ status: AgentStatus.OFFLINE, settings: settings(BackendLogin.SHARED) }), undefined],
  ['it has to be paired again', agent({ status: AgentStatus.NEEDS_PAIRING }), undefined],
] as const)('when %s', (_, state, setup) => {
  expect(setupOf(state)).toEqual(setup)
})

test('who answers: the backend of this conversation, otherwise the default one, and where it runs', () => {
  const remote = agent({ place: 'Demo Studio', settings: settings(BackendLogin.OWN) })
  expect(agentLabel(remote, undefined)).toBe('Claude Code · Demo Studio')
  expect(agentLabel(remote, create(ConversationSchema, { backend: 'codex' }))).toBe('Codex · Demo Studio')
  expect(agentLabel(agent({ local: true, place: 'Demo Studio' }), undefined)).toBe('这台 Mac')
})
