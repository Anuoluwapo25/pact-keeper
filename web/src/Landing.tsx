import { useState, useSyncExternalStore } from 'react'
import { bondAmount, bondSymbol, listCurators, listVaults, type VaultSummary } from './lib/data'
import { useLoad } from './lib/app'
import { DEPLOYMENT, GITHUB, IS_LOCAL, NETWORK_NAME } from './lib/config'
import { makeMarket } from './lib/market'
import { Link } from './lib/router'
import { AddrLink } from './components/Shell'
import { ThemeToggle } from './components/ThemeToggle'
import { Icon, Logo, PairIcon, RangeChart } from './ui'
import { UptimeRing, fmtPct } from './components/Perf'
import { fmtNum } from './format'
import './landing.css'

function watchTheme(update: () => void) {
  const observer = new MutationObserver(update)
  observer.observe(document.documentElement, { attributes: true, attributeFilter: ['data-theme'] })
  return () => observer.disconnect()
}

function sculptureSource() {
  return document.documentElement.dataset.theme === 'dark' ? '/pact-range-dark.webp' : '/pact-range.webp'
}

export default function Landing() {
  const sculpture = useSyncExternalStore(watchTheme, sculptureSource)
  const vaultsLoad = useLoad('vaults', listVaults, 15_000)
  const vaults = DEPLOYMENT ? vaultsLoad.data : undefined
  const curatorsLoad = useLoad('curators', listCurators, 30_000)
  const curators = DEPLOYMENT ? curatorsLoad.data : undefined
  const quotes = new Set((vaults ?? []).map((v) => v.market.quote))
  const tvl = (vaults ?? []).reduce((s, v) => s + v.tvl, 0)
  const bonded = (vaults ?? []).reduce((s, v) => s + v.curators.filter((c) => c.active).reduce((t, c) => t + bondAmount(v, c.bond), 0), 0)
  const bondSyms = new Set((vaults ?? []).map(bondSymbol))
  const withTime = (vaults ?? []).filter((v) => v.perf.totalSeconds > 0)
  const avgUptime = withTime.length ? withTime.reduce((s, v) => s + v.perf.uptime, 0) / withTime.length : 0
  const top = [...(vaults ?? [])].sort((a, b) => uptimeOrLast(b) - uptimeOrLast(a)).slice(0, 4)
  const rows = top.length ? top.map(toRow) : SAMPLE
  let boardStatus = 'Illustration'
  if (top.length) boardStatus = vaultsLoad.error ? `Last available from ${NETWORK_NAME}` : `On-chain · ${NETWORK_NAME}`
  else if (vaultsLoad.error) boardStatus = `Illustration · ${NETWORK_NAME} unavailable`
  else if (vaults) boardStatus = 'Illustration · no vaults yet'

  return (
    <div className="pact-home">
      <a href="#home-main" className="home-skip">Skip to content</a>
      <header className="home-header">
        <div className="home-wrap home-header-inner">
          <Link className="brand home-brand" to="/" aria-label="Pact home"><Logo /><span>Pact</span></Link>
          <nav className="home-nav" aria-label="Sections">
            <a href="#how">How it works</a>
            <a href="#league">Curator league</a>
            <a href="#guarantees">Safeguards</a>
          </nav>
          <div className="home-actions">
            <ThemeToggle />
            <Link className="home-launch" to="/app">Launch app <Icon name="arrow" size={15} /></Link>
          </div>
        </div>
      </header>

      <main id="home-main" tabIndex={-1}>
        <section className="home-wrap home-hero" aria-labelledby="home-title">
          <div className="home-intro">
            <p className="home-context"><span aria-hidden="true" />A Uniswap v4 protocol</p>
            <h1 id="home-title">Liquidity,<br />on record.</h1>
            <p className="home-deck">Delegate your liquidity to a bonded curator. See how long their vault stays in range and the fees it earns, all on-chain.</p>
            <div className="home-hero-actions">
              <Link to="/app" className="home-primary">Explore vaults <Icon name="arrow" size={18} /></Link>
              <a className="home-text-link" href="#how">How it works <Icon name="arrow" size={15} /></a>
            </div>
          </div>
          <figure className="home-sculpture">
            <img src={sculpture} width="1120" height="1120" alt="A cobalt bracket and a titanium bracket frame a sheet of optical glass." />
            <figcaption><span className="home-figure-rule" aria-hidden="true" />Two price bounds define the active range.</figcaption>
          </figure>
        </section>

        <section className="home-how" id="how" aria-labelledby="how-title">
          <div className="home-wrap">
            <div className="home-section-head">
              <h2 id="how-title">How a vault works</h2>
              <p>Every vault has a price range, a curator and a set of rules the curator must follow.</p>
            </div>
            <div className="home-how-grid">
              <RangeExample />
              <div className="home-rules">
                {RULES.map(({ icon, title, detail }) => (
                  <article key={title}>
                    <span><Icon name={icon} /></span>
                    <div><h3>{title}</h3><p>{detail}</p></div>
                  </article>
                ))}
              </div>
            </div>
          </div>
        </section>

        <section className="home-wrap home-league" id="league" aria-labelledby="league-title">
          <div className="home-league-grid">
            <div className="home-section-copy">
              <h2 id="league-title">Curator league</h2>
              <p>Compare vaults by time in range. Follow a curator’s record before you commit your liquidity.</p>
              <Link to="/league" className="home-text-link">View the full league <Icon name="arrow" size={16} /></Link>
            </div>
            <div className="home-board">
              <div className="home-board-head"><strong>Vaults by uptime</strong><span>{boardStatus}</span></div>
              <ol aria-label="Vaults ranked by uptime">
                {rows.map((row, i) => (
                  <li key={row.address ?? row.name}>
                    <span className="home-rank" aria-hidden="true">{i + 1}</span>
                    <UptimeRing value={row.uptime} size={42} />
                    <div className="home-board-id">
                      {row.address ? <Link to={`/vaults/${row.address}`}>{row.name}</Link> : <strong>{row.name}</strong>}
                      <span>{row.curator} · {row.fees} fees</span>
                    </div>
                    {row.seat && <span className="home-seat">{row.seat === 'free' ? 'Seat free' : `Seat ${row.seat}`}</span>}
                  </li>
                ))}
              </ol>
            </div>
          </div>
          <dl className="home-metrics" aria-label={`Protocol figures for ${NETWORK_NAME}`}>
            <div><dt>Curated vaults</dt><dd>{vaults ? vaults.length : '—'}</dd></div>
            <div><dt>Average uptime</dt><dd>{withTime.length ? fmtPct(avgUptime, 0) : '—'}</dd></div>
            <div><dt>Under curation</dt><dd>{quotes.size === 1 ? `${fmtNum(tvl)} ${[...quotes][0]}` : '—'}</dd></div>
            <div><dt>Bonds at stake</dt><dd>{bondSyms.size === 1 ? `${fmtNum(bonded)} ${[...bondSyms][0]}` : '—'}</dd></div>
          </dl>
        </section>

        <section id="guarantees" className="home-safeguards">
          <div className="home-wrap home-info-grid">
            <div className="home-section-copy">
              <h2>Rules of the vault</h2>
              <p>Read the permissions behind a position, from the first deposit to the last withdrawal.</p>
              <a href={GITHUB} target="_blank" rel="noreferrer" className="home-text-link home-external">Read the source <Icon name="arrow" size={16} /></a>
            </div>
            <div className="home-details">
              <details open>
                <summary>Who can move the range?</summary>
                <p>In autonomous vaults, one curator acts directly. Approval vaults require the owner’s sign-off. Collaborative vaults use peer approval. If no other curator is eligible, the owner can approve another curator’s proposal. Each proposal expires and can execute only once.</p>
              </details>
              <details>
                <summary>Can a curator be replaced?</summary>
                <p>In open-seat vaults, anyone can buy the curator’s seat at the holder’s stated price. The holder pays liquidity providers a daily tax on that price. A slash makes the seat free to claim.</p>
              </details>
              <details>
                <summary>Who controls withdrawals?</summary>
                <p>Liquidity providers can withdraw at any time. Curators can only manage the range inside their vault’s mandate. Each vault holds its own position.</p>
              </details>
              <details>
                <summary>What does the hook enforce?</summary>
                <p>Pact pools are open to everyone. The hook checks vault liquidity additions against the mandate, records the start-of-block price before swaps and tracks each vault’s uptime after swaps.</p>
                {DEPLOYMENT && <div className="home-addresses">{NETWORK_NAME} hook <AddrLink a={DEPLOYMENT.hook} /> · Factory <AddrLink a={DEPLOYMENT.factory} /></div>}
              </details>
            </div>
          </div>
        </section>

        <section className="home-wrap home-close" aria-labelledby="close-title">
          <h2 id="close-title">Set your own mandate.</h2>
          <div className="home-hero-actions">
            <Link to="/create" className="home-primary">Create a vault <Icon name="arrow" size={18} /></Link>
            <Link to="/curators" className="home-text-link">Meet the curators</Link>
          </div>
        </section>
      </main>
      <footer className="home-footer">
        <div className="home-wrap">
          <Link className="brand home-brand" to="/" aria-label="Pact home"><Logo /><span>Pact</span></Link>
          <p>{curators && `${curators.length} registered curators · `}{IS_LOCAL ? 'Local chain' : `${NETWORK_NAME} testnet`} · Unaudited</p>
          <a href={GITHUB} target="_blank" rel="noreferrer" className="home-text-link home-external">GitHub <Icon name="arrow" size={15} /></a>
        </div>
      </footer>
    </div>
  )
}

const RULES = [
  { icon: 'sliders', title: 'Set the mandate', detail: 'The vault owner sets range limits, a rebalance delay and who must approve a move. The vault checks those rules each time.' },
  { icon: 'clock', title: 'Measure the record', detail: 'On every swap, the hook tracks time inside and outside the range. The vault records the fees it earns.' },
  { icon: 'shield', title: 'Put a bond behind it', detail: 'If a curator leaves a vault out of range past its limit without acting, anyone can report it. The reporter and liquidity providers share the slashed bond.' },
]

const EXAMPLE_MARKET = makeMarket(['WETH', 'USDC'], [18, 6])
const LOWER = EXAMPLE_MARKET.tickAt(2500, 1)
const UPPER = EXAMPLE_MARKET.tickAt(3500, 1)

function RangeExample() {
  const [price, setPrice] = useState(3000)
  const tick = EXAMPLE_MARKET.tickAt(price, 1)
  const inside = tick >= LOWER && tick < UPPER
  const status = inside ? 'In range' : 'Out of range'
  return (
    <div className="home-example">
      <div className="home-example-top"><strong><PairIcon a="WETH" b="USDC" />WETH / USDC</strong><span>Interactive example</span></div>
      <div className="home-example-price"><span>{fmtNum(price)} <small>USDC per WETH</small></span><strong className={inside ? 'inside' : 'outside'}>{status}</strong></div>
      <RangeChart tick={tick} lower={LOWER} upper={UPPER} market={EXAMPLE_MARKET} />
      <div className="home-slider-heading">
        <label htmlFor="example-price">Move the pool price</label>
        <span id="example-bounds">Vault range {fmtNum(EXAMPLE_MARKET.price(LOWER))}–{fmtNum(EXAMPLE_MARKET.price(UPPER))} USDC</span>
      </div>
      <input id="example-price" type="range" min="2000" max="4000" step="50" value={price} aria-describedby="example-bounds" aria-valuetext={`${fmtNum(price)} USDC per WETH, ${status.toLowerCase()}`} onChange={(e) => setPrice(e.target.valueAsNumber)} />
      <p aria-live="polite">{inside ? 'The hook counts this time toward the vault’s uptime.' : 'The hook tracks how long the vault stays outside its range.'}</p>
    </div>
  )
}

type Row = { name: string; curator: string; uptime: number; fees: string; seat?: string; address?: string }

const SAMPLE: Row[] = [
  { name: 'Seat A · WETH/USDC', curator: 'Pact Labs', uptime: 0.98, fees: '68 USDC', seat: '0.1 WETH' },
  { name: 'Approval · WETH/USDC', curator: 'Range Desk', uptime: 0.91, fees: '68 USDC' },
  { name: '2-of-3 · WETH/USDC', curator: 'Pact Labs +2', uptime: 0.76, fees: '68 USDC' },
  { name: 'Seat B · WETH/USDC', curator: 'Delta Works', uptime: 0.11, fees: '68 USDC', seat: 'free' },
]

const uptimeOrLast = (v: VaultSummary) => (Number.isFinite(v.perf.uptime) ? v.perf.uptime : -1)

function toRow(v: VaultSummary): Row {
  const active = v.curators.filter((c) => c.active)
  return {
    name: v.name.replace(/^Pact /, ''),
    address: v.address,
    curator: (active[0]?.name ?? 'No curator') + (active.length > 1 ? ` +${active.length - 1}` : ''),
    uptime: v.perf.uptime,
    fees: `${fmtNum(v.perf.feesValue)} ${v.market.quote}`,
    seat: v.seat ? (v.seat.buyPrice === 0n ? 'free' : `${fmtNum(bondAmount(v, v.seat.buyPrice))} ${bondSymbol(v)}`) : undefined,
  }
}
