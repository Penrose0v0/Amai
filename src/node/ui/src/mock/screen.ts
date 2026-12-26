/**
 * 一张示意用的"截图"（1440×900 的 SVG）：标题栏、侧栏、与内容块一一对应的文字行，以及让不同应用一眼能分开的几块图形。
 * 只是示意，不追求像；行的位置就是内容块的坐标。
 */
import type { SeedApp } from './seed/apps'

const WIDTH = 1440
const HEIGHT = 900

export interface Box {
  x: number
  y: number
  width: number
  height: number
}

interface Layout {
  side: number
  toolbar: number
  lineX: number
  pitch: number
  size: number
  right: number
}

function layoutOf({ look }: SeedApp): Layout {
  const right = WIDTH - 48
  switch (look) {
    case 'code':
      return { side: 250, toolbar: 34, lineX: 314, pitch: 30, size: 15, right: WIDTH - 140 }
    case 'browser':
      return { side: 0, toolbar: 52, lineX: 150, pitch: 46, size: 18, right: 1290 }
    case 'chat':
      return { side: 260, toolbar: 52, lineX: 344, pitch: 54, size: 17, right }
    case 'mail':
      return { side: 330, toolbar: 0, lineX: 374, pitch: 46, size: 17, right }
    case 'terminal':
    case 'none':
      return { side: 0, toolbar: 0, lineX: 24, pitch: 30, size: 15, right }
    case 'notes':
      return { side: 240, toolbar: 0, lineX: 288, pitch: 44, size: 18, right }
    case 'canvas':
      return { side: 0, toolbar: 40, lineX: 28, pitch: 40, size: 14, right: 312 }
    case 'document':
      return { side: 190, toolbar: 0, lineX: 420, pitch: 44, size: 16, right: 1180 }
  }
}

function isMono({ look }: SeedApp): boolean {
  return look === 'code' || look === 'terminal'
}

/** 估计一段文字的宽度：全角字符一个字宽，其余约半个。只用来排版示意图与给出内容块的框。 */
function textWidth(text: string, size: number, mono: boolean): number {
  let units = 0
  for (const character of text) units += character.charCodeAt(0) >= 0x2e80 ? 1 : mono ? 0.61 : 0.53
  return units * size
}

/** 每一行文字在画面上的位置（0…1）。 */
export function lineBoxes(app: SeedApp, lines: readonly string[]): Box[] {
  const { toolbar, lineX, pitch, size, right } = layoutOf(app)
  return lines.map((line, index) => ({
    x: lineX / WIDTH,
    y: (44 + toolbar + 30 + index * pitch) / HEIGHT,
    width: Math.max(1, Math.min(textWidth(line, size, isMono(app)), right - lineX)) / WIDTH,
    height: (size * 1.2) / HEIGHT,
  }))
}

export function renderScreen(app: SeedApp, title: string | undefined, lines: readonly string[]): string {
  const { side, toolbar, lineX, pitch, size, right } = layoutOf(app)
  const { dark, accent, look } = app
  const mono = isMono(app)
  const top = 44 + toolbar
  const background = look === 'terminal' ? '#101214' : dark ? '#1E1F24' : '#FFFFFF'
  const chrome = dark ? '#2B2D33' : '#ECECEE'
  const panel = dark ? '#25262B' : '#F5F5F7'
  const ink = look === 'terminal' ? '#C8F5D4' : look === 'document' ? '#1D1D1F' : dark ? '#E4E6EB' : '#1D1D1F'
  const faint = dark ? '#5A5E69' : '#C4C6CC'
  const strong = dark ? '#E4E6EB' : '#55585F'

  const shapes: string[] = []
  const fill = (color: string, x: number, y: number, width: number, height: number, radius = 0, alpha = 1) => {
    const extra = (radius > 0 ? ` rx="${radius}"` : '') + (alpha < 1 ? ` opacity="${alpha}"` : '')
    shapes.push(`<rect x="${x}" y="${y}" width="${width}" height="${height}" fill="${color}"${extra}/>`)
  }
  const circle = (color: string, x: number, y: number, radius: number) => shapes.push(`<circle cx="${x}" cy="${y}" r="${radius}" fill="${color}"/>`)
  const rows = (count: number, draw: (row: number) => void) => {
    for (let row = 0; row < count; row += 1) draw(row)
  }

  fill(background, 0, 0, WIDTH, HEIGHT)
  switch (look) {
    case 'code':
      fill(panel, 0, 44, side, HEIGHT - 44)
      rows(16, (row) => fill(faint, 22 + (row % 3) * 14, 64 + row * 28, 110 + ((row * 37) % 90), 10, 5))
      fill(chrome, side, 44, WIDTH - side, toolbar)
      fill(background, side, 44, 230, toolbar)
      fill(accent, side, 44, 230, 2)
      rows(44, (row) => fill(faint, WIDTH - 112, top + 16 + row * 9, 26 + ((row * 53) % 62), 3, 0, 0.7))
      if (dark) fill(accent, 0, HEIGHT - 24, WIDTH, 24)
      break
    case 'browser': {
      fill(chrome, 0, 44, WIDTH, toolbar)
      fill(background, 300, 55, 840, 30, 8)
      fill(accent, 126, top + 26, 6, Math.max(lines.length, 1) * pitch - 10, 3, 0.35)
      const below = Math.min(top + 44 + lines.length * pitch, HEIGHT - 150)
      rows(3, (tile) => fill(tile === 1 ? accent : faint, 172 + tile * 300, below, 270, 120, 12, tile === 1 ? 0.3 : 0.45))
      break
    }
    case 'chat':
      fill(accent, 0, 44, side, HEIGHT - 44)
      rows(12, (row) => fill('#FFFFFF', 24, 80 + row * 34, 120 + ((row * 29) % 80), 10, 5, row === 3 ? 0.9 : 0.35))
      fill(chrome, side, 44, WIDTH - side, toolbar, 0, 0.6)
      rows(lines.length, (row) => fill(['#2EB67D', '#E01E5A', '#36C5F0', '#ECB22E'][row % 4]!, side + 28, top + 30 + row * pitch, 38, 38, 9))
      fill(panel, side + 28, HEIGHT - 86, WIDTH - side - 56, 58, 10)
      break
    case 'mail':
      fill(panel, 0, 44, side, HEIGHT - 44)
      fill(accent, 10, 138, side - 20, 78, 8, 0.2)
      rows(9, (row) => {
        fill(strong, 24, 68 + row * 84, 150 + ((row * 41) % 90), 11, 5, 0.7)
        fill(faint, 24, 90 + row * 84, 250, 8, 4)
        fill(faint, 24, 106 + row * 84, 200, 8, 4)
      })
      break
    case 'terminal':
      fill(accent, lineX, top + 30 + lines.length * pitch, 10, 18)
      break
    case 'notes':
      fill(panel, 0, 44, side, HEIGHT - 44)
      fill(accent, 0, 44, side, 6)
      rows(8, (row) => {
        fill(strong, 22, 76 + row * 62, 130 + ((row * 31) % 60), 11, 5, 0.6)
        fill(faint, 22, 96 + row * 62, 180, 8, 4)
      })
      break
    case 'canvas':
      fill(chrome, 0, 44, WIDTH, toolbar)
      fill(panel, 0, top, 330, HEIGHT - top)
      fill(panel, WIDTH - 260, top, 260, HEIGHT - top)
      rows(9, (row) => fill(faint, WIDTH - 236, top + 30 + row * 44, 90 + ((row * 47) % 110), 12, 6))
      // 画布上的一块"画板"：工具栏、侧栏、列表与一个同步状态的小圆点。
      fill('#FFFFFF', 420, top + 70, 680, 620, 18)
      fill('#1F2430', 420, top + 70, 680, 56, 18)
      fill('#EEF0F4', 444, top + 150, 170, 510, 10)
      rows(6, (row) => fill('#D5D8DF', 640, top + 160 + row * 60, 420 - ((row * 61) % 150), 18, 9))
      circle(accent, 1060, top + 98, 10)
      break
    case 'document':
      fill('#8E9097', 0, 44, WIDTH, HEIGHT - 44)
      fill('#7B7D84', 0, 44, side, HEIGHT - 44)
      rows(4, (page) => fill('#FFFFFF', 44, 74 + page * 150, 100, 130, 2, page === 2 ? 1 : 0.75))
      fill('#000000', 356, 70, 900, HEIGHT - 70, 0, 0.18)
      fill('#FFFFFF', 350, 64, 900, HEIGHT - 64)
      break
    case 'none':
      break
  }

  // 标题栏：红黄绿三个圆点与窗口标题。
  fill(chrome, 0, 0, WIDTH, 44)
  circle('#FF5F57', 24.5, 21.5, 6.5)
  circle('#FEBC2E', 46.5, 21.5, 6.5)
  circle('#28C840', 68.5, 21.5, 6.5)

  const text = (value: string, x: number, y: number, fontSize: number, color: string, limit: number, family: string) =>
    shapes.push(`<text x="${x}" y="${y + fontSize * 0.95}" font-size="${fontSize}" fill="${color}" font-family="${family}" xml:space="preserve">${escape(fit(value, fontSize, limit - x, family === MONO))}</text>`)
  if (title) text(title, 110, 13, 14, dark ? '#C9CCD3' : '#55585F', WIDTH - 40, SANS)
  lines.forEach((line, index) => {
    const y = top + 30 + index * pitch
    if (look === 'code') text(String(index + 1), side + 22, y, size, faint, lineX - 8, MONO)
    text(line, lineX, y, size, ink, right, mono ? MONO : SANS)
  })
  return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${WIDTH} ${HEIGHT}" width="${WIDTH}" height="${HEIGHT}">${shapes.join('')}</svg>`
}

const SANS = '-apple-system, Segoe UI, system-ui, sans-serif'
const MONO = 'ui-monospace, Menlo, Consolas, monospace'

/** 放不下的部分截掉。 */
function fit(text: string, size: number, width: number, mono: boolean): string {
  if (textWidth(text, size, mono) <= width) return text
  let used = 0
  let end = 0
  for (const character of text) {
    used += textWidth(character, size, mono)
    if (used > width) break
    end += character.length
  }
  return text.slice(0, end)
}

function escape(text: string): string {
  return text.replace(/[&<>"]/g, (character) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[character]!)
}

/** 应用图标：真的 Node 给出系统里的那个，这里用主色加首字母代替。没有画布的环境（单元测试）里没有图标。 */
export async function renderIcon(app: SeedApp): Promise<Uint8Array> {
  if (typeof OffscreenCanvas === 'undefined') return new Uint8Array()
  const canvas = new OffscreenCanvas(64, 64)
  const context = canvas.getContext('2d')!
  context.fillStyle = app.accent
  context.beginPath()
  context.roundRect(5, 5, 54, 54, 13)
  context.fill()
  context.fillStyle = '#FFFFFF'
  context.font = `600 32px ${SANS}`
  context.textAlign = 'center'
  context.textBaseline = 'middle'
  context.fillText(app.name.charAt(0), 32, 34)
  return new Uint8Array(await (await canvas.convertToBlob({ type: 'image/png' })).arrayBuffer())
}
