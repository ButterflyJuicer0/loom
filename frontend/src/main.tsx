import { StrictMode } from 'react'
import { createRoot } from 'react-dom/client'
import './fonts.css'
import './index.css'
import './tailwind.css'
import App from './App.tsx'
import { registerWorker } from './push'
import { fitToKeyboard } from './viewport'
// The working day as numbers a theme can draw (`--workday-*`).
import './workday'

fitToKeyboard()
registerWorker()

createRoot(document.getElementById('root')!).render(
  <StrictMode>
    <App />
  </StrictMode>,
)
