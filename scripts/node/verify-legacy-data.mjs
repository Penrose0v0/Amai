#!/usr/bin/env node
//
// 只有 v0.2 的记忆、还没有迁移过的 Mac 上打开应用：不接管也不改动那些文件，也不记录；说明要先用 v0.3 迁移，并给出下载的入口。
// v0.2 只有 macOS 版，Windows 上没有这种情形。
//
// 只检查测试实例，记忆是合成的（用法与要求同 verify-instance.mjs）：
//   scripts/node/verify-legacy-data.mjs ".build/node-test/Amai Test release.app"
//
import { execFileSync } from 'node:child_process'
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join, resolve } from 'node:path'

import { Installation } from './installation.mjs'
import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, same, step, until } from './report.mjs'

if (process.platform !== 'darwin' || process.argv.length !== 3) {
  console.error('usage (on macOS): verify-legacy-data.mjs <app>')
  process.exit(2)
}
const installed = new Installation(resolve(process.argv[2]))
const memory = join(homedir(), `.amai-${installed.variant}`, 'memory')
if (!installed.isTest || existsSync(installed.data) || existsSync(memory)) {
  console.error(installed.isTest ? `✗ ${installed.data} or ${memory} already exists` : `✗ ${process.argv[2]} is not a test instance`)
  process.exit(2)
}

const { HubFailure, HubPhase, IssueAction, IssueKind, NodeService, RecordingState } = await contract('amai/node/v1/node_pb')
const text = '# General\n\n- A synthetic memory written by version 0.2.\n'
let app
try {
  step(`starting ${installed.name} ${installed.version} with the files of version 0.2 and no database`)
  mkdirSync(memory, { recursive: true })
  writeFileSync(join(memory, 'general.md'), text)
  installed.forgetPreferences()
  execFileSync('defaults', ['write', installed.identifier, 'amai.onboardingCompleted', '-bool', 'true'])
  execFileSync('defaults', ['write', installed.identifier, 'amai.captureIntent', 'paused'])
  app = new InstanceClient(installed.data)
  const node = app.client(NodeService)
  installed.launch('--background')
  await app.look()

  let status
  const isRefused = async () => {
    status = (await node.getStatus({})).status
    return status.hub?.phase === HubPhase.FAILED
  }
  check(await until(isRefused, 30_000), 'the Hub does not take over the data', HubPhase[status.hub?.phase])
  same('the reason is known', HubFailure[status.hub.failure], 'LEGACY_DATA')
  const issues = status.issues.map(({ kind, actions }) => [IssueKind[kind], ...actions.map((action) => IssueAction[action])])
  same('the menu leads to the downloads', issues, [['HUB_PROCESS', 'OPEN_DOWNLOADS']])
  const { recording } = await node.setRecording({ recording: true })
  same('recording does not start', RecordingState[recording?.state], 'PAUSED')
  await app.open('main')
  const main = async () => (await app.look()).windows.find(({ page }) => page === 'main')
  check(await until(async () => (await main())?.content?.text > 0), 'the main window says what to do')

  step('quitting')
  await app.quit()
  check(await until(() => installed.running().length === 0, 40_000), 'the app and its Hub are gone')
  same('the files are as they were', [readdirSync(memory), readFileSync(join(memory, 'general.md'), 'utf8')], [['general.md'], text])
} catch (error) {
  fail(error.message)
  await app?.quit().catch(() => {})
  await until(() => installed.running().length === 0)
} finally {
  installed.erase()
}
finish(`${installed.name} ${installed.version} leaves the data of version 0.2 alone`)
