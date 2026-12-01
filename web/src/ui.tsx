import { useState, type KeyboardEvent, type MouseEvent, type ReactNode } from 'react'
import { fmtNum, fmtPrice, shortAddr, tokenColor } from './format'
import type { Market } from './lib/market'
import { useTheme, type ThemePref } from './lib/theme'

// ---------------------------------------------------------------- primitives

export function Logo() {
  return (
    <svg width="24" height="24" viewBox="0 0 32 32" aria-hidden="true">
      <rect width="32" height="32" rx="8" fill="currentColor" />
      <path d="M10 22V10h7a4 4 0 0 1 0 8h-7" fill="none" stroke="var(--logo-ink)" strokeWidth="3" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  )
}

export function TokenIcon({ symbol, size = 20 }: { symbol: string; size?: number }) {
  const c = tokenColor(symbol)
  return (
    <span
      className="token-icon"
      style={{ width: size, height: size, fontSize: Math.max(9, size * 0.44), background: c.bg, color: c.fg }}
      aria-hidden="true"
    >
      {TOKEN_GLYPH[symbol.toUpperCase()] ?? (symbol.replace(/^TK/, '') || symbol).replace(/^W(?=[A-Z]{3})/, '').slice(0, 1)}
    </span>
  )
}

const TOKEN_GLYPH: Record<string, string> = { USDC: '$', USDT: '$', DAI: '◈', WETH: 'Ξ', ETH: 'Ξ', WBTC: '₿' }

export function PairIcon({ a, b, size = 32 }: { a: string; b: string; size?: number }) {
  return (
    <span className="pair-icon" style={{ height: size }}>
      <TokenIcon symbol={a} size={size} />
      <TokenIcon symbol={b} size={size} />
    </span>
  )
}

export type Tone = 'neutral' | 'positive' | 'warning' | 'negative'

export function Badge({ tone = 'neutral', children }: { tone?: Tone; children: ReactNode }) {
  return (
    <span className={`badge badge-${tone}`}>
      <span className="badge-dot" />
      {children}
    </span>
  )
}

export function Card({ title, action, children, className = '', id }: { title?: string; action?: ReactNode; children: ReactNode; className?: string; id?: string }) {
  return (
    <section className={`card ${className}`} id={id}>
      {(title || action) && (
        <header className="card-head">
          {title && <h2>{title}</h2>}
          {action}
        </header>
      )}
      {children}
    </section>
  )
}

export function Row({ label, children, hint }: { label: ReactNode; children: ReactNode; hint?: ReactNode }) {
  return (
    <div className="kv">
      <dt>{label}{hint && <span className="kv-hint">{hint}</span>}</dt>
      <dd>{children}</dd>
    </div>
  )
}

export function CopyAddress({ address, href }: { address: string; href: string }) {
  const [copied, setCopied] = useState(false)
  return (
    <span className="addr">
      <a href={href} target="_blank" rel="noreferrer" className="mono">{shortAddr(address)}</a>
      <button
        type="button"
        className="icon-btn"
        aria-label={copied ? 'Address copied' : 'Copy address'}
        onClick={() => {
          navigator.clipboard?.writeText(address).then(() => {
            setCopied(true)
            setTimeout(() => setCopied(false), 1200)
          }).catch(() => {})
        }}
      >
        {copied ? (
          <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M3 8.5l3 3 7-7" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
        ) : (
          <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><rect x="5" y="5" width="8" height="8" rx="1.5" fill="none" stroke="currentColor" strokeWidth="1.4" /><path d="M3 10.5V4a1 1 0 0 1 1-1h6.5" fill="none" stroke="currentColor" strokeWidth="1.4" strokeLinecap="round" /></svg>
        )}
      </button>
      <span className="sr-only" role="status">{copied ? 'Address copied' : ''}</span>
    </span>
  )
}

/** Tabs in the WAI-ARIA pattern: only the selected tab is in the tab order, and the arrow keys, Home and End select
 *  and focus another. Tab `x` controls the `TabPanel` with the same `id` and value `x`. */
export function Tabs<T extends string>({ id, label, value, options, onChange, page }: {
  id: string
  label: string
  value: T
  /** `countLabel` says what `count` counts, for screen readers: "2 pending". */
  options: { value: T; label: string; count?: number; countLabel?: string }[]
  onChange: (v: T) => void
  /** The large page-level style. */
  page?: boolean
}) {
  const item = page ? 'ptab' : 'tab'
  const onKeyDown = (e: KeyboardEvent) => {
    const i = options.findIndex((o) => o.value === value)
    const n = options.length
    const j = { ArrowRight: (i + 1) % n, ArrowLeft: (i + n - 1) % n, Home: 0, End: n - 1 }[e.key]
    if (j === undefined) return
    e.preventDefault()
    onChange(options[j].value)
    document.getElementById(`${id}-tab-${options[j].value}`)?.focus()
  }
  return (
    <div className={page ? 'ptabs' : 'tabs'} role="tablist" aria-label={label} onKeyDown={onKeyDown}>
      {options.map((o) => {
        const on = value === o.value
        return (
          <button
            key={o.value}
            id={`${id}-tab-${o.value}`}
            type="button"
            role="tab"
            aria-selected={on}
            aria-controls={on ? `${id}-panel-${o.value}` : undefined}
            tabIndex={on ? 0 : -1}
            className={on ? `${item} active` : item}
            onClick={() => onChange(o.value)}
          >
            {o.label}
            {o.count ? <><span className="ptab-count" aria-hidden="true">{o.count}</span><span className="sr-only">, {o.count} {o.countLabel}</span></> : null}
          </button>
        )
      })}
    </div>
  )
}

export function TabPanel({ id, value, className, children }: { id: string; value: string; className?: string; children: ReactNode }) {
  return (
    <div id={`${id}-panel-${value}`} role="tabpanel" aria-labelledby={`${id}-tab-${value}`} tabIndex={0} className={className}>
      {children}
    </div>
  )
}

/** Amount field in the familiar swap-box style: big number on the left, token on the right, balance below. */
export function TokenInput({
  label,
  symbol,
  value,
  onChange,
  balance,
  onMax,
  disabled,
}: {
  label: string
  symbol: string
  value: string
  onChange: (v: string) => void
  balance?: number
  onMax?: () => void
  disabled?: boolean
}) {
  return (
    <label className={`token-input ${disabled ? 'disabled' : ''}`}>
      <span className="token-input-label">{label}</span>
      <span className="token-input-main">
        <input
          inputMode="decimal"
          placeholder="0"
          value={value}
          disabled={disabled}
          onChange={(e) => {
            const v = e.target.value.replace(',', '.')
            if (/^\d*\.?\d*$/.test(v)) onChange(v)
          }}
        />
        <span className="token-chip">
          <TokenIcon symbol={symbol} size={20} />
          {symbol}
        </span>
      </span>
      {balance !== undefined && (
        <span className="token-input-foot">
          Balance {fmtNum(balance)}
          {onMax && balance > 0 && (
            <button type="button" className="text-btn" onClick={onMax}>Max</button>
          )}
        </span>
      )}
    </label>
  )
}

export function Progress({ value, tone = 'neutral', label }: { value: number; tone?: Tone; label: string }) {
  return (
    <div className={`progress progress-${tone}`} role="progressbar" aria-label={label} aria-valuenow={Math.min(100, Math.round(value * 100))} aria-valuemin={0} aria-valuemax={100}>
      <div style={{ width: `${Math.min(100, Math.max(0, value * 100))}%` }} />
    </div>
  )
}

/** Price axis with the vault's range shaded and the current price marked. */
/** Price axis with the vault's range shaded and the current price marked. Prices come from `market`, so the axis
 *  runs from low to high in the quote currency (ticks are mirrored when the market quotes token0 per token1). */
export function RangeChart({ tick: rawTick, lower: rawLower, upper: rawUpper, market }: { tick: number; lower: number; upper: number; market: Market }) {
  const m = market.invert ? -1 : 1
  const tick = rawTick * m
  const lower = Math.min(rawLower * m, rawUpper * m)
  const upper = Math.max(rawLower * m, rawUpper * m)
  const priceAt = (t: number) => market.price(t * m)
  const quote = `${market.quote} per ${market.base}`
  const W = 640, H = 150, padX = 24, baseY = 112
  const width = upper - lower
  const span = Math.max(width * 2.2, Math.abs(tick - (lower + upper) / 2) * 2 + width * 1.2)
  const mid = (Math.min(lower, tick) + Math.max(upper, tick)) / 2
  const lo = mid - span / 2, hi = mid + span / 2
  const x = (t: number) => padX + ((t - lo) / (hi - lo)) * (W - padX * 2)
  const inRange = tick >= lower && tick < upper
  const ticks = Array.from({ length: 5 }, (_, i) => lo + ((hi - lo) * (i + 0.5)) / 5)
  const priceX = Math.min(W - padX, Math.max(padX, x(tick)))
  const labelAnchor = priceX > W - 110 ? 'end' : priceX < 110 ? 'start' : 'middle'

  return (
    <svg className="range-chart" viewBox={`0 0 ${W} ${H}`} role="img" aria-label={`Range ${fmtPrice(priceAt(lower))} to ${fmtPrice(priceAt(upper))} ${quote}. Current price ${fmtPrice(priceAt(tick))}.`}>
      <rect x={x(lower)} y={28} width={x(upper) - x(lower)} height={baseY - 28} className="rc-range" />
      <line x1={x(lower)} x2={x(lower)} y1={28} y2={baseY} className="rc-edge" />
      <line x1={x(upper)} x2={x(upper)} y1={28} y2={baseY} className="rc-edge" />
      <line x1={padX} x2={W - padX} y1={baseY} y2={baseY} className="rc-axis" />
      {ticks.map((t) => (
        <g key={t}>
          <line x1={x(t)} x2={x(t)} y1={baseY} y2={baseY + 4} className="rc-axis" />
          <text x={x(t)} y={baseY + 18} textAnchor="middle" className="rc-tick">{fmtPrice(priceAt(t))}</text>
        </g>
      ))}
      <line x1={priceX} x2={priceX} y1={18} y2={baseY} className={inRange ? 'rc-price' : 'rc-price out'} />
      <circle cx={priceX} cy={18} r={3.5} className={inRange ? 'rc-dot' : 'rc-dot out'} />
      <text x={priceX + (labelAnchor === 'start' ? 8 : labelAnchor === 'end' ? -8 : 0)} y={labelAnchor === 'middle' ? 10 : 22} textAnchor={labelAnchor} className="rc-label">
        Current {fmtPrice(priceAt(tick))}
      </text>
      <text x={(x(lower) + x(upper)) / 2} y={H - 4} textAnchor="middle" className="rc-caption">Vault range</text>
    </svg>
  )
}

// ---------------------------------------------------------------- additions for v2

/** Deterministic avatar for an address: two hues from the address bytes. Not an identity claim. */
export function Avatar({ address, size = 24 }: { address: string; size?: number }) {
  const h1 = parseInt(address.slice(2, 6), 16) % 360
  const h2 = (h1 + 40 + (parseInt(address.slice(6, 8), 16) % 140)) % 360
  return (
    <span
      className="avatar"
      aria-hidden="true"
      style={{ width: size, height: size, background: `linear-gradient(135deg, hsl(${h1} 62% 56%), hsl(${h2} 58% 46%))` }}
    />
  )
}

export function Tag({ kind, children }: { kind: 'onchain' | 'self' | 'demo'; children?: ReactNode }) {
  const label = children ?? (kind === 'onchain' ? 'On-chain' : kind === 'self' ? 'Self-reported' : 'Demo only')
  return <span className={`tag tag-${kind}`}>{label}</span>
}

export function Empty({ title, children, action }: { title: string; children?: ReactNode; action?: ReactNode }) {
  return (
    <div className="empty">
      <strong>{title}</strong>
      {children && <p>{children}</p>}
      {action}
    </div>
  )
}

/** A failed read from useLoad. Before any data arrived: the error and a retry. With data on screen: one quiet line, so
 *  a failed refresh never hides what is there. */
export function ReadError({ what, load }: { what: string; load: { data?: unknown; error?: string; readAt?: number; reload: () => void } }) {
  if (!load.error) return null
  // The button goes away with the error, so keep keyboard focus on the page rather than let it drop to the body.
  const retry = (e: MouseEvent<HTMLButtonElement>) => {
    const main = e.currentTarget.closest('main')
    load.reload()
    main?.focus({ preventScroll: true })
  }
  if (load.data === undefined) {
    return (
      <div className="notice notice-error" role="alert">
        <span>Couldn’t load {what}. {load.error}</span>
        <button type="button" className="btn btn-secondary btn-sm" onClick={retry}>Try again</button>
      </div>
    )
  }
  return (
    <p className="fine" title={load.error}>
      Couldn’t refresh {what}. Showing what was read at {new Date(load.readAt ?? 0).toLocaleTimeString()}.{' '}
      <button type="button" className="text-btn" onClick={retry}>Try again</button>
    </p>
  )
}

/** A loading placeholder that screen readers read as "Loading {what}…". */
export function Loading({ what, className }: { what: string; className: string }) {
  return (
    <div className={`sk ${className}`} role="status">
      <span className="sr-only">Loading {what}…</span>
    </div>
  )
}

export function Stat({ label, value, sub }: { label: ReactNode; value: ReactNode; sub?: ReactNode }) {
  return (
    <div className="figure">
      <span className="figure-label">{label}</span>
      <span className="figure-value">{value}</span>
      {sub && <span className="figure-sub">{sub}</span>}
    </div>
  )
}

export function Check({ ok, children }: { ok: boolean; children: ReactNode }) {
  return (
    <li className={ok ? 'ok' : 'fail'}>
      <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true">
        {ok
          ? <path d="M3 8.5l3 3 7-7" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
          : <path d="M4 4l8 8M12 4l-8 8" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" />}
      </svg>
      {children}
    </li>
  )
}

// ---------------------------------------------------------------- icons (24px grid, stroke)

const ICONS: Record<string, ReactNode> = {
  sun: <><circle cx="12" cy="12" r="4" /><path d="M12 2.5v2M12 19.5v2M4.6 4.6l1.4 1.4M18 18l1.4 1.4M2.5 12h2M19.5 12h2M4.6 19.4 6 18M18 6l1.4-1.4" /></>,
  moon: <path d="M20 14.5A8 8 0 1 1 9.5 4a6.5 6.5 0 0 0 10.5 10.5Z" />,
  monitor: <><rect x="3" y="4" width="18" height="12" rx="2" /><path d="M8 20h8M12 16v4" /></>,
  users: <><circle cx="9" cy="8" r="3.2" /><path d="M3.5 19c.6-3.2 2.9-5 5.5-5s4.9 1.8 5.5 5" /><path d="M15.5 5.2a3 3 0 0 1 0 5.6M17.5 14.4c1.6.6 2.7 2.1 3 4.6" /></>,
  sliders: <><path d="M4 7h10M18 7h2M4 17h4M12 17h8" /><circle cx="16" cy="7" r="2" /><circle cx="10" cy="17" r="2" /></>,
  vote: <><rect x="4" y="11" width="16" height="9" rx="2" /><path d="M8 11V6.5A1.5 1.5 0 0 1 9.5 5h5A1.5 1.5 0 0 1 16 6.5V11" /><path d="m9.5 8 1.6 1.5L14.5 6.5" /></>,
  exit: <><path d="M14 4h4a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2h-4" /><path d="M10 16l4-4-4-4M14 12H4" /></>,
  lock: <><rect x="5" y="10.5" width="14" height="9.5" rx="2" /><path d="M8 10.5V8a4 4 0 0 1 8 0v2.5" /></>,
  shield: <><path d="M12 3.5 5 6v5.5c0 4.2 2.9 7.6 7 9 4.1-1.4 7-4.8 7-9V6z" /><path d="m9 12 2 2 4-4" /></>,
  pool: <><path d="M3 15c2 0 2-1.5 4.5-1.5S10 15 12 15s2-1.5 4.5-1.5S19 15 21 15" /><path d="M3 19c2 0 2-1.5 4.5-1.5S10 19 12 19s2-1.5 4.5-1.5S19 19 21 19" /><path d="M12 4v7M9 8l3 3 3-3" /></>,
  clock: <><circle cx="12" cy="12" r="8" /><path d="M12 7.5V12l3 2" /></>,
  layers: <><path d="m12 4 8 4-8 4-8-4z" /><path d="m4 12 8 4 8-4M4 16l8 4 8-4" /></>,
  bolt: <path d="M13 3 5 13.5h6L10 21l8-10.5h-6z" />,
  user: <><circle cx="12" cy="8.5" r="3.5" /><path d="M5 20c.8-3.6 3.6-5.5 7-5.5s6.2 1.9 7 5.5" /></>,
  eye: <><path d="M2.5 12S6 5.5 12 5.5 21.5 12 21.5 12 18 18.5 12 18.5 2.5 12 2.5 12z" /><circle cx="12" cy="12" r="2.8" /></>,
  arrow: <path d="M5 12h14M13 6l6 6-6 6" />,
}

export function Icon({ name, size = 20 }: { name: keyof typeof ICONS | string; size?: number }) {
  return (
    <svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      {ICONS[name]}
    </svg>
  )
}

const THEME_NEXT: Record<ThemePref, ThemePref> = { system: 'light', light: 'dark', dark: 'system' }
const THEME_ICON: Record<ThemePref, string> = { system: 'monitor', light: 'sun', dark: 'moon' }
const THEME_LABEL: Record<ThemePref, string> = { system: 'System theme', light: 'Light theme', dark: 'Dark theme' }

/** Cycles system → light → dark. */
export function ThemeToggle({ className }: { className?: string }) {
  const [pref, setPref] = useTheme()
  const label = `${THEME_LABEL[pref]} (switch to ${THEME_LABEL[THEME_NEXT[pref]].toLowerCase()})`
  return (
    <button type="button" className={`theme-toggle${className ? ` ${className}` : ''}`} onClick={() => setPref(THEME_NEXT[pref])} aria-label={label} title={label}>
      <Icon name={THEME_ICON[pref]} size={17} />
    </button>
  )
}
