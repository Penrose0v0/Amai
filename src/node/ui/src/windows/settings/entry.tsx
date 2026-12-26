import { startWindow } from '@/lib/bootstrap'
import { SettingsWindow } from './settings-window'

void startWindow(SettingsWindow, { followsHub: true })
