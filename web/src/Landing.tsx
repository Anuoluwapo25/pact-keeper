import { useEffect, useState, type ReactNode } from 'react'
import { bondAmount, bondSymbol, listCurators, listVaults, type CuratorProfile, type VaultSummary } from './lib/data'
import { DEPLOYMENT, GITHUB, NETWORK_NAME, IS_LOCAL } from './lib/config'
import { Link } from './lib/router'
import { AddrLink } from './components/Shell'
import { Icon, Logo } from './ui'
import { UptimeRing } from './components/Perf'
import { fmtNum } from './format'

export default function Landing() {
  const [vaults, setVaults] = useState<VaultSummary[]>()
  const [curators, setCurators] = useState<CuratorProfile[]>()
  useEffect(() => {
    if (!DEPLOYMENT) return
    listVaults().then(setVaults).catch(() => setVaults([]))
    listCurators().then(setCurators).catch(() => setCurators([]))
  }, [])

  const quotes = new Set((vaults ?? []).map((v) => v.market.quote))
  const tvl = (vaults ?? []).reduce((s, v) => s + v.tvl, 0)
  const bonded = (vaults ?? []).reduce((s, v) => s + v.curators.filter((c) => c.active).reduce((t, c) => t + bondAmount(v, c.bond), 0), 0)
  const bondSyms = new Set((vaults ?? []).map(bondSymbol))
  const withTime = (vaults ?? []).filter((v) => v.perf.totalSeconds > 0)
  const avgUptime = withTime.length ? withTime.reduce((s, v) => s + v.perf.uptime, 0) / withTime.length : 0
  const taxPaid = (vaults ?? []).reduce((s, v) => s + (v.seat ? bondAmount(v, v.seat.totalTaxPaid) : 0), 0)
  const top = [...(vaults ?? [])].sort((a, b) => b.perf.uptime - a.perf.uptime).slice(0, 3)

  return (
    <div className="lp">
      <header className="nav lp-nav">
        <div className="container nav-inner">
          <Link className="brand" to="/">
            <Logo />
            <span>Pact</span>
          </Link>
          <nav className="nav-links" aria-label="Sections">
            <a href="#how">How it works</a>
            <a href="#league">League</a>
            <a href="#modes">Modes</a>
            <a href="#guarantees">Guarantees</a>
          </nav>
          <div className="nav-right">
            <a className="lp-gh" href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
            <Link className="btn btn-primary btn-sm" to="/app">Launch app</Link>
          </div>
        </div>
      </header>

      <main>
        {/* ------------------------------------------------ hero */}
        <div className="lp-hero-bg" aria-hidden="true" />
        <section className="container lp-hero">
          <div className="lp-hero-copy">
            <span className="eyebrow"><span className="network-dot" />Uniswap v4 hook · Curated liquidity · Live on {NETWORK_NAME}</span>
            <h1>Curated liquidity, <span className="accent-text">without blind trust.</span></h1>
            <p className="lp-sub">
              Pact makes every curator prove their performance on-chain and puts their job up for sale. The best curator keeps the seat, a negligent one loses their bond, and LPs keep the rules, the exit and the income from every failure.
            </p>
            <div className="hero-ctas">
              <Link className="btn btn-primary btn-lg" to="/app">Launch app <Icon name="arrow" size={18} /></Link>
              <Link className="btn btn-secondary btn-lg" to="/create">Create a vault</Link>
            </div>
            <ul className="lp-hero-points">
              <li><Tick />Performance measured by the hook</li>
              <li><Tick />Any curator can be bought out</li>
              <li><Tick />Withdraw any time</li>
            </ul>
          </div>
          <HeroDiagram />
        </section>

        {/* ------------------------------------------------ live strip */}
        <section className="container">
          <div className="lp-live">
            <div className="lp-live-head">
              <span className="live-dot" aria-hidden="true" />
              <span>Live from the contracts on {NETWORK_NAME}</span>
            </div>
            <div className="lp-live-grid">
              <LiveStat label="Curated vaults" value={vaults ? String(vaults.length) : '—'} sub={curators ? `${curators.length} registered curators` : 'Loading'} />
              <LiveStat label="Average uptime" value={vaults ? `${Math.round(avgUptime * 100)}%` : '—'} sub="Time in range, measured by the hook" />
              <LiveStat label="Value in vaults" value={vaults ? (quotes.size === 1 ? `${fmtNum(tvl)} ${[...quotes][0]}` : quotes.size ? 'Multiple pairs' : '0') : '—'} sub="At current pool prices" />
              <LiveStat label="Bonds at stake" value={vaults ? (bondSyms.size === 1 ? `${fmtNum(bonded)} ${[...bondSyms][0]}` : bondSyms.size ? 'Multiple tokens' : '0') : '—'} sub={taxPaid > 0 ? `${fmtNum(taxPaid)} ${[...bondSyms][0] ?? ''} seat tax paid to LPs` : 'Slashable for negligence'} />
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ problem */}
        <section className="container lp-section">
          <div className="lp-head">
            <span className="lp-kicker">The problem</span>
            <h2>Curated liquidity runs on trust</h2>
            <p className="lp-lede">Concentrated liquidity needs active management, so LPs hand their positions to curators. Today that relationship has three blind spots.</p>
          </div>
          <div className="lp-compare">
            <div className="lp-compare-col">
              <span className="feature-icon"><Icon name="eye" /></span>
              <h3>You can’t verify them</h3>
              <p>Managers publish their own dashboards. There is no neutral, on-chain record of how well a curator actually kept a position working.</p>
            </div>
            <div className="lp-compare-col">
              <span className="feature-icon"><Icon name="lock" /></span>
              <h3>You can’t replace them</h3>
              <p>Once a manager holds the mandate, switching is slow and political. A curator who stops paying attention keeps the job.</p>
            </div>
            <div className="lp-compare-col">
              <span className="feature-icon"><Icon name="exit" /></span>
              <h3>Their failures cost you</h3>
              <p>A neglected position earns nothing while it sits out of range. The curator loses nothing; the LPs absorb it all.</p>
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ how */}
        <section className="container lp-section" id="how">
          <div className="lp-head">
            <span className="lp-kicker">How Pact fixes it</span>
            <h2>Proof, a market, and a penalty</h2>
            <p className="lp-lede">Three mechanisms, all enforced by a Uniswap v4 hook and four small contracts. No oracle, no committee, no reputation score.</p>
          </div>
          <div className="lp-pillars">
            <Pillar n="01" icon="eye" title="Proof of performance" body="The Pact hook records every vault’s time in range on every swap, and each vault records every fee it earns. A curator’s track record is written by the chain, not by the curator.">
              <div className="pillar-visual proof-visual">
                {top.length ? (
                  top.map((v) => (
                    <div key={v.address} className="mini-curator">
                      <UptimeRing value={v.perf.uptime} size={34} label={false} />
                      <span><strong>{v.curators.find((c) => c.active)?.name ?? v.name}</strong><em>{Math.round(v.perf.uptime * 100)}% uptime · {fmtNum(v.perf.feesValue)} {v.market.quote} fees</em></span>
                    </div>
                  ))
                ) : (
                  <div className="mini-curator muted"><span><strong>Uptime and fees per vault</strong><em>Measured on-chain</em></span></div>
                )}
              </div>
            </Pillar>
            <Pillar n="02" icon="bolt" title="Seats for sale" body="In open-seat vaults the right to curate is always for sale at the holder’s own price, and the holder pays a daily tax on that price to the LPs. A better curator can buy the job at any moment.">
              <div className="pillar-visual">
                <div className="mini-seat">
                  <span className="subtle">Curator seat</span>
                  <strong>0.10 WETH</strong>
                  <span className="mini-seat-tax">1% / day → LPs</span>
                  <span className="btn btn-primary btn-sm mini-seat-btn">Buy seat</span>
                </div>
              </div>
            </Pillar>
            <Pillar n="03" icon="shield" title="Neglect is slashed" body="Every curator posts a bond. If the position stays out of range past the vault’s limit, anyone can slash the curators who did nothing about it. The reporter earns a bounty, the LPs get the rest, and the seat becomes free.">
              <div className="pillar-visual">
                <div className="mini-slash">
                  <span className="mini-slash-row"><span>Out of range</span><strong>26h / 24h</strong></span>
                  <span className="mini-slash-bar"><span /></span>
                  <span className="mini-slash-row"><span>Bond slashed</span><strong className="neg">−50%</strong></span>
                </div>
              </div>
            </Pillar>
          </div>
        </section>

        {/* ------------------------------------------------ league preview */}
        <section className="container lp-section" id="league">
          <div className="lp-split">
            <div className="lp-head">
              <span className="lp-kicker">Curator league</span>
              <h2>Capital can follow results anyone can check</h2>
              <p className="lp-lede">
                Every vault is ranked by the numbers the chain recorded: uptime, fees earned, value managed. LPs pick the curator with the best record; curators with a better strategy buy the seats of those who fall behind.
              </p>
              <Link className="btn btn-secondary" to="/league">Open the league <Icon name="arrow" size={16} /></Link>
            </div>
            <div className="league-preview">
              {top.length === 0 ? (
                <p className="fine">The league fills in as vaults trade.</p>
              ) : (
                top.map((v, i) => (
                  <Link key={v.address} to={`/vaults/${v.address}`} className="league-row">
                    <span className="league-rank">#{i + 1}</span>
                    <UptimeRing value={v.perf.uptime} size={44} />
                    <span className="league-main">
                      <strong>{v.name}</strong>
                      <span className="subtle">{v.curators.find((c) => c.active)?.name ?? 'No curator'} · {fmtNum(v.perf.feesValue)} {v.market.quote} fees</span>
                    </span>
                    {v.seat && <span className="league-seat">Seat {v.seat.buyPrice === 0n ? 'free' : `${fmtNum(bondAmount(v, v.seat.buyPrice))} ${bondSymbol(v)}`}</span>}
                  </Link>
                ))
              )}
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ modes */}
        <section className="container lp-section" id="modes">
          <div className="lp-head">
            <span className="lp-kicker">Management modes</span>
            <h2>Choose how much authority to delegate</h2>
          </div>
          <div className="lp-modes">
            <ModeCard
              mode={0}
              name="Autonomous"
              tagline="One curator decides"
              flow={[{ who: 'Curator', what: 'rebalances' }, { who: 'Vault', what: 'checks the mandate' }]}
              best="Liquid pairs where speed matters and you trust one curator’s record."
            />
            <ModeCard
              mode={1}
              name="Approval"
              tagline="You approve each move"
              flow={[{ who: 'Curator', what: 'proposes' }, { who: 'You', what: 'approve or reject' }, { who: 'Vault', what: 'checks the mandate' }]}
              best="Larger positions where you want a veto. Curators aren’t slashed while they wait on you."
            />
            <ModeCard
              mode={2}
              name="Collaborative"
              tagline="Curators check each other"
              flow={[{ who: 'Curator A', what: 'proposes' }, { who: 'B and C', what: 'approve (e.g. 2 of 2)' }, { who: 'Vault', what: 'checks the mandate' }]}
              best="When no single curator should act alone. Nobody can approve their own proposal."
            />
          </div>
          <p className="lp-note">Every proposal expires, is tied to the current state of the vault, and can execute only once. If an approver drops out, the owner can replace them, and LPs can still withdraw meanwhile.</p>
        </section>

        {/* ------------------------------------------------ accountability */}
        <section className="container lp-section" id="accountability">
          <div className="lp-split">
            <div className="lp-head">
              <span className="lp-kicker">Accountability</span>
              <h2>Negligence costs the curator, not you</h2>
              <p className="lp-lede">
                Every curator posts a bond. If the position stays out of range longer than your limit, anyone can slash the curators who did nothing about it. The reporter earns a bounty and the rest goes to the vault’s LPs.
              </p>
              <p className="lp-lede">
                It’s fair by design. Proposing or approving a fix restarts a curator’s own clock, so a curator who proposed a fix that others ignored isn’t punished for their inaction. Market losses never trigger a slash. Only time spent out of range does, which anyone can verify.
              </p>
            </div>
            <Timeline />
          </div>
        </section>

        {/* ------------------------------------------------ guarantees */}
        <section className="container lp-section" id="guarantees">
          <div className="lp-head">
            <span className="lp-kicker">Guarantees</span>
            <h2>What the contracts guarantee</h2>
            <p className="lp-lede">These hold in code, whoever runs the vault. Each one is covered by tests in the repository, including stateful invariant tests.</p>
          </div>
          <div className="lp-guarantees">
            <Guarantee icon="exit" title="You can always leave" body="Withdrawals never depend on curators, bonds, approvals or the owner. Not even a suspended vault can stop you." />
            <Guarantee icon="shield" title="Curators can’t take funds" body="Curators can only move the range. No function sends LP assets to a curator, and they can only ever withdraw their own bond." />
            <Guarantee icon="lock" title="Rules can’t change" body="The mandate is written into the vault when it is created. There is no admin and no setter." />
            <Guarantee icon="pool" title="Open pools, protected vaults" body="Anyone can provide liquidity or swap in a Pact pool. Each vault holds its own position that nobody else can touch, and may only add liquidity in its mandate-approved range." />
            <Guarantee icon="clock" title="No replays, no stale moves" body="Proposals expire, can execute only once, and are cancelled automatically when the vault rebalances." />
            <Guarantee icon="layers" title="Vaults are isolated" body="Several vaults can share a pool. Each has its own position, its own out-of-range clock and its own bonds." />
          </div>
        </section>

        {/* ------------------------------------------------ under the hood */}
        <section className="container lp-section">
          <div className="lp-split">
            <div className="lp-head">
              <span className="lp-kicker">Under the hood</span>
              <h2>A Uniswap v4 hook and four small contracts</h2>
              <p className="lp-lede">Pact pools are ordinary Uniswap v4 pools created with the Pact hook, so swaps route as usual. The rest is deliberately simple and modular.</p>
              <a className="text-btn" href={GITHUB} target="_blank" rel="noreferrer">Read the code on GitHub</a>
            </div>
            <div className="lp-arch">
              <ArchRow name="PactHook" role="beforeAddLiquidity: keeps each vault in its mandate range (other LPs are free). beforeSwap: records the start-of-block price. afterSwap: runs each vault’s out-of-range clock and uptime record, up to 8 vaults per pool, with no external calls." />
              <ArchRow name="PactVault" role="Holds the position and LP shares, and checks every mandate rule when a rebalance executes." />
              <ArchRow name="PactManager" role="Who may act: management mode, curators, bonds, proposals, approvals, slashing, and the Harberger seat market." />
              <ArchRow name="CuratorRegistry" role="Self-reported profiles, plus an on-chain record only vault managers can write." />
              <ArchRow name="PactFactory" role="Anyone can create a vault with their own terms in one transaction." />
              {DEPLOYMENT && (
                <p className="fine lp-addrs">
                  {NETWORK_NAME}: factory <AddrLink a={DEPLOYMENT.factory} /> · hook <AddrLink a={DEPLOYMENT.hook} /> · registry <AddrLink a={DEPLOYMENT.registry} />
                </p>
              )}
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ roles */}
        <section className="container lp-section">
          <div className="lp-head">
            <span className="lp-kicker">Get started</span>
            <h2>Pick your role</h2>
          </div>
          <div className="lp-roles">
            <Role icon="user" title="Liquidity provider" points={['Compare vaults and curators', 'Join a vault or create your own', 'Approve moves if you chose Approval mode']} cta={{ to: '/app', label: 'Browse vaults' }} />
            <Role icon="bolt" title="Curator" points={['Register a profile', 'Post bonds in the vaults you manage', 'Propose, approve and rebalance']} cta={{ to: '/curator', label: 'Open curator hub' }} />
            <Role icon="eye" title="Observer" points={['Inspect any vault’s rules and history', 'Check curator records', 'Report negligence and earn the bounty']} cta={{ to: '/curators', label: 'View curators' }} />
          </div>
        </section>

        {/* ------------------------------------------------ faq */}
        <section className="container lp-section lp-faq-wrap">
          <div className="lp-head">
            <span className="lp-kicker">FAQ</span>
            <h2>Questions</h2>
          </div>
          <div className="lp-faq">
            <Faq q="Is Pact audited?">No. This is a hackathon build running on {IS_LOCAL ? 'a local development chain' : 'the Sepolia testnet'} with test tokens. Don’t use it with real funds.</Faq>
            <Faq q="What if my curator disappears?">The out-of-range clock keeps running. Once it passes your limit, anyone can slash the inactive curator, and the slashed bond goes to LPs. The vault owner can then replace the curator, and you can withdraw at any time.</Faq>
            <Faq q="Can the vault owner hurt other LPs?">The owner can change the curators, but only after the notice period they chose when creating the vault, so LPs see the change coming and can leave first. The owner can never change the rules or move anyone’s funds.</Faq>
            <Faq q="Does Pact guarantee returns?">No. Curator records show what curators did, not what they will earn. Providing liquidity can lose money compared with holding the tokens. Slashing covers neglect, not market moves.</Faq>
            <Faq q="Can I provide liquidity to a Pact pool without a vault?">Yes. Pact pools are open like any Uniswap v4 pool. Vaults just add curation on top, and nobody else can touch a vault’s position.</Faq>
            <Faq q="What is a Harberger seat?">The curator names a price for the right to manage the vault and pays a small daily tax on it to the LPs. Anyone can buy the seat at that price. Pricing it too low invites a buyout; too high costs tax. Either way the LPs earn, and the job goes to whoever values it most.</Faq>
            <Faq q="What does “self-reported” mean?">Curator names and strategy descriptions are written by the curators and nobody checks them. Everything labelled on-chain was recorded by the contracts as a side effect of a real action.</Faq>
          </div>
        </section>

        <section className="container lp-cta">
          <span className="lp-kicker">Ready when you are</span>
          <h2>Keep the rules. Delegate the work.</h2>
          <p className="lp-lede">Try every mode on the testnet in a few minutes, with free test tokens.</p>
          <div className="hero-ctas">
            <Link className="btn btn-primary btn-lg" to="/app">Launch app</Link>
            <Link className="btn btn-secondary btn-lg" to="/curators">Meet the curators</Link>
          </div>
        </section>
      </main>

      <footer className="container footer">
        <span>Pact · {NETWORK_NAME} · Unaudited. Don’t use real funds.</span>
        <span>
          <Link to="/app">App</Link> · <Link to="/curators">Curators</Link> · <a href={GITHUB} target="_blank" rel="noreferrer">GitHub</a>
        </span>
      </footer>
    </div>
  )
}

// ---------------------------------------------------------------- pieces

function Tick() {
  return <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M3 8.5l3 3 7-7" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" /></svg>
}

function LiveStat({ label, value, sub }: { label: string; value: string; sub: string }) {
  return (
    <div className="lp-live-stat">
      <span className="figure-label">{label}</span>
      <span className="lp-live-value">{value}</span>
      <span className="figure-sub">{sub}</span>
    </div>
  )
}

function Pillar({ n, icon, title, body, children }: { n: string; icon: string; title: string; body: string; children: ReactNode }) {
  return (
    <article className="lp-pillar">
      <div className="lp-pillar-top">
        <span className="feature-icon"><Icon name={icon} /></span>
        <span className="step-num">{n}</span>
      </div>
      <h3>{title}</h3>
      <p>{body}</p>
      {children}
    </article>
  )
}

function ModeCard({ mode, name, tagline, flow, best }: { mode: number; name: string; tagline: string; flow: { who: string; what: string }[]; best: string }) {
  return (
    <article className={`lp-mode lp-mode-${mode}`}>
      <div className="lp-mode-head">
        <span className={`mode-dot mode-${mode}`} aria-hidden="true" />
        <div>
          <h3>{name}</h3>
          <span className="subtle">{tagline}</span>
        </div>
      </div>
      <ol className="flow">
        {flow.map((f, i) => (
          <li key={i}>
            <span className="flow-who">{f.who}</span>
            <span className="flow-what">{f.what}</span>
          </li>
        ))}
      </ol>
      <p className="lp-mode-best"><strong>Best for</strong> {best}</p>
    </article>
  )
}

function Guarantee({ icon, title, body }: { icon: string; title: string; body: string }) {
  return (
    <div className="lp-guarantee">
      <span className="feature-icon"><Icon name={icon} /></span>
      <h3>{title}</h3>
      <p>{body}</p>
    </div>
  )
}

function ArchRow({ name, role }: { name: string; role: string }) {
  return (
    <div className="arch-row">
      <code>{name}</code>
      <span>{role}</span>
    </div>
  )
}

function Role({ icon, title, points, cta }: { icon: string; title: string; points: string[]; cta: { to: string; label: string } }) {
  return (
    <article className="lp-role">
      <span className="feature-icon"><Icon name={icon} /></span>
      <h3>{title}</h3>
      <ul className="bullets check">{points.map((p) => <li key={p}>{p}</li>)}</ul>
      <Link className="btn btn-secondary" to={cta.to}>{cta.label}</Link>
    </article>
  )
}

function Faq({ q, children }: { q: string; children: ReactNode }) {
  return (
    <details className="faq">
      <summary>
        {q}
        <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
      </summary>
      <p>{children}</p>
    </details>
  )
}

/** The delegation stack: you set rules, curators act within them, the hook enforces them in the pool. */
/** Illustration of the three mechanisms: measured performance, a seat for sale, and slashing. */
function HeroDiagram() {
  return (
    <div className="hero-diagram" aria-label="The hook measures each curator, the curator seat is for sale, and neglect is slashed.">
      <div className="hd-layer">
        <div className="hd-label"><span className="hd-num">1</span>The hook measures every curator</div>
        <div className="hd-row">
          <UptimeRing value={0.98} size={46} />
          <span className="hd-row-main"><strong>Pact Labs</strong><em>WETH/USDC · 68 USDC fees · 108% APR</em></span>
          <span className="tag tag-onchain">On-chain</span>
        </div>
      </div>
      <div className="hd-connector" aria-hidden="true" />
      <div className="hd-layer">
        <div className="hd-label"><span className="hd-num">2</span>The job is always for sale</div>
        <div className="hd-row">
          <span className="hd-av a" style={{ width: 30, height: 30 }} />
          <span className="hd-row-main"><strong>Seat price 0.10 WETH</strong><em>Holder pays 1% a day to LPs</em></span>
          <span className="hd-buy">Buy seat</span>
        </div>
      </div>
      <div className="hd-connector" aria-hidden="true" />
      <div className="hd-layer">
        <div className="hd-label"><span className="hd-num">3</span>Neglect is slashed</div>
        <div className="hd-row">
          <UptimeRing value={0.11} size={46} />
          <span className="hd-row-main"><strong>Range Desk</strong><em>Out of range 26h · limit 24h</em></span>
          <span className="badge badge-negative"><span className="badge-dot" />Slashed · seat free</span>
        </div>
      </div>
      <span className="hd-caption">Illustration</span>
    </div>
  )
}

function Timeline() {
  const steps = [
    { t: '0h', title: 'Price leaves the range', body: 'The hook starts the vault’s out-of-range clock on the swap that moved it.', tone: 'warning' },
    { t: '3h', title: 'Curator A proposes a fix', body: 'A has done their part. Their own clock restarts.', tone: 'positive' },
    { t: '5h', title: 'Curator B approves', body: 'B is protected too. Curator C does nothing.', tone: 'positive' },
    { t: '24h+', title: 'The limit passes', body: 'Anyone can slash C. The reporter gets a bounty and LPs get the rest. A and B stay protected for 24h after their own last action.', tone: 'negative' },
  ]
  return (
    <ol className="timeline">
      {steps.map((s) => (
        <li key={s.t} className={`tl-${s.tone}`}>
          <span className="tl-time mono">{s.t}</span>
          <span className="tl-dot" aria-hidden="true" />
          <div>
            <strong>{s.title}</strong>
            <p>{s.body}</p>
          </div>
        </li>
      ))}
    </ol>
  )
}
