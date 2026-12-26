#!/usr/bin/env node
//
// 检查 Windows 的应用内升级：装上旧版本，让它从本机的地址取到新版本，升级，看数据与选择有没有留下。在 Windows 上运行，要先登录到
// 桌面，可以从 SSH 里。应用会在桌面上请用户确认，两次都要有人按"更新"。
//
//   node scripts\node\verify-update-windows.mjs <旧版本的安装包> <新版本的安装包>
//
// 两个安装包属于同一个测试变体，用同一对一次性的密钥、同一个本机地址打出来（各个环境变量见 bundle-windows.mjs 的开头）：
//   node src\node\app\bundle\windows\node_modules\@tauri-apps\cli\tauri.js signer generate --ci -w <私钥文件>
//   AMAI_VARIANT=test-<名字>   AMAI_UPDATE_URL=http://127.0.0.1:<端口>
//   AMAI_UPDATE_PUBLIC_KEY=<私钥文件.pub 的内容>   TAURI_SIGNING_PRIVATE_KEY=<私钥文件>
// 新版本先把版本号改大（src\node\Cargo.toml、Cargo.lock 与 Hub 的），后打包：同一个目录里的 latest.json 要是它的。
//
// 依次检查：
//   - 安装包在路上被改过时不安装：应用照常运行，说明没有成功；
//   - 正常的升级：应用先收尾、退出，装好之后自己重新打开，版本是新的，数据、暂停与登录启动都还在。
// 结束时卸载并清理。
//
import { createHash } from 'node:crypto'
import { readFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { basename, dirname, join } from 'node:path'

import { InstanceClient, contract } from './instance-client.mjs'
import { check, fail, finish, same, step, until } from './report.mjs'
import { Setup } from './windows-setup.mjs'

if (process.platform !== 'win32' || process.argv.length !== 4) {
  console.error('usage, on Windows: verify-update-windows.mjs <older setup.exe> <newer setup.exe>')
  process.exit(2)
}
const [older, newer] = process.argv.slice(2).map((path) => new Setup(path))
const feed = JSON.parse(readFileSync(join(dirname(newer.path), 'latest.json'), 'utf8'))
const { hostname, port } = new URL(feed.platforms['windows-x86_64'].url)
if (older.name !== newer.name || feed.version !== newer.version || hostname !== '127.0.0.1') {
  console.error('✗ the two installers and latest.json do not belong together')
  process.exit(2)
}
if (older.isInstalled) {
  console.error(`✗ ${older.name} is already installed; uninstall it first`)
  process.exit(2)
}
const { NodeService, RecordingState } = await contract('amai/node/v1/node_pb')
const { NoteService } = await contract('amai/v1/note_pb')
const { PrivacyLevel } = await contract('amai/v1/common_pb')

let isTampered = true
const server = createServer((request, response) => {
  const name = decodeURIComponent(request.url.slice(1))
  if (name === 'latest.json') return void response.end(JSON.stringify(feed))
  if (name !== basename(newer.path)) return void response.writeHead(404).end()
  const content = readFileSync(newer.path)
  if (isTampered) content[content.length - 1] ^= 1
  response.end(content)
})
await new Promise((resolve, reject) => server.once('error', reject).listen(Number(port), hostname, resolve))

let installed
try {
  await verify()
} catch (error) {
  fail(error.message)
} finally {
  server.close()
  await newer.erase(installed)
}
finish(`${older.name} updates itself from ${older.version} to ${newer.version}`)

async function verify() {
  step(`${older.name} ${older.version}`)
  same('the installer finished', older.install(), 0)
  installed = older.installation
  const app = new InstanceClient(installed.data)
  const node = app.client(NodeService)
  installed.launch('--background')
  await app.setUpPaused()
  await node.updatePreferences({ openAtLogin: true })
  const notes = app.client(NoteService)
  const scope = { scope: { case: 'category', value: 'general' } }
  const body = 'A note written before the update.'
  await notes.createNote({ scope, body, privacyLevel: PrivacyLevel.L0 })
  const { pid } = await app.look()
  const update = async () => (await node.getStatus({})).status.update
  check(await until(async () => (await update())?.availableVersion === newer.version, 60_000), `it finds ${newer.version}`)
  check((await update())?.canInstall, 'it can install it')

  step('an installer that was changed on the way')
  const program = () => createHash('sha256').update(readFileSync(join(older.directory, 'Amai.exe'))).digest('hex')
  const before = program()
  await accept(node)
  check(await until(async () => (await update()).failedVersion === newer.version, 180_000), 'it says that the update failed')
  check((await app.look()).pid === pid && program() === before && older.entry.DisplayVersion === older.version, 'nothing was replaced; the app keeps running')
  await node.dismissUpdateFailure({})
  const after = await update()
  check(!after.failedVersion && after.availableVersion === newer.version, 'the message can be dismissed and the update tried again')

  step(`updating to ${newer.version}`)
  isTampered = false
  await accept(node)
  let seen
  // 没有人回答的一段时间里，旧的在退出、安装程序在运行。
  const isNew = async () => {
    seen = await app.look().catch(() => seen)
    return seen && seen.pid !== pid
  }
  check(await until(isNew, 300_000), 'the app opens again by itself')
  const status = await app.connected()
  same('the app and its Hub are the new version', [status.appVersion, status.hub.hubVersion], [newer.version, newer.version])
  same('Windows lists the new version', newer.entry?.DisplayVersion, newer.version)
  check(!status.update?.failedVersion && !status.update?.availableVersion, 'there is nothing left to update')
  check(seen.windows.length === 0, 'no window opens', seen.windows.map(({ page }) => page).join(', '))
  check(!status.onboardingRequired && status.recording.state === RecordingState.PAUSED, 'it is still set up and paused')
  check((await notes.listNotes({ scope })).notes.some((note) => note.body === body), 'the note is still there')
  same('it still opens at login', newer.loginCommand, `"${join(newer.directory, 'Amai.exe')}" --background`)
  check(readFileSync(join(installed.data, 'logs/host.log'), 'utf8').includes('"msg":"hub stopped"'), 'the old Hub stopped cleanly')
  await app.quit()
}

/** 开始升级，等用户在桌面上确认。 */
async function accept(node) {
  console.log('    waiting for "Update" to be pressed in the dialog on the desktop')
  await node.installUpdate({})
}
