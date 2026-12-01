import { useRef, type ReactNode } from 'react'
import { useApp } from '../lib/app'
import { Link, usePath } from '../lib/router'
import { DEPLOYMENT, GITHUB, IS_LOCAL, NETWORK_NAME, explorerAddress, explorerTx } from '../lib/config'
import { Icon, Logo } from '../ui'
import { shortAddr } from '../format'
import { ErrorBoundary } from './ErrorBoundary'
import { ThemeToggle } from './ThemeToggle'
import '../workspace.css'

const NAV = [
  { to: '/app', label: 'Vaults', icon: 'layers', match: (p: string) => p === '/app' || p.startsWith('/vaults') },
  { to: '/league', label: 'League', icon: 'league', match: (p: string) => p === '/league' },
  { to: '/curators', label: 'Curators', icon: 'users', match: (p: string) => p.startsWith('/curators') },
  { to: '/create', label: 'Create vault', short: 'Create', icon: 'plus', match: (p: string) => p === '/create' },
  { to: '/curator', label: 'Curator hub', short: 'Hub', icon: 'sliders', match: (p: string) => p === '/curator' },
]

export function Shell({ children }: { children: ReactNode }) {
  const path = usePath().replace(/\/+$/, '') || '/'
  const { account, chainOk, connect, switchNetwork, txs, dismiss } = useApp()
  const main = useRef<HTMLElement>(null)
  const toasts = txs.filter((t) => !t.dismissed).slice(0, 3)
  return (
    <div className="workspace">
      <a className="workspace-skip" href="#workspace-main">Skip to content</a>
      <nav className="workspace-rail" aria-label="Main">
        <Link className="brand workspace-brand" to="/" aria-label="Pact home"><Logo /><span>Pact</span></Link>
        <div className="workspace-destinations">
          {NAV.map((n) => (
            <Link key={n.to} to={n.to} aria-label={n.label} aria-current={n.match(path) ? 'page' : undefined}>
              <Icon name={n.icon} size={19} />
              <span className="nav-full-label">{n.label}</span>
              {n.short && <span className="nav-short-label">{n.short}</span>}
            </Link>
          ))}
        </div>
        <a className="rail-source" href={GITHUB} target="_blank" rel="noreferrer">View on GitHub <Icon name="arrow" size={16} /></a>
      </nav>

      <div className="workspace-body">
        <header className="workspace-bar">
          <div className="workspace-width workspace-bar-inner">
            <Link className="brand workspace-mobile-brand" to="/" aria-label="Pact home"><Logo /><span>Pact</span></Link>
            <span className="workspace-chain"><Icon name="layers" size={17} />{NETWORK_NAME}{!IS_LOCAL && ' testnet'}</span>
            <div className="workspace-account">
              <ThemeToggle />
              {account ? (
                chainOk ? (
                  <span className="account">{shortAddr(account)}</span>
                ) : (
                  <button className="btn btn-secondary btn-sm" onClick={switchNetwork}>Switch network</button>
                )
              ) : (
                <button className="btn btn-primary btn-sm" onClick={connect}>Connect wallet</button>
              )}
            </div>
          </div>
        </header>

        {toasts.length > 0 && (
          <div className="toasts" id="toasts">
            {toasts.map((t) => (
              <div key={t.id} className={`toast toast-${t.status}`}>
                <span className={`status-dot ${t.status}`} aria-hidden="true" />
                <div>
                  <strong>{t.label}</strong>
                  <span>{t.status === 'pending' ? (t.hash ? 'Waiting for the block…' : t.signing ? 'Confirm in your wallet…' : 'Checking…') : t.status === 'ok' ? 'Confirmed' : t.detail}</span>
                </div>
                {t.hash && explorerTx(t.hash) && <a className="mono" href={explorerTx(t.hash)} target="_blank" rel="noreferrer">View</a>}
                <button
                  type="button"
                  className="icon-btn"
                  aria-label={`Dismiss ${t.label}`}
                  onClick={() => {
                    dismiss(t.id)
                    main.current?.focus({ preventScroll: true })
                  }}
                >
                  <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" /></svg>
                </button>
              </div>
            ))}
          </div>
        )}

        <main className="workspace-width page" id="workspace-main" ref={main} tabIndex={-1}>
          {!DEPLOYMENT ? (
            <div className="notice notice-error">
              <span>PactLiquidity v2 is not deployed on {NETWORK_NAME} yet. Run the deploy script, then <code>npm run sync</code>.</span>
            </div>
          ) : (
            <ErrorBoundary key={path}>{children}</ErrorBoundary>
          )}
        </main>

        <footer className="workspace-width footer">
          <span>Pact · {NETWORK_NAME} {IS_LOCAL ? 'development chain' : 'testnet'} · Unaudited. Don’t use real funds.</span>
          {DEPLOYMENT && (
            <span>
              Factory <AddrLink a={DEPLOYMENT.factory} /> · Hook <AddrLink a={DEPLOYMENT.hook} /> ·{' '}
              <a href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
            </span>
          )}
        </footer>
      </div>
    </div>
  )
}

export function AddrLink({ a, label }: { a: string; label?: string }) {
  const href = explorerAddress(a)
  return href ? (
    <a className="mono" href={href} target="_blank" rel="noreferrer">{label ?? shortAddr(a)}</a>
  ) : (
    <span className="mono" title={a}>{label ?? shortAddr(a)}</span>
  )
}

export function PageHead({ title, lede, action, crumbs }: { title: ReactNode; lede?: ReactNode; action?: ReactNode; crumbs?: { to?: string; label: string }[] }) {
  return (
    <div className="page-head">
      {crumbs && (
        <div className="crumbs">
          {crumbs.map((c, i) => (
            <span key={i} className="crumb">
              {i > 0 && <span aria-hidden="true">/</span>}
              {c.to ? <Link to={c.to}>{c.label}</Link> : <span>{c.label}</span>}
            </span>
          ))}
        </div>
      )}
      <div className="page-head-row">
        <div>
          <h1>{title}</h1>
          {lede && <p className="page-lede">{lede}</p>}
        </div>
        {action}
      </div>
    </div>
  )
}
