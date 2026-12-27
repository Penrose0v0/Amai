import { startWindow } from '@/lib/bootstrap'
import { AssistantWindow } from './assistant-window'
import './assistant.css'

void startWindow(AssistantWindow, { followsHub: false })
