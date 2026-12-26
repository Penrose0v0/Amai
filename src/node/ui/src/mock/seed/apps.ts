/** 示意图的版式：不同的应用画成明显不同的样子。 */
export type Look = 'code' | 'browser' | 'chat' | 'mail' | 'terminal' | 'notes' | 'canvas' | 'document' | 'none'

export interface SeedApp {
  name: string
  /** 真实、常见的标识：界面据此取应用名与图标。 */
  bundle: string
  look: Look
  dark: boolean
  accent: string
}

export const SEED_APPS = {
  xcode: { name: 'Xcode', bundle: 'com.apple.dt.Xcode', look: 'code', dark: false, accent: '#1E6FE0' },
  vscode: { name: 'Code', bundle: 'com.microsoft.VSCode', look: 'code', dark: true, accent: '#1C8AD6' },
  safari: { name: 'Safari', bundle: 'com.apple.Safari', look: 'browser', dark: false, accent: '#0A84FF' },
  slack: { name: 'Slack', bundle: 'com.tinyspeck.slackmacgap', look: 'chat', dark: false, accent: '#4A154B' },
  mail: { name: 'Mail', bundle: 'com.apple.mail', look: 'mail', dark: false, accent: '#2F7DE1' },
  terminal: { name: 'Terminal', bundle: 'com.apple.Terminal', look: 'terminal', dark: true, accent: '#33D17A' },
  notes: { name: 'Notes', bundle: 'com.apple.Notes', look: 'notes', dark: false, accent: '#F2C037' },
  figma: { name: 'Figma', bundle: 'com.figma.Desktop', look: 'canvas', dark: true, accent: '#A259FF' },
  preview: { name: 'Preview', bundle: 'com.apple.Preview', look: 'document', dark: false, accent: '#8E8E93' },
  finder: { name: 'Finder', bundle: 'com.apple.finder', look: 'none', dark: false, accent: '#8E8E93' },
} as const satisfies Record<string, SeedApp>

export type SeedAppKey = keyof typeof SEED_APPS

export function seedApp(bundle: string): SeedApp | undefined {
  return Object.values(SEED_APPS).find((app) => app.bundle === bundle)
}
