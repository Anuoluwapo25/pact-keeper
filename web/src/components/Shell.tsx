import { useRef, type ReactNode } from 'react'
import { useApp } from '../lib/app'
import { Link, usePath } from '../lib/router'
import { DEPLOYMENT, GITHUB, IS_LOCAL, NETWORK_NAME, explorerAddress, explorerTx } from '../lib/config'
import { Logo, ThemeToggle } from '../ui'
import { shortAddr } from '../format'
import { ErrorBoundary } from './ErrorBoundary'

const NAV = [
  { to: '/app', label: 'Vaults', match: (p: string) => p === '/app' || p.startsWith('/vaults') },
  { to: '/league', label: 'League', match: (p: string) => p === '/league' },
  { to: '/curators', label: 'Curators', match: (p: string) => p.startsWith('/curators') },
  { to: '/create', label: 'Create vault', match: (p: string) => p === '/create' },
  { to: '/curator', label: 'Curator hub', match: (p: string) => p === '/curator' },
]

export function Shell({ children }: { children: ReactNode }) {
  const path = usePath()
  const { account, chainOk, connect, switchNetwork, txs, dismiss } = useApp()
  const main = useRef<HTMLElement>(null)
  const toasts = txs.filter((t) => !t.dismissed).slice(0, 3)
  return (
    <>
      <header className="nav">
        <div className="container nav-inner">
          <Link className="brand" to="/">
            <Logo />
            <span>Pact</span>
          </Link>
          <nav className="nav-links" aria-label="Main">
            {NAV.map((n) => (
              <Link key={n.to} to={n.to} className={n.match(path) ? 'active' : undefined} aria-current={n.match(path) ? 'page' : undefined}>
                {n.label}
              </Link>
            ))}
          </nav>
          <div className="nav-right">
            <ThemeToggle />
            <span className="network"><span className="network-dot" />{NETWORK_NAME}</span>
            {account ? (
              chainOk ? (
                <span className="account"><span className="account-avatar" />{shortAddr(account)}</span>
              ) : (
                <button className="btn btn-secondary btn-sm" onClick={switchNetwork}>Switch network</button>
              )
            ) : (
              <button className="btn btn-primary btn-sm" onClick={connect}>Connect wallet</button>
            )}
          </div>
        </div>
        <nav className="container nav-mobile" aria-label="Main">
          {NAV.map((n) => (
            <Link key={n.to} to={n.to} className={n.match(path) ? 'active' : undefined} aria-current={n.match(path) ? 'page' : undefined}>{n.label}</Link>
          ))}
        </nav>
      </header>

      {/* Not inside the header: its backdrop-filter would make it the box they are fixed to. Screen readers hear
          them through the live regions in AppProvider. */}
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

      <main className="container page" ref={main} tabIndex={-1}>
        {!DEPLOYMENT ? (
          <div className="notice notice-error">
            <span>PactLiquidity v2 is not deployed on {NETWORK_NAME} yet. Run the deploy script, then <code>npm run sync</code>.</span>
          </div>
        ) : (
          <ErrorBoundary key={path}>{children}</ErrorBoundary>
        )}
      </main>

      <footer className="container footer">
        <span>Pact · {NETWORK_NAME} {IS_LOCAL ? 'development chain' : 'testnet'} · Unaudited. Don’t use real funds.</span>
        {DEPLOYMENT && (
          <span>
            Factory <AddrLink a={DEPLOYMENT.factory} /> · Hook <AddrLink a={DEPLOYMENT.hook} /> ·{' '}
            <a href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
          </span>
        )}
      </footer>
    </>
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
