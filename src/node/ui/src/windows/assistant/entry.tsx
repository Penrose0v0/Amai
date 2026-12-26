import { startWindow } from '@/lib/bootstrap'
import { AssistantWindow } from './assistant-window'
import './assistant.css'

// 窗口后面垫着毛玻璃（macOS）或亚克力（Windows）时，外壳在地址里说明；没有说的按不透明画，不会透出桌面。
if (new URLSearchParams(location.search).get('material') === 'translucent') document.documentElement.dataset.material = 'translucent'

void startWindow(AssistantWindow, { followsHub: true })
