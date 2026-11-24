import { useState, type ReactNode } from 'react'
import { fmtPrice, fmtToken, priceAt, shortAddr, tokenColor } from './format'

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
      {(symbol.replace(/^TK/, '') || symbol).slice(0, size < 24 ? 1 : 2)}
    </span>
  )
}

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

export function Card({ title, action, children, className = '' }: { title?: string; action?: ReactNode; children: ReactNode; className?: string }) {
  return (
    <section className={`card ${className}`}>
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
        aria-label="Copy address"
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
    </span>
  )
}

export function Tabs<T extends string>({ value, options, onChange }: { value: T; options: { value: T; label: string }[]; onChange: (v: T) => void }) {
  return (
    <div className="tabs" role="tablist">
      {options.map((o) => (
        <button
          key={o.value}
          type="button"
          role="tab"
          aria-selected={value === o.value}
          className={value === o.value ? 'tab active' : 'tab'}
          onClick={() => onChange(o.value)}
        >
          {o.label}
        </button>
      ))}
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
  balance?: bigint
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
          Balance {fmtToken(balance)}
          {onMax && balance > 0n && (
            <button type="button" className="text-btn" onClick={onMax}>Max</button>
          )}
        </span>
      )}
    </label>
  )
}

export function Progress({ value, tone = 'neutral' }: { value: number; tone?: Tone }) {
  return (
    <div className={`progress progress-${tone}`} role="progressbar" aria-valuenow={Math.round(value * 100)} aria-valuemin={0} aria-valuemax={100}>
      <div style={{ width: `${Math.min(100, Math.max(0, value * 100))}%` }} />
    </div>
  )
}

/** Price axis with the vault's range shaded and the current price marked. */
export function RangeChart({ tick, lower, upper, quote }: { tick: number; lower: number; upper: number; quote: string }) {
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
