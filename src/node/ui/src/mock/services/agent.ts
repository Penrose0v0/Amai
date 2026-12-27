/** 助手用的 Amai Agent：只有面板用得到的部分。`amaiMock.agent.report({ … })` 改它此刻的状态。 */
import { create, type MessageInitShape } from '@bufbuild/protobuf'
import type { ServiceImpl } from '@connectrpc/connect'
import { type AgentService, type AgentState, AgentStateSchema, AgentStatus, BackendLogin } from '@/gen/amai/node/v1/agent_pb'
import { Cell } from '../cell'
import type { MockWorld } from '../world'

type Report = Partial<Extract<MessageInitShape<typeof AgentStateSchema>, { $typeName?: never }>>

const CONNECTED: Report = {
  status: AgentStatus.CONNECTED,
  enabled: true,
  place: 'Demo Studio',
  platformSupported: true,
  canInstall: true,
  settings: {
    version: '0.3.0',
    machine: 'Demo Studio',
    defaultBackend: 'claude',
    permissions: 'approve-reads',
    backends: [
      { name: 'claude', installed: true, login: BackendLogin.OWN },
      { name: 'codex', installed: true, login: BackendLogin.NONE },
      { name: 'pi' },
    ],
  },
}

export class MockAgent {
  readonly #reported: Cell<Report> = new Cell(CONNECTED)

  /** 给出的这几项，其余照旧。 */
  report(state: Report): void {
    this.#reported.set({ ...this.#reported.value, ...state })
  }

  async *watch(signal: AbortSignal): AsyncGenerator<AgentState> {
    for await (const state of this.#reported.watch(signal)) yield create(AgentStateSchema, state)
  }
}

export function agentService({ agent }: MockWorld): Partial<ServiceImpl<typeof AgentService>> {
  return {
    async *watchAgent(_, { signal }) {
      for await (const state of agent.watch(signal)) yield { state }
    },
    setAgentEnabled({ enabled }) {
      agent.report({ enabled, status: enabled ? AgentStatus.CONNECTED : AgentStatus.DISABLED })
      return {}
    },
    retryAgent() {
      agent.report({ status: AgentStatus.CONNECTED, statusProblem: undefined })
      return {}
    },
  }
}
