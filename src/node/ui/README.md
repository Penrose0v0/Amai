# Amai Node 的界面

macOS 与 Windows 共用的界面：React、TypeScript（严格模式）、Vite、Tailwind CSS、shadcn/ui 的写法（Radix UI 加自己的样式）。运行在 Tauri 的网页视图里，也能单独在浏览器里打开开发。界面只与本机的 Node 通信，不持有任何凭据；设计依据见 `docs/node-architecture.md` §4。

## 开始

```sh
npm ci                # Node.js 22 或 24；.npmrc 规定只装发布满 7 天的版本
npm run dev           # http://localhost:5173 ，模拟数据
npm run typecheck && npm run lint && npm test      # 或在仓库根目录运行 scripts/test.sh ui
npm run build         # 发布用的页面，写到 dist/
```

五个窗口各有一个入口：`index.html`（主窗口）、`settings.html`、`onboarding.html`、`assistant.html`、`pairing.html`。

### 三种数据来源

页面代码不区分，由 `lib/backend` 在启动时选定：

| 环境 | 何时使用 |
|---|---|
| 应用内 | 在 Tauri 里运行时。发布的构建只有这一种 |
| 模拟数据 | 开发构建的缺省。内容全部是合成的，可以修改与删除，刷新后复原 |
| 真的 Node | 启动 `amai-node-probe serve --origin http://localhost:5173`，再打开 `http://localhost:5173/index.html?node=http://127.0.0.1:<端口>#token=<令牌>`。令牌只存在 sessionStorage，刷新后还能用 |

模拟数据的查询参数：`lang`（zh-Hans、en、ja）、`region`（系统的地区与时制，例如 `GB-u-hc-h23`）、`platform`（macos、windows）、`theme`（light、dark）、`scale`（normal、empty、large）、`delay`（毫秒）、`offline=1`、`onboarding=1`、`remote=1`、`agent`（none、local、remote、disabled、connecting、offline、unpaired：Amai Agent 的状态）、`mock`（已有真 Node 的会话时仍用模拟数据）。例如 `http://localhost:5173/settings.html?lang=ja&theme=dark&platform=windows`。

控制台里的 `amaiMock` 用来制造界面自己造不出来的情况：`amaiMock.setReachable(false)` 断开 Hub，`amaiMock.navigate(窗口, 目的地)` 像菜单那样跳转，`amaiMock.report({ … })` 改 Node 报告的状态，`amaiMock.store` 是模拟 Hub 的全部内容。助手面板用 `amaiMock.assistant`：`summon()` 唤出、`look({ … })` 换正在看的窗口与选中的文字、`next({ … })` 决定下一个回答怎样给出（内容、用过的工具、停在哪里、怎样出错）、`request({ … })` 提出一项等待批准的操作。Amai Agent 与设备操控用 `amaiMock.agent`：`become(状态)` 换成上面 `agent` 的任何一种，`set({ … })` 改报告的状态，`refuse(…)` 让接下来的操作以给出的原因失败，`linkMemory({ … })` 改它与个人记忆的连接；配对用的地址写成 `unreachable`、`busy`、`expired` 等就得到相应的失败，正确的验证码是 `K7QM-3XPD`（`mock/services/agent.ts`）。测试里用同一个对象，见「测试」。

## 目录

```text
src/
├── windows/<窗口>/        # 每个窗口一个目录；entry.tsx 只负责启动
│   ├── main/              # frame.tsx 是框架与页面之间的接口；activity/ memories/ screen/ erase/ 各自独立
│   └── settings/pages/    # 设置的八页，一页一个文件
├── components/            # 几个窗口共用的组件
│   └── ui/                # 基础控件（按钮、菜单、对话框……）
├── lib/                   # 取数据、译文、格式、图像、键盘
├── locales/               # 译文
├── mock/                  # 模拟的 Hub 与 Node（只进开发构建）
├── gen/                   # 由契约生成，不手改：scripts/generate-node-protos.sh
├── styles/                # theme.css 是颜色、字号、尺寸的变量
└── test/                  # 测试的公共部分
```

- 只有一个窗口用的东西放在那个窗口的目录里；第二个窗口也要用时再移到 `components/` 或 `lib/`。
- 仓库的 `.gitignore` 会忽略名为 `memory`、`data`、`design`、`dist`、`target` 的目录：在这里新建目录不要用这些名字（记忆的目录叫 `memories`）。

## 加一个页面

**主窗口的页面**（`windows/main/{activity,memories,screen}`）经 `frame.tsx` 的接口与框架打交道：

```tsx
export default function ActivityPage() {
  const { keywords } = usePage()                      // 顶栏里提交的关键词；空字符串是浏览
  useDestination('activity', (to) => setDay(to.day))  // 从别处跳到这一页的某个位置，每次跳转只调用一次
  const { open, beginErase } = useMainWindow()        // 跳到别的页面；打开删除时间段的流程
  return (
    <InspectorLayout panel={selected ? <Inspector title={…} onClose={…}>…</Inspector> : null}>
      <PageActions><ToolbarButton icon={…} label={…} /></PageActions>
      <PageBar>…</PageBar>
      <PageScroll>…</PageScroll>
    </InspectorLayout>
  )
}
```

打开过的页面一直留着：切走时 effect 会清理，状态与滚动位置保留。所以订阅与计时都要写在 effect 里，并能重复开始与停止。

**设置的页面**是 `settings/pages/<页>.tsx` 的默认导出，用 `FormPage`、`FormSection`、`FormRow` 排版。

**新的窗口**：一个 HTML 入口、`windows/<名称>/entry.tsx`（调用 `startWindow`），并加进 `vite.config.ts` 的 `windows`。

## 取数据

```tsx
const day = useQuery(rpcQuery(ActivityService.method.listDayActivities, { day: '2026-12-04' }))
const people = useInfiniteQuery(rpcPagedQuery(PeopleService.method.listPeople, (pageToken) => ({ pageToken }), (page) => page.nextPageToken))
const confirm = useMutation(rpcMutation(MemoryService.method.confirmMemory))
useWatch(NodeService.method.watchNavigation, { window: Window.MAIN }, (message) => …)   // 服务端流，断开后自动重连
const status = useNodeStatus()                                                          // 采集、连接、权限
```

- **用 TanStack Query，不另设状态库**：要解决的是"同一份内容几处在用、什么时候重读、取消与重试"，它正好做这些；界面自己的状态用 `useState`。
- **不轮询，也不在写完之后逐个刷新**：Hub 的每次变更（包括自己刚写的）都会经 `StatusService/WatchChanges` 回来，`lib/changes.ts` 按种类让相关的查询失效。记忆生成的状态不在变更里，只在显示它的页面打开时按 10 秒左右读一次。
- **能调用哪些方法**以 `src/node/core/src/service/routes.rs` 为准。`amai.v1` 的 `Ask`、`PrepareTurn`、`ExportService`、`SessionService` 与配对的设备一侧要用 `amai.node.v1` 的对应方法。助手与配对确认两个窗口显示外来的内容，外壳再收紧一层（`src/node/app/src/bridge.rs` 的 `may_call`）；浏览器里的测试不经过它，这两个窗口用到新的方法时要一起加进去。
- **打开设置的某一页**：`openSettings(page)`（`lib/settings-window.ts`），从哪个窗口都一样。
- **错误**：文字统一用 `errorText(error)`。连不上 Hub 用 `isHubUnreachable(error)` 判断（Hub 自己说"现在不行"是同一个错误码），需要重新配对用 `needsPairing(error)`；具体原因在 `useNodeStatus()?.hub`。一时连不上或超时，查询会先自己再试两次，不到一秒就报错；之后连上 Hub 时没读到的会自动补读（`lib/changes.ts`），页面不用管。等下去也不会好的几种（Hub 起不来、要重新配对、版本不兼容）由主窗口整个说明（`windows/main/hub-standstill.tsx`），各页也不用管。
- 契约里的 64 位整数是 `bigint`：消息不能直接 `JSON.stringify`。

**图像**用 `<ObservationImage>`（列表）与 `<Screenshot>`（详情，可放大），高度取 `IMAGE_HEIGHT` 里的一档，让同一张图的地址相同。浏览器负责排队、解码与回收，页面负责不多要：

- 列表只渲染看得见的那些行（屏幕记录页的 `record-scroll.tsx`）。滚得很快时用 `HoldImages` 让新出现的图像先等着：WebKit 里已经发出的请求收不回来，全部取完才轮到正在看的那几张。
- 没有画面时显示 `fallback`，按位置选 `ImageIssueTile`、`ImageIssueLabel` 或 `ImageIssueMessage`；画面外面的框（可以点开、读取时占住位置）经 `frame` 给出，没有画面时就不会留一个空框。
- 用户删除内容之后 `forgetImages()` 换掉全部地址，已经取过的也不再显示。

## 文字

以中文原文为键，写错或参数个数不对通不过类型检查：

```tsx
t('已显示全部 {0} 条结果', count)
```

1. 先在 `locales/zh-Hans.json` 里找有没有现成的：它从 macOS 版的译文导出（`npm run strings`），不手改。
2. 没有时加到 `locales/ui/<页面>.json`，英文、日文都要写：`"重新读取": { "en": "Reload", "ja": "再読み込み" }`。
3. 提到访达、菜单栏、系统设置、⌘ 这类只属于 macOS 的说法时，在 `locales/windows.json` 里给出 Windows 上的三种语言。测试会列出漏掉的。
4. 英文里随数量变的词写在 `locales/plural.json`：`{0} {0:file|files}`。

日期、数量、大小、相对时间用 `lib/format.ts`，不自己拼：语言是界面的，次序、12 或 24 小时制与分组跟随系统的地区（`formatLocale()`）。等级、分类、应用的名称用 `lib/privacy.ts`、`lib/memory-categories.ts`、`lib/apps.ts`。用了 `memo` 的组件要自己调用 `useLocale()`，否则切换语言时不会更新。

## 样子

- 颜色、字号、圆角只用 `styles/theme.css` 里的名称（`bg-card`、`text-callout`、`rounded-row`……），不写色值，也不用 `dark:`：深浅色由变量决定。
- 两个系统的差异优先用变量表达；非得改排版时用 `windows:` 变体。
- 观感与 macOS 版一致：克制、紧凑、靠留白分组。卡片不嵌套、不加阴影；一个区域里最多一个 `primary` 按钮。
- 图标用 lucide，大小写成 `icon-14`。
- 助手面板例外：总是深色，页面没有不透明的底，后面的材质（玻璃、亚克力或一块底色）由外壳放好。

| 组件 | 内容 |
|---|---|
| `components/ui/*` | `Button`、`Input` `Textarea` `DateTimeInput`、`Switch` `Checkbox` `RadioGroup`、`Menu*` `ContextMenu*` `Popover*` `Select`、`Dialog*` `ConfirmDialog`、`Segmented`、`Spinner` `Progress` `Tooltip` |
| `layout` | `PageScroll` `PageBar`（同宽、同边距）、`GroupHeading` `MinorHeading`、尺寸 `LAYOUT` |
| `card`、`list` | `Card` `CardHeader` `CardColumns`；`SelectableRow` `DisclosureLine` `TagChip` `FactList` `FactRow` `Highlighted` |
| `form` | `FormPage` `FormSection` `FormRow` `FormContent` |
| `states` | `LoadingState` `EmptyState` `ErrorState`（整块）；`InlineError` `QuietNotice`（一行） |
| `inspector`、`toolbar`、`tab-strip` | 主窗口的检查器、顶栏按钮与搜索框、一排文字标签 |
| `privacy` | `PrivacyBadge` `PrivacyLevelMenu` `PrivacyBasis` `PrivacyLegend` `PrivacyTopicExamples` |
| `app-icon`、`observation-image`、`external-link`、`markdown` | 应用图标与名称、画面、外部链接、不可信的 Markdown（公式只在助手的回答里排版） |

页面里没有 `<a href>` 与原始 HTML：外部链接用 `ExternalLink`（交给 Node 打开），Markdown 用 `<Markdown>`（不渲染 HTML、不加载图片；助手的回答另外显示用路径写的图片，见 `answer.tsx`）。这两条由 ESLint 检查。

**键盘与读屏**：所有操作都能用键盘完成，焦点样式不要去掉；只有图标的按钮要有 `aria-label`；`useArrowKeys`、`useCommandKey` 处理窗口级的按键，对话框与菜单打开时自动让开；只有文字、又可能长到要滚动的一块加上 `ref={scrollableByKeyboard}`，方向键才滚得动。用鼠标选页面、标签时焦点不动（与 macOS 相同），方向键因此仍然归页面的内容。空、读取中、失败是三种不同的状态，读不出来时不能让用户以为数据没了。

## 测试

- **单元与组件测试**（Vitest、jsdom）放在被测文件旁边（`*.test.ts(x)`）。组件测试从 `renderWithMock(<Page />, { scale: 'empty' })` 开始，用真的查询与变更路径，"现在"固定在 2026-12-04 18:00（东京）。它返回的 `world` 是模拟的 Hub 与 Node：

  ```tsx
  const { user, world } = await renderWithMock(<StatusPage />)
  world.fail(ObservationService.method.eraseRange, new ConnectError('', Code.Internal))   // 只让这一个调用失败；world.recover(…) 恢复
  world.setReachable(false)                                                               // 断开 Hub，所有调用一起失败
  world.adjust(StatusService.method.getStatus, (reply) => { … })                          // 改一改回答，制造少见的取值
  ```

  jsdom 没有排版：依赖尺寸的（虚拟列表、滚动、宽度变化）在浏览器里测，或像 `screen-page.test.tsx` 那样给滚动区域一个假的大小。
- **浏览器里的测试**（Playwright，Chromium 与 WebKit）在 `e2e/`，跑开发构建与模拟数据：

  ```sh
  PLAYWRIGHT_BROWSERS_PATH=<缓存目录> npx playwright install chromium webkit   # 第一次
  PLAYWRIGHT_BROWSERS_PATH=<缓存目录> npm run e2e
  ```

  - 从 `e2e/app.ts` 引入 `test`，用 `open('index.html', { lang: 'ja' })` 打开窗口：时间已经固定，页面在过程中报的任何错误都算失败。
  - `appearance.spec.ts` 走三种语言、深浅色、两个平台与最小的窗口，检查有没有内容被挤出去（`expectNoHorizontalOverflow`），每一步在 `test-results/` 留一张截图。改了界面之后自己看一遍。
  - `accessibility.spec.ts` 用 axe 检查每个窗口、每一页与主要的对话框，对比度在浅色与深色里各查一遍：新的一页或对话框加进去。
  - 几个工作目录同时跑时各用各的端口：`AMAI_UI_PORT=5181 npm run e2e`。同一个工作目录里已经开着 `npm run preview` 时先停掉它，Vite 不允许同一个项目开两个。
- **连着真的 Node 与 Hub 的测试**在 `e2e-node/`：每个测试启动 `amai-node-probe serve`（合成的屏幕，其余都是正式代码），它再启动并监管一个真的 `amai-hub`。
  界面与后端各自的测试都通过、合起来却不对的问题在这里发现：

  ```sh
  cargo build --manifest-path src/node/Cargo.toml -p amai-node-probe
  (cd src/hub && go build -o <临时目录>/amai-hub ./cmd/amai-hub)
  # 助手的测试要真的 Amai Agent 与它的模拟执行层，不调用模型；三项没有给全时跳过。它的检出里先运行一次 make e2e，装好 ACPX。
  (cd <amai-agent> && go build -o <临时目录> ./cmd/amai-agent ./cmd/mock-acp)
  export AMAI_AGENT_BIN=<临时目录>/amai-agent AMAI_AGENT_MOCK=<临时目录>/mock-acp AMAI_AGENT_RUNTIME=<amai-agent>/.amai-agent/e2e/runtime
  AMAI_NODE_PROBE=<probe> AMAI_HUB_BIN=<临时目录>/amai-hub PLAYWRIGHT_BROWSERS_PATH=<缓存目录> npm run e2e:node
  ```

  从 `e2e-node/node.ts` 引入 `test`：`node` 是一个第一次打开的应用，`startNode({ record: true, name })` 再启动一台设备。
  在 Windows 上命令相同，用系统里的 Edge（与 WebView2 同一个内核），不必下载浏览器，不需要登录桌面。
- 测试与截图只用合成数据。
