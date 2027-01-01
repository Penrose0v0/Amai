import { create, type MessageInitShape } from '@bufbuild/protobuf'
import { render, screen } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { expect, test } from 'vitest'
import { ToolCallSchema, ToolStatus } from '@/gen/amai/node/v1/assistant_pb'
import { ToolSteps } from './tool-steps'
import { describeTool } from './tool-text'

const tool = (init: MessageInitShape<typeof ToolCallSchema>) => create(ToolCallSchema, init)

test.each([
  ['mcp__amai__search_memory', { query: '跑步' }, '检索个人记忆：跑步'],
  ['mcp__amai__search_memory', {}, '检索个人记忆'],
  ['mcp__amai__get_memory', { category: 'work' }, '读取个人记忆：work'],
  ['mcp__amai__get_timeline', { date: '2026-12-03' }, '查看活动记录：2026-12-03'],
  ['mcp__amai__search_observations', { query: 'Lumen' }, '检索屏幕历史：Lumen'],
  ['mcp__amai__get_observation', { id: '1' }, '读取一条屏幕历史'],
  ['mcp__amai__get_evidence', {}, '查看记忆的依据'],
  ['mcp__amai__list_devices', {}, '查看可以操作的设备'],
  ['mcp__amai__get_current_context', { device: 'Studio' }, '读取「Studio」当前的窗口'],
  ['mcp__amai__get_current_screen', { device: 'Studio' }, '查看「Studio」的屏幕'],
  ['mcp__amai__open_on_device', { device: 'Studio', path: '', url: 'https://example.com', application: 'Safari' }, '在「Studio」上打开 https://example.com'],
  ['mcp__amai__run_command', { device: 'Studio', command: 'ls' }, '在「Studio」上运行 ls'],
  ['mcp__amai__control_screen', { device: 'Studio', action: 'double_click' }, '在「Studio」上双击'],
  ['mcp__amai__control_screen', { device: 'Studio', action: 'drag' }, '在「Studio」上drag'],
  ['mcp__amai__get_current_context', {}, '读取当前的窗口'],
  ['mcp__amai__get_current_screen', { device: '' }, '查看屏幕'],
  ['mcp__amai__open_on_device', { application: 'Safari' }, '打开 Safari'],
  ['mcp__amai__run_command', { command: 'ls' }, '运行 ls'],
  ['mcp__amai__control_screen', { action: 'click' }, '点击'],
  ['mcp__amai-agent__memory_search', { query: '端口' }, '检索 Agent 的记忆：端口'],
  ['mcp__amai-agent__memory_write', { text: '用 pnpm' }, '记住：用 pnpm'],
  ['mcp__amai-agent__memory_update', { text: '用 npm' }, '更新 Agent 的记忆：用 npm'],
  ['mcp__amai-agent__memory_delete', {}, '删除一条 Agent 的记忆'],
  ['mcp__amai-agent__session_history', {}, '查看以前的对话'],
] as const)('%s %j', (name, input, text) => {
  expect(describeTool(tool({ name, title: '原来的标题', input: { ...input } }))).toBe(text)
})

test('other tools keep the title given to them, or their name', () => {
  expect(describeTool(tool({ name: 'Bash', title: 'npm test' }))).toBe('npm test')
  expect(describeTool(tool({ name: 'Bash' }))).toBe('Bash')
})

const steps = (count: number) => Array.from({ length: count }, (_, index) => tool({ id: String(index + 1), title: `第 ${index + 1} 步`, status: ToolStatus.COMPLETED }))
const listed = () => screen.queryAllByRole('listitem').map(({ textContent }) => textContent)

test('the latest five while it runs, one line afterwards', async () => {
  const { rerender } = render(<ToolSteps tools={steps(7)} denied={[]} isRunning />)
  expect(screen.getByText('之前还有 2 步')).toBeInTheDocument()
  expect(listed()).toEqual(['第 3 步', '第 4 步', '第 5 步', '第 6 步', '第 7 步'])

  rerender(<ToolSteps tools={steps(7)} denied={['rm -rf build']} isRunning={false} />)
  expect(listed()).toEqual(['没有得到允许：rm -rf build'])
  await userEvent.click(screen.getByRole('button', { name: '用了 7 次工具', expanded: false }))
  expect(listed()).toHaveLength(8)
  await userEvent.click(screen.getByRole('button', { name: '用了 7 次工具', expanded: true }))
  expect(listed()).toHaveLength(1)
})

test('how each step went can be heard as well as seen', () => {
  render(
    <ToolSteps
      tools={[tool({ id: '1', title: '一', status: ToolStatus.COMPLETED }), tool({ id: '2', title: '二', status: ToolStatus.FAILED }), tool({ id: '3', title: '三', status: ToolStatus.PENDING })]}
      denied={[]}
      isRunning
    />,
  )
  expect(screen.getAllByRole('listitem').map((step) => step.querySelector('svg')?.getAttribute('aria-label'))).toEqual(['已完成', '没有完成', '正在执行'])
})

test('a step opens to its whole command and what came out', async () => {
  const user = userEvent.setup()
  const command = `cd project && ${'npm test -- --run '.repeat(20)}`
  render(<ToolSteps tools={[tool({ id: '1', title: command.slice(0, 80), detail: command, result: '3 failed', status: ToolStatus.COMPLETED })]} denied={[`rm -rf ${'很长的路径/'.repeat(30)}`]} isRunning />)
  const [step, denied] = screen.getAllByRole('button', { expanded: false })
  expect(screen.queryByText('3 failed')).not.toBeInTheDocument()
  await user.click(step!)
  expect(screen.getByText(command.trim())).toBeInTheDocument()
  expect(screen.getByText('3 failed')).toBeInTheDocument()
  await user.click(screen.getByRole('button', { name: '复制「输出」' }))
  expect(await screen.findByRole('button', { name: '已复制' })).toBeInTheDocument()
  await user.click(step!)
  expect(screen.queryByText('3 failed')).not.toBeInTheDocument()
  await user.click(denied!)
  expect(denied).toHaveAttribute('aria-expanded', 'true')
})
