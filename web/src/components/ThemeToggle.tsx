import { useEffect, useState } from 'react'
import './theme-toggle.css'

const NEXT = { system: 'light', light: 'dark', dark: 'system' } as const
type Preference = keyof typeof NEXT
const ICON = {
  system: <><rect x="3" y="4" width="18" height="12" rx="2" /><path d="M8 20h8M12 16v4" /></>,
  light: <><circle cx="12" cy="12" r="4" /><path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.5 1.5m11 11L19 19M5 19l1.5-1.5m11-11L19 5" /></>,
  dark: <path d="M20 14.5A8 8 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5Z" />,
}

function preference(value: string | null | undefined): Preference {
  return value === 'light' || value === 'dark' ? value : 'system'
}

function applyTheme(pref: Preference) {
  const root = document.documentElement
  const systemDark = matchMedia('(prefers-color-scheme: dark)').matches
  const theme = pref === 'system' ? (systemDark ? 'dark' : 'light') : pref
  root.dataset.themePref = pref
  if (root.dataset.theme === theme) return
  root.classList.add('switching-theme')
  root.dataset.theme = theme
  root.style.colorScheme = theme
  // Commit the palette together before restoring transitions on individual controls.
  getComputedStyle(root).getPropertyValue('color')
  requestAnimationFrame(() => root.classList.remove('switching-theme'))
}

export function ThemeToggle() {
  const [pref, setPref] = useState(() => preference(document.documentElement.dataset.themePref))

  useEffect(() => {
    const media = matchMedia('(prefers-color-scheme: dark)')
    const syncSystem = () => applyTheme(preference(document.documentElement.dataset.themePref))
    const syncStorage = (event: StorageEvent) => {
      if (event.key !== null && event.key !== 'pact-theme') return
      try {
        const saved = preference(localStorage.getItem('pact-theme'))
        applyTheme(saved)
        setPref(saved)
      } catch { /* Keep the in-session choice when storage is blocked. */ }
    }
    syncSystem()
    media.addEventListener('change', syncSystem)
    window.addEventListener('storage', syncStorage)
    return () => {
      media.removeEventListener('change', syncSystem)
      window.removeEventListener('storage', syncStorage)
    }
  }, [])

  const next = NEXT[pref]
  function cycle() {
    applyTheme(next)
    setPref(next)
    try {
      if (next === 'system') localStorage.removeItem('pact-theme')
      else localStorage.setItem('pact-theme', next)
    } catch { /* The in-session choice still follows navigation. */ }
  }

  const label = `Theme: ${pref}. Switch to ${next} theme.`
  return (
    <button type="button" className="theme-toggle" onClick={cycle} aria-label={label} title={label}>
      <svg width="19" height="19" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">{ICON[pref]}</svg>
    </button>
  )
}
