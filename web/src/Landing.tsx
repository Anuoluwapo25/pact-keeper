import { useEffect, useState, type ReactNode } from 'react'
import { bondAmount, bondSymbol, listCurators, listVaults, type CuratorProfile, type VaultSummary } from './lib/data'
import { DEPLOYMENT, GITHUB, NETWORK_NAME, IS_LOCAL } from './lib/config'
import { Link } from './lib/router'
import { AddrLink } from './components/Shell'
import { Avatar, Icon, Logo } from './ui'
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
  const modes = [0, 1, 2].map((m) => (vaults ?? []).filter((v) => v.config.mode === m).length)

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
            <a href="#modes">Modes</a>
            <a href="#accountability">Accountability</a>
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
            <span className="eyebrow"><span className="network-dot" />Uniswap v4 hook · Live on {NETWORK_NAME}</span>
            <h1>Delegate your liquidity. <span className="accent-text">Don’t surrender it.</span></h1>
            <p className="lp-sub">
              Pact lets you hand a Uniswap v4 position to professional curators and still keep the rules, the veto and the exit. Every limit is enforced on-chain, and curators put up a bond they lose if they neglect your position.
            </p>
            <div className="hero-ctas">
              <Link className="btn btn-primary btn-lg" to="/app">Launch app <Icon name="arrow" size={18} /></Link>
              <Link className="btn btn-secondary btn-lg" to="/create">Create a vault</Link>
            </div>
            <ul className="lp-hero-points">
              <li><Tick />Withdraw any time</li>
              <li><Tick />Rules no one can change</li>
              <li><Tick />Curators can’t touch your funds</li>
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
              <LiveStat label="Vaults" value={vaults ? String(vaults.length) : '—'} sub={vaults ? `${modes[0]} autonomous · ${modes[1]} approval · ${modes[2]} collaborative` : 'Loading'} />
              <LiveStat label="Registered curators" value={curators ? String(curators.length) : '—'} sub="Each with an on-chain record" />
              <LiveStat label="Value in vaults" value={vaults ? (quotes.size === 1 ? `${fmtNum(tvl)} ${[...quotes][0]}` : quotes.size ? 'Multiple pairs' : '0') : '—'} sub="At current pool prices" />
              <LiveStat label="Bonds at stake" value={vaults ? (bondSyms.size === 1 ? `${fmtNum(bonded)} ${[...bondSyms][0]}` : bondSyms.size ? 'Multiple tokens' : '0') : '—'} sub="Slashable for negligence" />
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ problem */}
        <section className="container lp-section">
          <div className="lp-head">
            <span className="lp-kicker">The problem</span>
            <h2>Concentrated liquidity forces a bad choice</h2>
          </div>
          <div className="lp-compare">
            <div className="lp-compare-col">
              <h3>Manage it yourself</h3>
              <p>Pick ranges, watch the price, rebalance in time, understand impermanent loss. Most LPs don’t have the time or the expertise, and an out-of-range position earns nothing.</p>
            </div>
            <div className="lp-compare-col">
              <h3>Hand it to a manager</h3>
              <p>Today that means trusting one party with broad control. They can change strategy, stop paying attention or take risks you never agreed to, and you find out afterwards.</p>
            </div>
            <div className="lp-compare-col pact">
              <h3><Logo /> Delegate with Pact</h3>
              <p>Choose curators by their on-chain record, give them exactly as much authority as you want, and decide which moves need someone else to agree. The contracts enforce all of it.</p>
            </div>
          </div>
        </section>

        {/* ------------------------------------------------ how */}
        <section className="container lp-section" id="how">
          <div className="lp-head">
            <span className="lp-kicker">How it works</span>
            <h2>Three decisions, all yours</h2>
            <p className="lp-lede">You create a vault (or join one whose terms you like). Three choices define it, and none of them can be changed behind your back.</p>
          </div>
          <div className="lp-pillars">
            <Pillar n="01" icon="users" title="Who manages it" body="Browse curators by what they have actually done: rebalances, proposals, approvals, slashes and bond at stake. Their names and descriptions are labelled as self-reported.">
              <div className="pillar-visual curators-visual">
                {(curators ?? []).slice(0, 3).map((c) => (
                  <div key={c.address} className="mini-curator">
                    <Avatar address={c.address} size={26} />
                    <span><strong>{c.name}</strong><em>{c.stats.rebalances} rebalances · {c.stats.slashes ? `slashed ${c.stats.slashes}×` : 'never slashed'}</em></span>
                  </div>
                ))}
                {!curators?.length && <div className="mini-curator muted"><span><strong>Curator directory</strong><em>On-chain record per curator</em></span></div>}
              </div>
            </Pillar>
            <Pillar n="02" icon="sliders" title="What they can do" body="Set the mandate: how narrow or wide the range can be, how often it can move, how far the price may move within a block, and how long the position may sit out of range.">
              <div className="pillar-visual">
                <div className="rule-chips">
                  <span>Width 240–1200 ticks</span>
                  <span>Rebalance ≤ every 4h</span>
                  <span>Max 1% price move in a block</span>
                  <span>Out of range ≤ 24h</span>
                </div>
              </div>
            </Pillar>
            <Pillar n="03" icon="vote" title="Who must agree" body="Let one curator act alone, approve every move yourself, or require several curators to approve each other’s proposals. However many people approve a move, it still has to follow your rules.">
              <div className="pillar-visual">
                <div className="mode-switch">
                  <span>Autonomous</span>
                  <span className="on">Approval</span>
                  <span>Collaborative</span>
                </div>
              </div>
            </Pillar>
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
            <Guarantee icon="pool" title="Only vaults touch the pool" body="The Pact hook rejects every add or remove of liquidity except by a registered vault, in its own approved range." />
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
              <ArchRow name="PactHook" role="beforeAdd/RemoveLiquidity: only registered vaults, only their range. beforeSwap: records the start-of-block price. afterSwap: runs each vault’s out-of-range clock." />
              <ArchRow name="PactVault" role="Holds the position and LP shares, and checks every mandate rule when a rebalance executes." />
              <ArchRow name="PactManager" role="Who may act: management mode, curators, bonds, proposals, approvals, slashing." />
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
            <Faq q="Why can’t I just add liquidity to a Pact pool?">Only vaults can add liquidity to Pact pools. That keeps the out-of-range accounting exact and stops anyone from interfering with vault positions. Swapping works normally.</Faq>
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
function HeroDiagram() {
  return (
    <div className="hero-diagram" aria-label="You set the rules, curators act within them, and the Uniswap v4 hook enforces them.">
      <div className="hd-layer hd-you">
        <div className="hd-label"><span className="hd-num">1</span>You set the rules</div>
        <div className="rule-chips">
          <span>Width 240–1200</span>
          <span>Cooldown 4h</span>
          <span>Out of range ≤ 24h</span>
          <span>Min bond 10</span>
        </div>
      </div>
      <div className="hd-connector" aria-hidden="true" />
      <div className="hd-layer hd-curators">
        <div className="hd-label"><span className="hd-num">2</span>Curators act within them</div>
        <div className="hd-proposal">
          <div className="hd-proposal-top">
            <span className="mono subtle">Proposal #12</span>
            <strong>0.976 – 1.024</strong>
            <span className="badge badge-warning"><span className="badge-dot" />1 of 2 approvals</span>
          </div>
          <div className="hd-approvals">
            <span className="hd-approver on"><span className="hd-av a" />Range Desk <em>proposed</em></span>
            <span className="hd-approver on"><span className="hd-av b" />Delta Works <em>approved</em></span>
            <span className="hd-approver"><span className="hd-av c" />Pact Labs <em>reviewing</em></span>
          </div>
        </div>
      </div>
      <div className="hd-connector" aria-hidden="true" />
      <div className="hd-layer hd-hook">
        <div className="hd-label"><span className="hd-num">3</span>The hook enforces them</div>
        <ul className="checks hd-checks">
          <li className="ok"><Tick />Range within mandate</li>
          <li className="ok"><Tick />Contains current price</li>
          <li className="ok"><Tick />Price stable this block</li>
        </ul>
        <span className="hd-pool">Uniswap v4 pool</span>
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
