#!/usr/bin/env node
//
// 把 Rust 的 Node（src/node/app）打成 Windows 的安装包，按用户安装，不需要管理员权限。在 Windows（x64、MSVC）上运行。
//
//   node scripts\node\bundle-windows.mjs [debug|release] [--hub <amai-hub.exe>] [--licenses <文件>]        缺省 debug
//
// 安装之后，%LOCALAPPDATA%\Programs\<名字> 里有：
//   Amai.exe                 外壳与核心；界面（src/node/ui/dist）编在里面
//   amai-hub.exe             Go Hub，由应用启动与监管
//   amai-mcp.exe             外部 Agent 以 stdio 启动的只读入口，在同一个目录里找 amai-hub.exe
//   ThirdPartyLicenses.txt   第三方软件的许可
//   uninstall.exe
// 数据在 %LOCALAPPDATA%\<名字>，升级与卸载都不碰。安装程序与 Tauri 缺省的不同之处见 src/node/app/bundle/windows/hooks.nsh。
//
// 变体（AMAI_VARIANT）编在 Amai.exe 里，与 macOS 的相同：
//   dev（缺省）      "Amai Dev"              → .build\node-dev
//   official         "Amai"                  → .build\node-official
//   test-<名字>      "Amai Test <名字>"      → .build\node-test
//
// 没有装 Go 的机器：在别的机器上编好 Hub、生成许可汇总，用两个选项给出。Hub 的编译命令见下面的 buildHub，汇总用
//   scripts/node/third-party-licenses.mjs --target x86_64-pc-windows-msvc --hub <amai-hub.exe> --out <文件>
//
// 代码签名（AMAI_SIGN_COMMAND）：一行命令，%1 是要签的文件，例如
//   signtool sign /sha1 <证书指纹> /fd sha256 /td sha256 /tr <时间戳服务> %1
// 没有给出时不签名：从网上下载之后第一次运行，SmartScreen 会说"Windows 已保护你的电脑"，要点"更多信息 → 仍要运行"；打开了智能应用
// 控制的电脑会直接拦下，没有放行的选项。
//
// 应用内升级：安装包另外用一对密钥签名，应用带着公钥，只安装对得上的。密钥用 `tauri signer generate` 生成，私钥丢了就再也不能升级
// 已经装出去的应用。
//   AMAI_UPDATE_PUBLIC_KEY                公钥。没有时应用只提示有新版本，请用户去下载页面
//   TAURI_SIGNING_PRIVATE_KEY(_PASSWORD)  私钥（内容或文件）与它的密码，只在这里用
//   AMAI_UPDATE_URL                       只用来测试：从本机的这个地址取新版本，而不是从 GitHub Releases
// 有公钥时一起写出 latest.json，与安装包传到同一个 Release。
//
// 工具：安装包由 Tauri CLI（bundle\windows\package.json 锁定版本）生成。它第一次运行时从 github.com/tauri-apps 下载 NSIS 3.13
// （zlib/libpng 许可）与 nsis_tauri_utils 0.6.1（MIT 或 Apache-2.0），核对校验和，放在 cargo 的 target\.tauri 里，不装到系统。
//
import { execFileSync, execSync } from 'node:child_process'
import { copyFileSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import { parseArgs } from 'node:util'

const TARGET = 'x86_64-pc-windows-msvc'
const RELEASES = 'https://github.com/Penrose0v0/Amai/releases'

const root = join(dirname(fileURLToPath(import.meta.url)), '../..')
const app = join(root, 'src/node/app')
const fail = (text, code = 1) => {
  console.error(`✗ ${text}`)
  process.exit(code)
}

const { positionals: [configuration = 'debug', ...rest], values: options } = parseArgs({
  allowPositionals: true, options: { hub: { type: 'string' }, licenses: { type: 'string' } },
})
if (!['debug', 'release'].includes(configuration) || rest.length > 0) {
  fail('usage: bundle-windows.mjs [debug|release] [--hub <amai-hub.exe>] [--licenses <file>]', 2)
}
if (process.platform !== 'win32' || process.arch !== 'x64') fail('build on 64-bit Windows', 2)

const version = /^version = "([^"]+)"$/m.exec(readFileSync(join(root, 'src/node/Cargo.toml'), 'utf8'))[1]
const variant = process.env.AMAI_VARIANT || 'dev'
const { name, identifier, folder } = describe(variant)
const updater = updates()
console.log(`→ ${name} ${version} (${variant}, ${configuration}${updater ? '' : ', without in-app updates'})`)

const output = join(root, '.build', folder)
const stage = join(output, '.new')
rmSync(stage, { recursive: true, force: true })
mkdirSync(stage, { recursive: true })
try {
  buildInterface()
  const programs = buildPrograms()
  collect(programs)
  const installer = pack(programs)
  console.log(`✓ ${installer}`)
  console.log(`  check it with: node scripts\\node\\verify-bundle-windows.mjs "${installer}"`)
} finally {
  rmSync(stage, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 })
}

/** 与 src/node/core/src/instance.rs 相同。 */
function describe(variant) {
  if (variant === 'official') return { name: 'Amai', identifier: 'com.amai.app', folder: 'node-official' }
  if (variant === 'dev') return { name: 'Amai Dev', identifier: 'com.amai.app.dev', folder: 'node-dev' }
  const test = /^test-([a-z0-9-]{1,24})$/.exec(variant)
  if (!test) fail(`AMAI_VARIANT must be dev, official or test-<name> (got "${variant}")`, 2)
  return { name: `Amai Test ${test[1]}`, identifier: `com.amai.app.${variant}`, folder: 'node-test' }
}

/** 应用里 `plugins.updater` 的内容，与安装包将要放在的地方。没有公钥时返回 null。 */
function updates() {
  const pubkey = process.env.AMAI_UPDATE_PUBLIC_KEY?.trim()
  if (!pubkey) return null
  if (!process.env.TAURI_SIGNING_PRIVATE_KEY) fail('AMAI_UPDATE_PUBLIC_KEY is set but TAURI_SIGNING_PRIVATE_KEY is not', 2)
  const local = process.env.AMAI_UPDATE_URL
  if (!local) {
    return { downloads: `${RELEASES}/download/v${version}`, config: { pubkey, endpoints: [`${RELEASES}/latest/download/latest.json`] } }
  }
  // 不加密的地址只能是本机，也只编进测试的变体。
  if (!/^http:\/\/127\.0\.0\.1:\d+$/.test(local) || !variant.startsWith('test-')) {
    fail('AMAI_UPDATE_URL is for test variants and must be http://127.0.0.1:<port>', 2)
  }
  return { downloads: local, config: { pubkey, endpoints: [`${local}/latest.json`], dangerousInsecureTransportProtocol: true } }
}

function run(command, args, { cwd = root, env = process.env } = {}) {
  execFileSync(command, args, { cwd, env, stdio: ['ignore', 'inherit', 'inherit'] })
}

/** npm 在 Windows 上是批处理文件，要经命令解释器运行。 */
function npm(args, cwd) {
  execSync(`npm ${args}`, { cwd, stdio: ['ignore', 'ignore', 'inherit'] })
}

function buildInterface() {
  console.log('→ building the interface')
  const ui = join(root, 'src/node/ui')
  if (!existsSync(join(ui, 'node_modules'))) npm('ci --no-audit --no-fund', ui)
  npm('run --silent build', ui)
  if (!existsSync(join(ui, 'dist/index.html'))) fail('the interface was not built')
}

/** 编译应用与 amai-mcp，返回它们所在的目录。 */
function buildPrograms() {
  console.log('→ building the programs')
  const flags = ['--locked', '--target', TARGET, '-p', 'amai-node-app', '-p', 'amai-mcp', '--bin', 'amai', '--bin', 'amai-mcp']
  if (configuration === 'release') flags.push('--release')
  run('cargo', ['build', ...flags], {
    cwd: join(root, 'src/node'),
    env: {
      ...process.env,
      AMAI_VARIANT: variant,
      // tauri-build 据此写进版本信息，应用据此决定能不能原地升级。
      TAURI_CONFIG: JSON.stringify(shared()),
      // C 运行时编进程序：刚装好的 Windows 上没有 VCRUNTIME140.dll。
      RUSTFLAGS: '-C target-feature=+crt-static',
      // 二进制里（panic 的位置）不留下构建机器的用户名与目录。
      CARGO_PROFILE_RELEASE_TRIM_PATHS: 'all',
    },
  })
  const { target_directory: target } = JSON.parse(
    execFileSync('cargo', ['metadata', '--format-version', '1', '--no-deps', '--locked'], { cwd: join(root, 'src/node'), encoding: 'utf8', maxBuffer: 1 << 26 }),
  )
  const programs = join(target, TARGET, configuration)
  // 打包工具按 mainBinaryName 找它；装好的文件名也照这个大小写。
  renameSync(join(programs, 'amai.exe'), join(programs, 'Amai.exe'))
  return programs
}

/** 编译时与打包时都要的配置。 */
function shared() {
  return {
    productName: name, mainBinaryName: 'Amai', version, identifier,
    bundle: { publisher: 'Amai', copyright: /^Copyright .*$/m.exec(readFileSync(join(root, 'LICENSE'), 'utf8'))[0] },
    ...(updater && { plugins: { updater: updater.config } }),
  }
}

/** 与应用一起安装的文件，照打包工具要求的名字放好。 */
function collect(programs) {
  const hub = join(stage, `amai-hub-${TARGET}.exe`)
  if (options.hub) copyFileSync(resolve(options.hub), hub)
  else buildHub(hub)
  const reported = execFileSync(hub, ['version'], { encoding: 'utf8' })
  if (reported.split(/\r?\n/)[0] !== `amai-hub ${version}` || reported.includes('test build')) {
    fail(`amai-hub must be a production build of ${version}; it reports: ${reported.trim()}`)
  }
  copyFileSync(join(programs, 'amai-mcp.exe'), join(stage, `amai-mcp-${TARGET}.exe`))
  const licenses = join(stage, 'ThirdPartyLicenses.txt')
  if (options.licenses) copyFileSync(resolve(options.licenses), licenses)
  else run(process.execPath, [join(root, 'scripts/node/third-party-licenses.mjs'), '--target', TARGET, '--hub', hub, '--out', licenses])
}

function buildHub(out) {
  console.log('→ building the Hub')
  const link = `-s -w -X github.com/Penrose0v0/Amai/src/hub/internal/app.Version=${version}`
  run('go', ['build', '-trimpath', '-ldflags', link, '-o', out, './cmd/amai-hub'], {
    cwd: join(root, 'src/hub'), env: { ...process.env, GOOS: 'windows', GOARCH: 'amd64', CGO_ENABLED: '0', GOFLAGS: '' },
  })
}

/** 生成安装包，放到输出目录，返回它的路径。 */
function pack(programs) {
  console.log('→ packing')
  const tools = join(app, 'bundle/windows')
  if (!existsSync(join(tools, 'node_modules'))) npm('ci --no-audit --no-fund', tools)
  const common = shared()
  const config = join(stage, 'tauri.conf.json')
  writeFileSync(config, JSON.stringify({
    ...common,
    bundle: {
      ...common.bundle,
      active: true,
      homepage: 'https://github.com/Penrose0v0/Amai',
      externalBin: [join(stage, 'amai-hub'), join(stage, 'amai-mcp')],
      resources: { [join(stage, 'ThirdPartyLicenses.txt')]: 'ThirdPartyLicenses.txt' },
      useLocalToolsDir: true,
      createUpdaterArtifacts: updater !== null,
      windows: {
        ...(process.env.AMAI_SIGN_COMMAND && { signCommand: process.env.AMAI_SIGN_COMMAND }),
        nsis: {
          installMode: 'currentUser',
          // 系统是其他语言时用第一个。
          languages: ['English', 'SimpChinese', 'Japanese'],
          installerIcon: 'icons/icon.ico',
          uninstallerIcon: 'icons/icon.ico',
          // 向导首尾两页左侧的图，164×314 的两倍：缩放过的屏幕上按比例拉伸。
          sidebarImage: 'bundle/windows/sidebar.bmp',
          installerHooks: 'bundle/windows/hooks.nsh',
          // 界面编译的目标（src/node/ui/vite.config.ts）。关掉了自动更新的电脑上可能更旧。
          minimumWebview2Version: '130.0.0.0',
          compression: configuration === 'release' ? 'lzma' : 'zlib',
        },
      },
    },
  }, null, 2))
  const debug = configuration === 'debug' ? ['--debug'] : []
  run(process.execPath, [join(tools, 'node_modules/@tauri-apps/cli/tauri.js'), 'bundle', '--ci', ...debug, '--target', TARGET, '--bundles', 'nsis', '--config', config], { cwd: app })

  const file = `${name}_${version}_x64-setup.exe`
  const made = join(programs, 'bundle/nsis', file)
  const installer = join(output, file)
  copyFileSync(made, installer)
  if (updater) {
    writeFileSync(join(output, 'latest.json'), `${JSON.stringify({
      version, pub_date: new Date().toISOString(),
      platforms: { 'windows-x86_64': { signature: readFileSync(`${made}.sig`, 'utf8'), url: `${updater.downloads}/${encodeURIComponent(file)}` } },
    }, null, 2)}\n`)
  }
  return installer
}
