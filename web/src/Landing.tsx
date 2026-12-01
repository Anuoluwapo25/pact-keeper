import type { ReactNode } from 'react'
import { bondAmount, bondSymbol, listCurators, listVaults, type VaultSummary } from './lib/data'
import { useLoad } from './lib/app'
import { DEPLOYMENT, GITHUB, NETWORK_NAME, IS_LOCAL } from './lib/config'
import { Link } from './lib/router'
import { AddrLink } from './components/Shell'
import { Icon, Logo, ThemeToggle } from './ui'
import { UptimeRing, fmtPct } from './components/Perf'
import { fmtNum } from './format'

export default function Landing() {
  // A failed first read leaves the figures at "—" and the board says so, rather than showing an empty protocol.
  // Without a deployment the reads return nothing, and the figures stay at "—" too.
  const vaultsLoad = useLoad('vaults', listVaults, 15_000)
  const vaults = DEPLOYMENT ? vaultsLoad.data : undefined
  const failed = !!vaultsLoad.error && !vaults
  const curatorsLoad = useLoad('curators', listCurators, 30_000)
  const curators = DEPLOYMENT ? curatorsLoad.data : undefined

  const quotes = new Set((vaults ?? []).map((v) => v.market.quote))
  const tvl = (vaults ?? []).reduce((s, v) => s + v.tvl, 0)
  const bonded = (vaults ?? []).reduce((s, v) => s + v.curators.filter((c) => c.active).reduce((t, c) => t + bondAmount(v, c.bond), 0), 0)
  const bondSyms = new Set((vaults ?? []).map(bondSymbol))
  const withTime = (vaults ?? []).filter((v) => v.perf.totalSeconds > 0)
  const avgUptime = withTime.length ? withTime.reduce((s, v) => s + v.perf.uptime, 0) / withTime.length : 0
  const top = [...(vaults ?? [])].sort((a, b) => uptimeOrLast(b) - uptimeOrLast(a)).slice(0, 4)
  const live = !!vaults && vaults.length > 0

  return (
    <div className="lp2">
      {/* ------------------------------------------------ hero (dark band) */}
      <section className="hero2">
        <div className="hero2-glow" aria-hidden="true" />
        <header className="container hero2-nav">
          <Link className="brand brand-light" to="/">
            <Logo />
            <span>Pact</span>
          </Link>
          <nav className="hero2-links" aria-label="Sections">
            <a href="#how">How it works</a>
            <a href="#league">League</a>
            <a href="#guarantees">Guarantees</a>
            <a href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
          </nav>
          <ThemeToggle className="theme-toggle-hero" />
          <Link className="btn btn-primary btn-sm" to="/app">Launch app</Link>
        </header>

        <div className="container hero2-body">
          <div className="hero2-copy">
            <span className="hero2-eyebrow"><span className="live-dot" />Uniswap v4 hook · Curated liquidity</span>
            <h1 className="display">
              Curators that <em>prove</em> it.
            </h1>
            <p className="hero2-sub">Every curator’s record is measured on-chain. Every seat is for sale. Neglect is slashed.</p>
            <div className="hero-ctas">
              <Link className="btn btn-primary btn-lg" to="/league">See the league <Icon name="arrow" size={18} /></Link>
              <Link className="btn btn-ghost btn-lg" to="/create">Create a vault</Link>
            </div>
          </div>

          <div className="hero2-board" aria-label="Live curator league">
            <div className="board-head">
              <span>Curator league</span>
              <span className="board-live"><span className="live-dot" />{live ? `Live · ${NETWORK_NAME}` : failed ? `Illustration · couldn’t read ${NETWORK_NAME}` : 'Illustration'}</span>
            </div>
            {(live ? top.map(toRow) : SAMPLE).map((row, i) => (
              <BoardRow key={row.name + i} rank={i + 1} row={row} />
            ))}
          </div>
        </div>

        <div className="container">
          <div className="hero2-stats">
            <BigStat value={vaults ? String(vaults.length) : '—'} label="curated vaults" />
            <BigStat value={withTime.length ? fmtPct(avgUptime, 0) : '—'} label="average uptime" />
            <BigStat value={vaults ? (quotes.size === 1 ? `${fmtNum(tvl)} ${[...quotes][0]}` : '—') : '—'} label="under curation" />
            <BigStat value={vaults ? (bondSyms.size === 1 ? `${fmtNum(bonded)} ${[...bondSyms][0]}` : '—') : '—'} label="bonds at stake" />
          </div>
        </div>
      </section>

      {/* ------------------------------------------------ problem → answer */}
      <section className="container sec">
        <div className="sec-head">
          <h2 className="display">Curated liquidity runs on trust.<br /><span className="muted-text">Pact replaces it with three rules.</span></h2>
        </div>
        <div className="mech">
          <Mech
            n="01"
            title="Proof"
            line="The hook records every vault’s time in range. Vaults record every fee."
            visual={
              <div className="mech-rings">
                <UptimeRing value={0.98} size={70} />
                <UptimeRing value={0.76} size={70} />
                <UptimeRing value={0.11} size={70} />
              </div>
            }
          />
          <Mech
            n="02"
            title="Market"
            line="The right to curate is always for sale. The holder pays LPs a daily tax."
            visual={
              <div className="mech-seat">
                <span className="mech-seat-price">0.10 <small>WETH</small></span>
                <span className="mech-seat-tax">1% / day → LPs</span>
                <span className="mech-seat-btn">Buy seat</span>
              </div>
            }
          />
          <Mech
            n="03"
            title="Penalty"
            line="Out of range too long and doing nothing? The bond is slashed and the seat is free."
            visual={
              <div className="mech-slash">
                <div className="mech-bar"><span /></div>
                <div className="mech-slash-row"><span>26h out of range</span><strong>−50% bond</strong></div>
              </div>
            }
          />
        </div>
      </section>

      {/* ------------------------------------------------ story */}
      <section className="container sec" id="how">
        <div className="sec-head">
          <span className="kicker">How a curator loses the seat</span>
          <h2 className="display">A bad curator gets replaced by the market.</h2>
        </div>
        <ol className="story">
          <Step icon="pool" title="Price moves" sub="Vault leaves its range" tone="warn" />
          <Step icon="clock" title="Clock runs" sub="The hook times it" tone="warn" />
          <Step icon="shield" title="Slashed" sub="Bond → LPs + reporter" tone="neg" />
          <Step icon="bolt" title="Seat bought" sub="A better curator takes over" tone="pos" />
        </ol>
      </section>

      {/* ------------------------------------------------ league */}
      <section className="container sec" id="league">
        <div className="league2">
          <div>
            <span className="kicker">Curator league</span>
            <h2 className="display">Capital follows results anyone can verify.</h2>
            <p className="sec-line">Ranked by uptime, fees and value. No self-reported numbers. No made-up score.</p>
            <Link className="btn btn-primary" to="/league">Open the league <Icon name="arrow" size={16} /></Link>
          </div>
          <div className="league2-modes">
            <ModeTile mode={0} name="Autonomous" line="One curator acts. The seat can be open." />
            <ModeTile mode={1} name="Approval" line="You approve every move." />
            <ModeTile mode={2} name="Collaborative" line="Curators approve each other." />
          </div>
        </div>
      </section>

      {/* ------------------------------------------------ guarantees */}
      <section className="container sec" id="guarantees">
        <div className="sec-head">
          <span className="kicker">Guarantees</span>
          <h2 className="display">Enforced by code. Covered by fuzz and invariant tests.</h2>
        </div>
        <div className="guar">
          <Guar icon="exit" title="Exit any time" line="Withdrawals never depend on curators." />
          <Guar icon="shield" title="No access to funds" line="Curators only move the range." />
          <Guar icon="lock" title="Rules are final" line="No admin. No setters." />
          <Guar icon="pool" title="Open pools" line="Anyone can LP. Vaults stay protected." />
          <Guar icon="clock" title="No stale moves" line="Proposals expire and can’t replay." />
          <Guar icon="layers" title="Isolated vaults" line="One vault can’t touch another." />
        </div>
      </section>

      {/* ------------------------------------------------ hook */}
      <section className="container sec">
        <div className="hook2">
          <div>
            <span className="kicker">Under the hood</span>
            <h2 className="display">One Uniswap v4 hook.</h2>
            <p className="sec-line">Swaps route like any pool. The hook adds curation on top.</p>
            <a className="text-btn" href={GITHUB} target="_blank" rel="noreferrer">Read the code</a>
          </div>
          <div className="hook2-flow">
            <HookStep fn="beforeAddLiquidity" does="Vaults stay inside their mandate" />
            <HookStep fn="beforeSwap" does="Records the start-of-block price" />
            <HookStep fn="afterSwap" does="Runs each vault’s clock and uptime" />
            {DEPLOYMENT && <p className="fine hook2-addr">{NETWORK_NAME} hook <AddrLink a={DEPLOYMENT.hook} /> · factory <AddrLink a={DEPLOYMENT.factory} /></p>}
          </div>
        </div>
      </section>

      {/* ------------------------------------------------ cta */}
      <section className="cta2">
        <div className="hero2-glow" aria-hidden="true" />
        <div className="container cta2-inner">
          <h2 className="display">Keep the rules. <em>Delegate the work.</em></h2>
          <div className="hero-ctas">
            <Link className="btn btn-primary btn-lg" to="/app">Launch app <Icon name="arrow" size={18} /></Link>
            <Link className="btn btn-ghost btn-lg" to="/curators">Meet the curators</Link>
          </div>
          <p className="cta2-fine">{curators ? `${curators.length} curators registered · ` : ''}{IS_LOCAL ? 'Local chain' : 'Sepolia testnet'} · Unaudited</p>
        </div>
      </section>

      <footer className="container footer">
        <span>Pact · Built for UHI11 · Unaudited, testnet only</span>
        <span>
          <Link to="/app">App</Link> · <Link to="/league">League</Link> · <a href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
        </span>
      </footer>
    </div>
  )
}

// ---------------------------------------------------------------- pieces

type Row = { name: string; curator: string; uptime: number; fees: string; seat?: string }

/** Shown before the contracts answer (or if nothing is deployed). Labelled "Illustration" in the board header. */
const SAMPLE: Row[] = [
  { name: 'Seat A · WETH/USDC', curator: 'Pact Labs', uptime: 0.98, fees: '68 USDC', seat: '0.1 WETH' },
  { name: 'Approval · WETH/USDC', curator: 'Range Desk', uptime: 0.91, fees: '68 USDC' },
  { name: '2-of-3 · WETH/USDC', curator: 'Pact Labs +2', uptime: 0.76, fees: '68 USDC' },
  { name: 'Seat B · WETH/USDC', curator: 'Delta Works', uptime: 0.11, fees: '68 USDC', seat: 'free' },
]

/** Uptime for ranking; a vault the hook has no record of (pruned, or just created) ranks last. */
const uptimeOrLast = (v: VaultSummary) => (Number.isFinite(v.perf.uptime) ? v.perf.uptime : -1)

function toRow(v: VaultSummary): Row {
  const active = v.curators.filter((c) => c.active)
  return {
    name: v.name.replace(/^Pact /, ''),
    curator: (active[0]?.name ?? 'No curator') + (active.length > 1 ? ` +${active.length - 1}` : ''),
    uptime: v.perf.uptime,
    fees: `${fmtNum(v.perf.feesValue)} ${v.market.quote}`,
    seat: v.seat ? (v.seat.buyPrice === 0n ? 'free' : `${fmtNum(bondAmount(v, v.seat.buyPrice))} ${bondSymbol(v)}`) : undefined,
  }
}

function BoardRow({ rank, row }: { rank: number; row: Row }) {
  return (
    <div className="board-row">
      <span className="board-rank">{rank}</span>
      <UptimeRing value={row.uptime} size={42} />
      <span className="board-main">
        <strong>{row.name}</strong>
        <span>{row.curator} · {row.fees}</span>
      </span>
      {row.seat && <span className={`board-seat ${row.seat === 'free' ? 'free' : ''}`}>{row.seat === 'free' ? 'Seat free' : `Seat ${row.seat}`}</span>}
    </div>
  )
}

function BigStat({ value, label }: { value: string; label: string }) {
  return (
    <div className="bigstat">
      <span className="bigstat-value">{value}</span>
      <span className="bigstat-label">{label}</span>
    </div>
  )
}

function Mech({ n, title, line, visual }: { n: string; title: string; line: string; visual: ReactNode }) {
  return (
    <article className="mech-card">
      <div className="mech-visual">{visual}</div>
      <span className="mech-n">{n}</span>
      <h3 className="display">{title}</h3>
      <p>{line}</p>
    </article>
  )
}

function Step({ icon, title, sub, tone }: { icon: string; title: string; sub: string; tone: 'warn' | 'neg' | 'pos' }) {
  return (
    <li className={`story-step story-${tone}`}>
      <span className="story-icon"><Icon name={icon} size={22} /></span>
      <strong>{title}</strong>
      <span>{sub}</span>
    </li>
  )
}

function ModeTile({ mode, name, line }: { mode: number; name: string; line: string }) {
  return (
    <div className={`mode-tile mode-tile-${mode}`}>
      <span className={`mode-dot mode-${mode}`} aria-hidden="true" />
      <strong>{name}</strong>
      <span>{line}</span>
    </div>
  )
}

function Guar({ icon, title, line }: { icon: string; title: string; line: string }) {
  return (
    <div className="guar-item">
      <span className="feature-icon"><Icon name={icon} /></span>
      <div>
        <strong>{title}</strong>
        <span>{line}</span>
      </div>
    </div>
  )
}

function HookStep({ fn, does }: { fn: string; does: string }) {
  return (
    <div className="hook2-step">
      <code>{fn}</code>
      <span>{does}</span>
    </div>
  )
}
