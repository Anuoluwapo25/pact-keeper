import { formatUnits } from 'viem'

// ---------------------------------------------------------------- formatting

export const priceAt = (tick: number) => 1.0001 ** tick

/** Human number with sensible precision: 1,234.5 · 12.34 · 0.001234 */
export function fmtNum(n: number, maxSig = 4): string {
  if (!Number.isFinite(n)) return '—'
  if (n === 0) return '0'
  const abs = Math.abs(n)
  if (abs >= 1_000_000) return n.toLocaleString('en-US', { notation: 'compact', maximumFractionDigits: 2 })
  if (abs >= 1000) return n.toLocaleString('en-US', { maximumFractionDigits: 0 })
  if (abs >= 1) return n.toLocaleString('en-US', { maximumFractionDigits: 2 })
  return n.toLocaleString('en-US', { maximumSignificantDigits: maxSig })
}

export const toNum = (x: bigint) => Number(formatUnits(x, 18))
export const fmtToken = (x: bigint) => fmtNum(toNum(x))
export const shortAddr = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`

export function fmtDuration(s: number): string {
  if (s <= 0) return '0s'
  const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60
  if (d) return `${d}d ${h}h`
  if (h) return `${h}h ${m}m`
  if (m) return `${m}m ${sec.toString().padStart(2, '0')}s`
  return `${sec}s`
}

/** Prices always with 4 significant digits (1.000, 1.030, 0.9704) so they line up and compare at a glance. */
export function fmtPrice(n: number): string {
  if (!Number.isFinite(n)) return '—'
  if (n >= 10000 || n < 0.0001) return fmtNum(n)
  return n.toPrecision(4)
}

const TOKEN_COLORS = [
  { bg: '#e6ecff', fg: '#2a46b8' },
  { bg: '#e3f4ec', fg: '#17704a' },
  { bg: '#fff0dc', fg: '#9a5400' },
  { bg: '#f1e8ff', fg: '#6a3cb5' },
]

/** Stable colour per token, picked from a small palette (symbols ending in different letters never clash). */
export function tokenColor(symbol: string) {
  return TOKEN_COLORS[(symbol.charCodeAt(symbol.length - 1) || 0) % TOKEN_COLORS.length]
}
