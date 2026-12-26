//
// 放进测试实例的合成数据：一份 v0.3.0 写下的库，和 amai-node-probe（src/node/probe）造出的屏幕记录。各个检查脚本共用。
//
import { execFileSync } from 'node:child_process'
import { mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { fileURLToPath } from 'node:url'
import { gunzipSync } from 'node:zlib'

const LIBRARY = join(dirname(fileURLToPath(import.meta.url)), '../../src/node/macos/Tests/AmaiBenchmarkTests/Fixtures/frozen-v0.3-store/amai.sqlite.gz')

/** 冻结的库里有活动、笔记与屏幕记录的那一天。 */
export const LIBRARY_DAY = '2026-12-17'

/** 在应用第一次启动之前放好冻结的库，它的 Hub 会接手。返回库文件的路径。 */
export function addLibrary({ data }) {
  const folder = join(data, process.platform === 'win32' ? 'host' : 'store')
  const file = join(folder, 'amai.sqlite')
  mkdirSync(folder, { recursive: true })
  writeFileSync(file, gunzipSync(readFileSync(LIBRARY)))
  const library = new DatabaseSync(file)
  // v0.3 的应用建库时写下的标记，冻结的库里没有：没有它时会被当成 v0.2 的数据。
  library.exec("INSERT INTO cursor (name, position, updated_at) VALUES ('memory.truth.database', 1797465600, 1797465600)")
  library.close()
  return file
}

/**
 * 造出的一段屏幕记录：`tag` 写在内容里，`base` 是第一批的时间（Unix 秒，每批晚一秒），每 `images` 个窗口有一张图。
 * 同样的参数造出的总是同样的内容。
 */
const described = ({ tag, base, images }, through) => ['--tag', tag, '--base', `${base}`, '--images-every', `${images}`, '--through', `${through}`]

/** 应用没有在运行时，往它的发件箱里写 `count` 批，下次启动时送给它的 Hub。用的是同一份封装与发件箱。 */
export function addRecords({ data }, probe, records, count) {
  mkdirSync(data, { recursive: true })
  const nowhere = { address: '127.0.0.1:9', fingerprint: '0'.repeat(64) }
  writeFileSync(join(data, 'connection.json'), JSON.stringify(nowhere))
  execFileSync(probe, ['run', '--dir', data, ...described(records, count), '--interval-ms', '0', '--no-wait'], { stdio: ['ignore', 'ignore', 'inherit'] })
  for (const name of ['connection.json', 'identity.json', 'progress', 'images.jsonl']) rmSync(join(data, name), { force: true })
}

/** Hub 应当有的样子：每批一项，里面是各个窗口的标题、文字与有没有图。 */
export function expectedRecords(probe, records, count) {
  return execFileSync(probe, ['expect', ...described(records, count)], { encoding: 'utf8', maxBuffer: 1 << 26 }).trim().split('\n').map(JSON.parse)
}
