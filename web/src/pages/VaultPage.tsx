import { useEffect, useId, useState, type ReactNode } from 'react'
import { formatUnits, isAddress, parseUnits, zeroAddress, type Address } from 'viem'
import { managerAbi, vaultAbi } from '../generated/abis'
import { readActivity, readVaultDetail, listCurators, MODE_NAME, type CuratorSeat, type Mode, type Proposal, type VaultDetail } from '../lib/data'
import { useApp, useLoad, useNow } from '../lib/app'
import { CIRCLE_NETWORK, DEPLOYMENT, FAUCET, IS_LOCAL, IS_UNICHAIN, NETWORK_NAME, USDC_FAUCET } from '../lib/config'
import { routerAbi, sameAddr, sqrtPriceAtTick, tokenAbi } from '../lib/chain'
import { Link } from '../lib/router'
import { priceText } from '../lib/market'
import { AddrLink } from '../components/Shell'
import { ModeLabel } from './Explore'
import { PerformanceCard, SeatCard } from '../components/Perf'
import { Avatar, Badge, Card, Check, CopyAddress, Empty, Loading, PairIcon, Progress, RangeChart, ReadError, Row, Stat, TabPanel, Tabs, Tag, TokenIcon, TokenInput, type Tone } from '../ui'
import { fmtDuration, fmtNum, fmtPrice, shortAddr, tokenColor } from '../format'
import { approvalsText, vaultStatus } from '../status'
import type { VaultSummary } from '../lib/data'

/** A bond amount, in the vault's bond token decimals. */
const fmtBond = (v: VaultSummary, x: bigint) => fmtNum(v.market.amount(v.config.bondIsCurrency0 ? 0 : 1, x))
/** "low – high" in the market's quote currency. */
const fmtRange = (v: VaultSummary, lower: number, upper: number) => {
  const [a, b] = v.market.range(lower, upper)
  return `${fmtPrice(a)} – ${fmtPrice(b)}`
}
import { explorerAddress } from '../lib/config'

export default function VaultPage({ address }: { address: string }) {
  const { account } = useApp()
  const valid = isAddress(address)
  const load = useLoad(`vault:${address}:${account}`, () => readVaultDetail(address as Address, account), 8000)
  const v = load.data
  const now = useNow()
  const [skew, setSkew] = useState(0)
  // From when the read arrived, not from now: a page opening on a cached read would otherwise run chain time behind.
  const readAt = load.readAt
  useEffect(() => {
    if (v && readAt) setSkew(Math.floor(readAt / 1000) - v.blockTime)
  }, [v, readAt])
  const chainNow = now - skew

  if (!valid) return <Empty title="That isn’t an address" action={<Link className="btn btn-secondary btn-sm" to="/app">Back to vaults</Link>} />
  if (!v) return load.error ? <ReadError what="this vault" load={load} /> : <Skeleton />
  return (
    <>
      <ReadError what="this vault" load={load} />
      <Vault v={v} chainNow={chainNow} />
    </>
  )
}

type VaultTab = 'overview' | 'curators' | 'proposals' | 'rules' | 'history'
const TABS: readonly string[] = ['overview', 'curators', 'proposals', 'rules', 'history']

/** Links can open a tab and point at something on it: /vaults/0x…#curators, #proposal-3, #owner-panel, or
 *  #curator-panel (the side panel where a curator bonds and proposes, shown next to every tab). */
function tabOf(id: string, mode: Mode): VaultTab | undefined {
  if (id === 'proposals' || /^proposal-\d+$/.test(id)) return mode === 0 ? undefined : 'proposals'
  if (id === 'owner-panel') return 'curators'
  return TABS.includes(id) ? (id as VaultTab) : undefined
}
/** What to bring into view for a link's fragment: the element itself, else the panel of the tab it opened. */
function targetOf(id: string, mode: Mode): { id: string; panel?: string } | undefined {
  const t = tabOf(id, mode)
  return t ? { id, panel: `vault-panel-${t}` } : id === 'curator-panel' ? { id } : undefined
}

function Vault({ v, chainNow }: { v: VaultDetail; chainNow: number }) {
  const { account } = useApp()
  const [sym0, sym1] = v.symbols
  const bondIdx = v.config.bondIsCurrency0 ? 0 : 1
  const bondSym = v.symbols[bondIdx]
  const price = v.market.price(v.tick)
  const isOwner = sameAddr(account, v.owner)
  const mySeat = v.curators.find((c) => sameAddr(c.address, account))
  const active = v.curators.filter((c) => c.active)
  const bonded = active.reduce((s, c) => s + c.bond, 0n)
  const elapsed = v.outOfRangeSince ? Math.max(0, chainNow - v.outOfRangeSince) : 0
  const userFrac = v.user && v.totalSupply > 0n ? Number(v.user.shares) / Number(v.totalSupply) : 0

  const pending = v.proposals.filter((p) => p.status === 'pending').length
  const attention = v.curators.filter((c) => c.slashable || (c.active && c.suspended)).length
  const tabs: { value: VaultTab; label: string; count?: number; countLabel?: string }[] = [
    { value: 'overview', label: 'Overview' },
    { value: 'curators', label: v.seat ? 'Curator & seat' : 'Curators', count: attention || undefined, countLabel: attention === 1 ? 'needs attention' : 'need attention' },
    ...(v.config.mode !== 0 ? [{ value: 'proposals' as const, label: 'Proposals', count: pending || undefined, countLabel: 'pending' }] : []),
    { value: 'rules', label: 'Rules' },
    { value: 'history', label: 'History' },
  ]
  const mode = v.config.mode
  const [tab, setTabState] = useState<VaultTab>(() => tabOf(location.hash.slice(1), mode) ?? 'overview')
  const [target, setTarget] = useState(() => targetOf(location.hash.slice(1), mode))
  // Replacing the entry keeps Back leaving the vault in one step, whatever tabs were opened.
  const setTab = (t: VaultTab) => {
    setTabState(t)
    history.replaceState(null, '', t === 'overview' ? location.pathname + location.search : `#${t}`)
  }
  const go = (id: string) => {
    const t = tabOf(id, mode)
    if (t) setTab(t)
    setTarget(targetOf(id, mode))
  }
  // The router's pushState fires no event, so a fragment is read at mount (each path mounts its own page); these cover
  // Back and Forward between fragments of this page and a fragment typed into the address bar.
  useEffect(() => {
    const sync = () => {
      const id = location.hash.slice(1)
      // The curator panel sits next to every tab, so a link to it keeps the tab that is open.
      setTabState((open) => tabOf(id, mode) ?? (id === 'curator-panel' ? open : 'overview'))
      setTarget(targetOf(id, mode))
    }
    window.addEventListener('popstate', sync)
    window.addEventListener('hashchange', sync)
    return () => {
      window.removeEventListener('popstate', sync)
      window.removeEventListener('hashchange', sync)
    }
  }, [mode])
  useEffect(() => {
    if (!target) return
    setTarget(undefined)
    const el = document.getElementById(target.id) ?? (target.panel ? document.getElementById(target.panel) : null)
    if (!el) return
    window.scrollTo(0, el.getBoundingClientRect().top + window.scrollY - 12)
    if (!el.hasAttribute('tabindex')) el.setAttribute('tabindex', '-1')
    el.focus({ preventScroll: true })
  }, [target])

  const status = vaultStatus(v)

  return (
    <>
      <div className="crumbs">
        <Link to="/app">Vaults</Link>
        <span aria-hidden="true">/</span>
        <span>{v.market.base} / {v.market.quote}</span>
      </div>

      <section className="vault-head">
        <div className="vault-title">
          <PairIcon a={v.market.base} b={v.market.quote} size={40} />
          <div>
            <div className="title-row">
              <h1>{v.name}</h1>
              <Badge tone={status.tone}>{status.label}</Badge>
            </div>
            <p className="subtle">
              Uniswap v4 · {v.market.base}/{v.market.quote} · {(v.key.fee / 10000).toFixed(2)}% fee · Owner <AddrLink a={v.owner} />
              {isOwner && <span className="you">You</span>}
            </p>
          </div>
        </div>
        <div className="vault-addr">
          <span className="subtle">Vault</span>
          <CopyAddress address={v.address} href={explorerAddress(v.address) ?? '#'} />
        </div>
      </section>

      <section className="figures" aria-label="Key figures">
        <Stat label="Total value" value={`${fmtNum(v.tvl)} ${v.market.quote}`} sub={`${fmtNum(v.market.amount(0, v.assets[0]))} ${sym0} · ${fmtNum(v.market.amount(1, v.assets[1]))} ${sym1}`} />
        <Stat label="Price" value={fmtPrice(price)} sub={`${v.market.quote} per ${v.market.base}`} />
        <Stat label="Range" value={fmtRange(v, v.lower, v.upper)} sub={`${v.upper - v.lower} ticks wide`} />
        <Stat label="Curator bonds" value={`${fmtBond(v, bonded)} ${bondSym}`} sub={`${active.length} curator${active.length === 1 ? '' : 's'} · min ${fmtBond(v, v.config.minBond)} each`} />
      </section>

      <div className="layout">
        <div className="main-col">
          <Tabs id="vault" label="Vault sections" page value={tab} onChange={setTab} options={tabs} />

          <TabPanel id="vault" value={tab} className="tab-panel">
            {tab === 'overview' && (
              <>
                <PerformanceCard v={v} />
                <Card title="Position" action={<Badge tone={v.inRange ? 'positive' : 'warning'}>{v.inRange ? 'In range' : 'Out of range'}</Badge>}>
                  <RangeChart tick={v.tick} lower={v.lower} upper={v.upper} market={v.market} />
                  <dl className="kv-grid">
                    <Row label="Min price">{fmtPrice(v.market.range(v.lower, v.upper)[0])}</Row>
                    <Row label="Max price">{fmtPrice(v.market.range(v.lower, v.upper)[1])}</Row>
                    <Row label="Current price">{fmtPrice(price)}</Row>
                  </dl>
                  <Composition v={v} price={price} />
                </Card>
              </>
            )}

            {tab === 'curators' && (
              <>
                {v.seat && <SeatCard v={v} />}
                <Management v={v} chainNow={chainNow} elapsed={elapsed} bondSym={bondSym} />
                {isOwner && <OwnerPanel v={v} chainNow={chainNow} />}
              </>
            )}

            {tab === 'proposals' && <Proposals v={v} chainNow={chainNow} />}
            {tab === 'rules' && <MandateCard v={v} bondSym={bondSym} />}
            {tab === 'history' && <ActivityCard v={v} />}
          </TabPanel>
        </div>

        <aside className="side-col">
          <GetStarted v={v} />
          <ActionPanel v={v} closed={status.closed} onOwnerFix={isOwner && v.curators.some((c) => c.active && c.suspended) ? () => go('owner-panel') : undefined} />
          {account && v.user && v.user.shares > 0n && (
            <Card title="Your position">
              <dl className="kv-list">
                <Row label="Value">≈ {fmtNum(v.tvl * userFrac)} {v.market.quote}</Row>
                <Row label="Share of vault">{(userFrac * 100).toFixed(userFrac < 0.01 ? 4 : 2)}%</Row>
                <Row label={sym0}>≈ {fmtNum(v.market.amount(0, v.assets[0]) * userFrac)}</Row>
                <Row label={sym1}>≈ {fmtNum(v.market.amount(1, v.assets[1]) * userFrac)}</Row>
              </dl>
            </Card>
          )}
          {mySeat && <CuratorPanel v={v} seat={mySeat} chainNow={chainNow} />}
          {account && DEPLOYMENT?.router && <TestnetTools v={v} />}
        </aside>
      </div>
    </>
  )
}

// ---------------------------------------------------------------- position

function Composition({ v, price }: { v: VaultDetail; price: number }) {
  void price
  const v0 = v.market.value([v.assets[0], 0n], v.tick)
  const v1 = v.market.value([0n, v.assets[1]], v.tick)
  const share0 = v0 + v1 > 0 ? v0 / (v0 + v1) : 0.5
  return (
    <div className="composition">
      <div className="composition-head"><span className="subtle">Composition</span></div>
      <div className="composition-bar" aria-hidden="true">
        <span style={{ width: `${share0 * 100}%`, background: tokenColor(v.symbols[0]).fg }} />
        <span style={{ width: `${(1 - share0) * 100}%`, background: tokenColor(v.symbols[1]).fg }} />
      </div>
      <div className="composition-legend">
        <span><TokenIcon symbol={v.symbols[0]} size={16} /> {fmtNum(v.market.amount(0, v.assets[0]))} {v.symbols[0]} <em>{(share0 * 100).toFixed(0)}%</em></span>
        <span><TokenIcon symbol={v.symbols[1]} size={16} /> {fmtNum(v.market.amount(1, v.assets[1]))} {v.symbols[1]} <em>{((1 - share0) * 100).toFixed(0)}%</em></span>
      </div>
    </div>
  )
}

// ---------------------------------------------------------------- management + accountability

const MODE_EXPLAIN = [
  'One curator moves the position, within the rules.',
  'Curators propose. The owner approves.',
  'Curators propose. Other curators approve.',
]

function Management({ v, chainNow, elapsed, bondSym }: { v: VaultDetail; chainNow: number; elapsed: number; bondSym: string }) {
  const { account, send, busy } = useApp()
  const [reporting, setReporting] = useState<string>()
  const seats = v.curators.filter((c) => c.active || c.bond > 0n)
  const slashAmt = (b: bigint) => (b * BigInt(v.config.slashBps)) / 10000n
  const bounty = (b: bigint) => (slashAmt(b) * BigInt(v.config.reporterBountyBps)) / 10000n

  let summary: string
  if (v.inRange) summary = 'In range. Curators who leave it out of range too long can be slashed.'
  else if (v.outOfRangeSince === 0) summary = 'Out of range. The clock starts with the next swap.'
  else summary = `Out of range for ${fmtDuration(elapsed)} (limit ${fmtDuration(v.maxOutOfRange)}). Acting restarts a curator’s own clock.`

  return (
    <Card title="Management" action={<ModeLabel v={v} />}>
      <p className="card-lede">{MODE_EXPLAIN[v.config.mode]}</p>
      {v.outOfRangeSince > 0 && (
        <div className="clock">
          <div className="clock-row">
            <span>Out of range for <strong className="num">{fmtDuration(elapsed)}</strong></span>
            <span className="subtle">Limit {fmtDuration(v.maxOutOfRange)}</span>
          </div>
          <Progress label="Time out of range, against the limit" value={elapsed / Math.max(1, v.maxOutOfRange)} tone={elapsed > v.maxOutOfRange ? 'negative' : 'warning'} />
        </div>
      )}
      <p className="fine accountability-note">{summary}</p>

      <ul className="seat-list">
        {seats.map((c) => {
          const safeFor = c.slashableIn ? Math.max(0, c.slashableIn - Math.max(0, chainNow - v.blockTime)) : 0
          let state: ReactNode
          if (!c.active) state = <Badge tone="neutral">Removed</Badge>
          else if (c.suspended) state = <Badge tone="negative">Slashed · suspended</Badge>
          else if (c.slashable) state = <Badge tone="negative">Slashable now</Badge>
          else if (safeFor > 0) state = <Badge tone="warning">Slashable in {fmtDuration(safeFor)}</Badge>
          else if (c.bond < v.config.minBond) state = <Badge tone="warning">Bond below minimum</Badge>
          else state = <Badge tone="positive">Bonded</Badge>
          return (
            <li key={c.address} className="seat">
              <Avatar address={c.address} size={32} />
              <div className="seat-main">
                <Link to={`/curators/${c.address}`} className="seat-name">{c.name ?? shortAddr(c.address)}</Link>
                <span className="subtle mono">{shortAddr(c.address)}{sameAddr(c.address, account) && <span className="you">You</span>}</span>
              </div>
              <div className="seat-bond">
                <span className="num">{fmtBond(v, c.bond)} {bondSym}</span>
                <span className="subtle">{c.lastActionAt ? `Last action ${fmtDuration(Math.max(0, chainNow - c.lastActionAt))} ago` : 'No actions yet'}</span>
              </div>
              <div className="seat-state">
                {state}
                {c.slashable && (
                  <button
                    className="btn btn-danger btn-sm"
                    disabled={!account || busy}
                    onClick={() => {
                      setReporting(c.address)
                      send('Report negligence', { address: v.manager, abi: managerAbi, functionName: 'slash', args: [c.address] }).finally(() => setReporting(undefined))
                    }}
                    title={`Slash ${fmtBond(v, slashAmt(c.bond))} ${bondSym}; you receive ${fmtBond(v, bounty(c.bond))} ${bondSym}`}
                  >
                    {reporting === c.address ? 'Reporting…' : `Report · earn ${fmtBond(v, bounty(c.bond))}`}
                  </button>
                )}
              </div>
            </li>
          )
        })}
      </ul>
    </Card>
  )
}

// ---------------------------------------------------------------- proposals

const STATUS_TONE: Record<Proposal['status'], Tone> = { pending: 'warning', executed: 'positive', cancelled: 'neutral', expired: 'neutral', stale: 'neutral' }
const STATUS_LABEL: Record<Proposal['status'], string> = { pending: 'Waiting for approval', executed: 'Executed', cancelled: 'Cancelled', expired: 'Expired', stale: 'Superseded' }

function Proposals({ v, chainNow }: { v: VaultDetail; chainNow: number }) {
  const { account, send, busy, step } = useApp()
  const isOwner = sameAddr(account, v.owner)
  const mySeat = v.curators.find((c) => sameAddr(c.address, account) && c.active && !c.suspended)
  // A link to an older proposal (#proposal-3) opens the full list so it can be found.
  const [showAll, setShowAll] = useState(() => v.proposals.some((p) => p.status !== 'pending' && location.hash === `#proposal-${p.id}`))
  const list = showAll ? v.proposals : v.proposals.filter((p) => p.status === 'pending').concat(v.proposals.filter((p) => p.status !== 'pending').slice(0, 3))

  const cooldownLeft = v.lastRebalance ? v.lastRebalance + v.minInterval - chainNow : 0

  return (
    <Card title="Proposals" action={v.proposals.length > 4 && <button className="text-btn" onClick={() => setShowAll((s) => !s)}>{showAll ? 'Show recent' : 'Show all'}</button>}>
      <p className="card-lede">Each proposal needs {approvalsText(v)}, then anyone can execute it. Proposals expire after {fmtDuration(v.config.proposalTtl)}.</p>
      {list.length === 0 ? (
        <Empty title="No proposals yet">{mySeat ? 'Use the curator panel to propose a new range.' : 'Curators propose new ranges here.'}</Empty>
      ) : (
        <ul className="proposal-list">
          {list.map((p) => {
            const isProposer = sameAddr(p.proposer, account)
            const approved = p.approvers.some((a) => sameAddr(a, account))
            const pending = p.status === 'pending'
            const ready = pending && p.have >= p.need
            const otherCurators = v.curators.some((c) => c.active && !c.suspended && !sameAddr(c.address, p.proposer))
            // In Collaborative mode the owner's approval counts only once no other curator is active and unsuspended. An
            // owner who is an active curator approves as one, which a suspended curator can't do.
            const ownerCounts = isOwner && !otherCurators && !v.curators.some((c) => c.active && sameAddr(c.address, account))
            const canApprove = pending && !ready && !isProposer && !approved && (v.config.mode === 1 ? isOwner : !!mySeat || ownerCounts)
            const priceIn = v.tick >= p.lower && v.tick < p.upper
            // A curator's approval restarts their slashing window, so the contract takes it only for a range that could
            // execute now. The owner's approval has no such check.
            const rangeGone = v.config.mode === 2 && !!mySeat && !priceIn
            // execute re-checks the range and the vault's cooldown, so until they pass it reverts. Its in-block price
            // check is about the block it lands in, which no read can see.
            const waitsFor = !priceIn
              ? 'the price is back inside this range'
              : cooldownLeft > 0
                ? `the rebalance cooldown ends, in ${fmtDuration(cooldownLeft)}`
                : undefined
            const canExecute = ready && !!account
            const canCancel = pending && isOwner
            const left = p.deadline - chainNow
            const proposer = v.curators.find((c) => sameAddr(c.address, p.proposer))
            const superseded = p.epoch !== v.rebalanceCount
            const badge: { tone: Tone; label: string } = ready
              ? waitsFor ? { tone: 'warning', label: 'Approved' } : { tone: 'positive', label: 'Ready to execute' }
              : p.status === 'stale' && !superseded
                ? { tone: 'neutral', label: proposer?.active && proposer.suspended ? 'Proposer slashed' : 'Proposer removed' }
                : { tone: STATUS_TONE[p.status], label: STATUS_LABEL[p.status] }
            const more = p.need - p.have
            return (
              <li key={p.id} id={`proposal-${p.id}`} className={`proposal proposal-${p.status}`}>
                <div className="proposal-head">
                  <span className="mono subtle">#{p.id}</span>
                  <strong>{fmtRange(v, p.lower, p.upper)}</strong>
                  <span className="subtle">({p.upper - p.lower} ticks)</span>
                  <Badge tone={badge.tone}>{badge.label}</Badge>
                </div>
                <div className="proposal-meta subtle">
                  Proposed by <Link to={`/curators/${p.proposer}`}>{proposer?.name ?? shortAddr(p.proposer)}</Link>
                  {pending && <> · {left > 0 ? `expires in ${fmtDuration(left)}` : 'expired'}</>}
                  {p.status === 'stale' && superseded && <> · the vault was rebalanced after it was proposed</>}
                </div>
                {pending && (
                  <div className="approvals">
                    <div className="approvals-bar" role="img" aria-label={`${p.have} of ${p.need} approvals`}>
                      {Array.from({ length: Math.max(p.need, 1) }, (_, i) => <span key={i} className={i < p.have ? 'on' : undefined} />)}
                    </div>
                    <span className="subtle">{p.have} of {p.need} approval{p.need === 1 ? '' : 's'}</span>
                    <span className="avatar-stack">
                      {p.approvers.map((a) => <span key={a} title={a}><Avatar address={a} size={18} /></span>)}
                    </span>
                  </div>
                )}
                {pending && (
                  <p className="fine">
                    {ready
                      ? waitsFor
                        ? `It has the approvals it needs. Anyone can execute it once ${waitsFor}.`
                        : 'It has the approvals it needs. Anyone can execute it now.'
                      : `Needs ${more} more approval${more === 1 ? '' : 's'} from ${v.config.mode === 1 || !otherCurators ? 'the vault owner' : more === 1 ? 'another curator' : 'other curators'}. Then anyone can execute it.`}
                  </p>
                )}
                {(canApprove || canExecute || canCancel) && (
                  <div className="proposal-actions">
                    {canApprove && (
                      <button className="btn btn-primary btn-sm" disabled={busy || rangeGone} onClick={() => send(`Approve #${p.id}`, { address: v.manager, abi: managerAbi, functionName: 'approve', args: [BigInt(p.id)] })}>
                        {step === `Approve #${p.id}` ? 'Approving…' : 'Approve'}
                      </button>
                    )}
                    {canApprove && rangeGone && <span className="fine" style={{ alignSelf: 'center' }}>The price has left this range, so curators can’t approve it.</span>}
                    {canExecute && (
                      <button className="btn btn-primary btn-sm" disabled={busy || !!waitsFor} onClick={() => send(`Execute #${p.id}`, { address: v.manager, abi: managerAbi, functionName: 'execute', args: [BigInt(p.id)] })}>
                        {step === `Execute #${p.id}` ? 'Executing…' : 'Execute'}
                      </button>
                    )}
                    {canCancel && (
                      <button className="btn btn-secondary btn-sm" disabled={busy} onClick={() => send(`Cancel #${p.id}`, { address: v.manager, abi: managerAbi, functionName: 'cancel', args: [BigInt(p.id)] })}>
                        Cancel proposal
                      </button>
                    )}
                  </div>
                )}
              </li>
            )
          })}
        </ul>
      )}
    </Card>
  )
}

// ---------------------------------------------------------------- mandate

function MandateCard({ v, bondSym }: { v: VaultDetail; bondSym: string }) {
  return (
    <Card title="Mandate" action={<Tag kind="onchain">Enforced on-chain</Tag>}>
      <p className="card-lede">Set at creation. Nobody can change them.</p>
      <div className="mandate-grid">
        <div>
          <h3 className="mini-h">Every rebalance must</h3>
          <dl className="kv-list">
            <Row label="Range width">{v.minWidth}–{v.maxWidth} ticks</Row>
            <Row label="Wait between rebalances">{fmtDuration(v.minInterval)}</Row>
            <Row label="Max price move within a block">{(v.maxDevBps / 100).toFixed(2)}%</Row>
            <Row label="Contain the current price">Always</Row>
            <Row label="Swap to fund the new range">{v.maxSwapSlippageBps === 0 ? 'Never' : `Moving the price at most ${(v.maxSwapSlippageBps / 100).toFixed(2)}%`}</Row>
            <Row label="Put to work">{v.minDeployedBps / 100}–{v.maxExposureBps / 100}% of the vault</Row>
            <Row label="Chainlink price guard">
              {v.config.priceFeed === zeroAddress
                ? 'Off'
                : <>Within {v.config.maxOracleDeviationBps / 100}% of <AddrLink a={v.config.priceFeed} label="ETH / USD" />{v.oracle.guarded ? ` (now ${(v.oracle.deviationBps / 100).toFixed(1)}%)` : ' (feed unavailable: guard off)'}</>}
            </Row>
          </dl>
        </div>
        <div>
          <h3 className="mini-h">Accountability</h3>
          <dl className="kv-list">
            <Row label="Out-of-range limit">{fmtDuration(v.maxOutOfRange)}</Row>
            <Row label="Minimum bond per curator">{fmtBond(v, v.config.minBond)} {bondSym}</Row>
            <Row label="Slash per offense">{v.config.slashBps / 100}% of bond</Row>
            <Row label="Reporter bounty">{v.config.reporterBountyBps / 100}% of the slash</Row>
            <Row label="Performance fee">{v.config.performanceFeeBps === 0 ? 'None' : `${v.config.performanceFeeBps / 100}% of the gain over holding`}</Row>
          </dl>
        </div>
        <div>
          <h3 className="mini-h">Delegation</h3>
          <dl className="kv-list">
            <Row label="Mode">{MODE_NAME[v.config.mode]}</Row>
            {v.config.mode !== 0 && <Row label="Each move needs">{approvalsText(v)}</Row>}
            {v.config.mode !== 0 && <Row label="Proposals expire after">{fmtDuration(v.config.proposalTtl)}</Row>}
            {v.config.seatTaxBpsPerDay > 0
              ? <Row label="Curator changes">Through the seat market</Row>
              : <Row label="Curator changes take effect after">{v.config.changeDelay ? fmtDuration(v.config.changeDelay) : 'Immediately'}</Row>}
            <Row label="Withdrawals">Always open</Row>
          </dl>
        </div>
      </div>
    </Card>
  )
}

// ---------------------------------------------------------------- owner

function OwnerPanel({ v, chainNow }: { v: VaultDetail; chainNow: number }) {
  const { send, busy } = useApp()
  const { data: curators } = useLoad('curators', listCurators, 0)
  const [pick, setPick] = useState('')
  const [applying, setApplying] = useState<number>()
  const activeSet = new Set(v.curators.filter((c) => c.active).map((c) => c.address.toLowerCase()))
  // In Approval mode only the owner approves and nobody approves their own proposal, so the owner can't be a curator.
  const candidates = (curators ?? []).filter((c) => !activeSet.has(c.address.toLowerCase()) && !(v.config.mode === 1 && sameAddr(c.address, v.owner)))
  const noneToAdd = !!curators && candidates.length === 0
  const pending = v.changes.filter((c) => !c.done)
  const suspended = v.curators.filter((c) => c.active && c.suspended)
  const nameOf = (a: string) => curators?.find((c) => sameAddr(c.address, a))?.name ?? shortAddr(a)
  const seatMarket = v.config.seatTaxBpsPerDay > 0

  return (
    <Card title="Vault owner" id="owner-panel" action={<span className="you">You</span>}>
      <p className="card-lede">
        {seatMarket
          ? 'The seat market decides who curates this vault. You can remove a slashed holder at once.'
          : v.config.changeDelay
            ? `You can change who manages this vault. Changes take effect after ${fmtDuration(v.config.changeDelay)}, which gives LPs time to leave if they disagree. You can remove a slashed curator at once.`
            : 'You can change who manages this vault. Changes take effect immediately.'}
      </p>
      <div className="stack">
        {!seatMarket && noneToAdd && <p className="fine">Every registered curator already manages this vault.</p>}
        {!seatMarket && !noneToAdd && (
          <label className="field">
            <span>Add a curator</span>
            <div className="inline-form">
              <select value={pick} onChange={(e) => setPick(e.target.value)}>
                <option value="">Choose a registered curator…</option>
                {candidates.map((c) => <option key={c.address} value={c.address}>{c.name} · {shortAddr(c.address)}</option>)}
              </select>
              <button className="btn btn-secondary btn-sm" disabled={busy || !pick} onClick={() => send('Schedule curator change', { address: v.manager, abi: managerAbi, functionName: 'scheduleCuratorChange', args: [pick as Address, true] }).then((ok) => ok && setPick(''))}>
                Schedule
              </button>
            </div>
          </label>
        )}
        <ul className="seat-list compact">
          {v.curators.filter((c) => c.active).map((c) => (
            <li key={c.address} className="seat">
              <Avatar address={c.address} size={24} />
              <div className="seat-main"><span className="seat-name">{c.name ?? shortAddr(c.address)}</span></div>
              {c.suspended ? (
                <button className="btn btn-secondary btn-sm" disabled={busy} onClick={() => send('Remove curator', { address: v.manager, abi: managerAbi, functionName: 'removeSuspendedCurator', args: [c.address] })}>Remove now</button>
              ) : (
                !seatMarket && <button className="btn btn-secondary btn-sm" disabled={busy} onClick={() => send('Schedule curator change', { address: v.manager, abi: managerAbi, functionName: 'scheduleCuratorChange', args: [c.address, false] })}>Schedule removal</button>
              )}
            </li>
          ))}
        </ul>
        {suspended.length > 0 && <p className="fine">Deposits stay closed until slashed curators are removed.</p>}
        {pending.length > 0 && (
          <>
            <h3 className="mini-h">Scheduled changes</h3>
            <ul className="seat-list compact">
              {pending.map((c) => {
                const ready = chainNow >= c.eta
                return (
                  <li key={c.id} className="seat">
                    <Badge tone={c.add ? 'positive' : 'warning'}>{c.add ? 'Add' : 'Remove'}</Badge>
                    <div className="seat-main"><span className="seat-name">{nameOf(c.curator)}</span><span className="subtle">{ready ? 'Ready' : `In ${fmtDuration(c.eta - chainNow)}`}</span></div>
                    <button className="btn btn-primary btn-sm" disabled={busy || !ready} onClick={() => { setApplying(c.id); send('Apply change', { address: v.manager, abi: managerAbi, functionName: 'executeCuratorChange', args: [BigInt(c.id)] }).finally(() => setApplying(undefined)) }}>
                      {applying === c.id ? 'Applying…' : 'Apply'}
                    </button>
                    <button className="btn btn-secondary btn-sm" disabled={busy} onClick={() => send('Cancel change', { address: v.manager, abi: managerAbi, functionName: 'cancelCuratorChange', args: [BigInt(c.id)] })}>Cancel</button>
                  </li>
                )
              })}
            </ul>
          </>
        )}
      </div>
    </Card>
  )
}

// ---------------------------------------------------------------- activity

function ActivityCard({ v }: { v: VaultDetail }) {
  const { data, error, reload } = useLoad(`history:${v.manager}`, () => readActivity([{ vault: v.address, manager: v.manager }]), 30_000)
  const nameOf = (a?: string) => (a ? v.curators.find((c) => sameAddr(c.address, a))?.name ?? shortAddr(a) : '')
  const LABEL = { rebalanced: 'Rebalanced', proposed: 'Proposed', approved: 'Approved', cancelled: 'Cancelled', slashed: 'Slashed', bonded: 'Bonded', added: 'Curator added', removed: 'Curator removed', seatBought: 'Seat bought', seatPriced: 'Seat price set', taxPaid: 'Seat tax to LPs' } as const
  return (
    <Card title="Management history" action={<Tag kind="onchain">From events</Tag>}>
      {!data ? (
        error ? (
          <p className="fine">History isn’t available from this RPC right now. <button type="button" className="text-btn" onClick={reload}>Try again</button></p>
        ) : (
          <Loading what="history" className="sk-line" />
        )
      ) : data.length === 0 ? (
        <p className="fine">No management actions yet.</p>
      ) : (
        <ul className="activity">
          {data.slice(0, 12).map((a) => (
            <li key={`${a.tx}-${a.kind}-${a.detail}`}>
              <span className={`status-dot ${a.kind === 'slashed' ? 'error' : 'ok'}`} aria-hidden="true" />
              <span className="activity-label">{LABEL[a.kind]}</span>
              <span className="activity-detail">{nameOf(a.curator ?? a.actor)}{a.kind === 'slashed' || a.kind === 'bonded' || a.kind === 'seatBought' || a.kind === 'seatPriced' || a.kind === 'taxPaid' ? ` · ${fmtBond(v, BigInt(a.detail!))}` : a.detail ? ` · ${a.detail}` : ''}</span>
              <span className="mono subtle">#{String(a.block)}</span>
            </li>
          ))}
        </ul>
      )}
    </Card>
  )
}

// ---------------------------------------------------------------- side panels

function GetStarted({ v }: { v: VaultDetail }) {
  const { account, chainOk, connect, switchNetwork } = useApp()
  const [hidden, setHidden] = useState(() => {
    try {
      return localStorage.getItem('pact.getStarted.hidden') === '1'
    } catch {
      return false
    }
  })
  const u = v.user
  const connected = !!account && chainOk
  const hasTokens = !!u && (u.bal[0] > 0n || u.bal[1] > 0n || u.shares > 0n)
  const deposited = !!u && u.shares > 0n
  const done = [connected, hasTokens, deposited]
  const current = done.indexOf(false)
  if (hidden || current === -1) return null

  const steps: { title: string; body: ReactNode; action?: ReactNode }[] = [
    {
      title: 'Connect your wallet',
      body: IS_LOCAL ? 'Use a browser wallet connected to the local anvil chain.' : <>Use MetaMask or Rabby on {NETWORK_NAME}. You need a little test ETH for gas, from a <a href={FAUCET} target="_blank" rel="noreferrer">faucet</a>.</>,
      action: !account ? <button className="btn btn-primary btn-sm" onClick={connect}>Connect wallet</button> : !chainOk && <button className="btn btn-primary btn-sm" onClick={switchNetwork}>Switch network</button>,
    },
    {
      title: `Get test ${v.symbols[0]} and ${v.symbols[1]}`,
      body: IS_LOCAL ? 'Mint the local mock tokens. Your wallet asks you to confirm two transactions.' : `This pool uses real ${NETWORK_NAME} test tokens. You need some of each to deposit.`,
      action: <GetTokens v={v} />,
    },
    {
      title: 'Deposit',
      body: v.depositsOpen ? 'Enter amounts below, approve each token once, then deposit. You get vault shares and can withdraw at any time.' : 'Deposits are closed right now. The Deposit tab says why.',
    },
  ]

  return (
    <Card title="Get started" className="guide" action={<button className="text-btn" onClick={() => { setHidden(true); try { localStorage.setItem('pact.getStarted.hidden', '1') } catch { /* private mode */ } }}>Hide</button>}>
      <ol className="guide-steps">
        {steps.map((st, i) => {
          const state = done[i] ? 'done' : i === current ? 'current' : 'todo'
          return (
            <li key={st.title} className={state}>
              <span className="guide-dot" aria-hidden="true">
                {done[i] ? <svg width="12" height="12" viewBox="0 0 16 16"><path d="M3.5 8.5l3 3 6-7" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" /></svg> : i + 1}
              </span>
              <div className="guide-body">
                <strong>{st.title}</strong>
                {state === 'current' && (
                  <>
                    <p className="fine">{st.body}</p>
                    {st.action && <div className="guide-action">{st.action}</div>}
                  </>
                )}
              </div>
            </li>
          )
        })}
      </ol>
    </Card>
  )
}

/** How to get the pool's tokens. Local mock tokens can be minted; on Sepolia, USDC comes from Circle's faucet and
 *  WETH from wrapping test ETH. */
function GetTokens({ v, compact }: { v: VaultDetail; compact?: boolean }) {
  const { account, send, busy } = useApp()
  const [mine, setMine] = useState(false)
  const [eth, setEth] = useState('0.01')
  const baseIdx: 0 | 1 = v.market.invert ? 1 : 0
  const quoteIdx: 0 | 1 = v.market.invert ? 0 : 1
  const tokenAddr = (i: 0 | 1) => (i === 0 ? v.key.currency0 : v.key.currency1)
  const wethIdx = v.symbols.findIndex((s) => s.toUpperCase() === 'WETH') as -1 | 0 | 1
  const usdcIdx = v.symbols.findIndex((s) => s.toUpperCase() === 'USDC') as -1 | 0 | 1

  if (IS_LOCAL) {
    const mint = async () => {
      if (!account) return
      const amounts: [string, string] = ['0', '0']
      amounts[quoteIdx] = '10000'
      amounts[baseIdx] = '5'
      for (const i of [0, 1] as const) {
        const ok = await send(`Mint ${v.symbols[i]}`, { address: tokenAddr(i), abi: tokenAbi, functionName: 'mint', args: [account, parseUnits(amounts[i], v.decimals[i])] })
        if (!ok) return
      }
    }
    return (
      <div className={compact ? 'tool-row' : 'stack'}>
        {compact && (
          <div>
            <strong>Test tokens</strong>
            <p className="fine">Local mock tokens: 10,000 {v.symbols[quoteIdx]} and 5 {v.symbols[baseIdx]}.</p>
          </div>
        )}
        <button className={`btn ${compact ? 'btn-secondary' : 'btn-primary'} btn-sm`} disabled={busy} onClick={() => { setMine(true); mint().finally(() => setMine(false)) }}>
          {mine ? 'Minting…' : 'Mint test tokens'}
        </button>
      </div>
    )
  }

  const wrapAmt = (() => {
    try {
      return parseUnits(eth || '0', 18)
    } catch {
      return 0n
    }
  })()
  return (
    <div className="stack get-tokens">
      {usdcIdx !== -1 && (
        <div className="tool-row">
          <div>
            <strong>USDC</strong>
            <p className="fine">Free test USDC from Circle’s faucet. Choose {CIRCLE_NETWORK}.</p>
          </div>
          <a className="btn btn-secondary btn-sm" href={USDC_FAUCET} target="_blank" rel="noreferrer">Open faucet</a>
        </div>
      )}
      {wethIdx !== -1 && (
        <div className="tool-row">
          <div>
            <strong>WETH</strong>
            <p className="fine">Wrap test ETH. You need {NETWORK_NAME} ETH, from a <a href={FAUCET} target="_blank" rel="noreferrer">{IS_UNICHAIN ? 'bridge' : 'faucet'}</a>.</p>
          </div>
          <div className="inline-form">
            <div className="input-suffix wrap-input">
              <input inputMode="decimal" value={eth} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setEth(e.target.value)} aria-label="ETH to wrap" />
              <span>ETH</span>
            </div>
            <button
              className="btn btn-secondary btn-sm"
              disabled={busy || !account || wrapAmt === 0n}
              onClick={() => { setMine(true); send('Wrap ETH', { address: tokenAddr(wethIdx as 0 | 1), abi: tokenAbi, functionName: 'deposit', value: wrapAmt }).finally(() => setMine(false)) }}
            >
              {mine ? 'Wrapping…' : 'Wrap'}
            </button>
          </div>
        </div>
      )}
    </div>
  )
}

/** `closed` says why deposits are closed; `onOwnerFix` takes the owner to the controls that reopen them. */
function ActionPanel({ v, closed, onOwnerFix }: { v: VaultDetail; closed?: string; onOwnerFix?: () => void }) {
  const { account, chainOk, connect, switchNetwork, send, approve, busy, step } = useApp()
  const id = useId()
  const [tab, setTab] = useState<'deposit' | 'withdraw'>('deposit')
  const [a0, setA0] = useState('')
  const [a1, setA1] = useState('')
  const [pct, setPct] = useState(100)
  const [mine, setMine] = useState(false)
  const [sym0, sym1] = v.symbols
  const u = v.user
  const amt0 = v.market.parse(0, a0), amt1 = v.market.parse(1, a1)
  const shares = u ? (pct >= 100 ? u.shares : (u.shares * BigInt(pct)) / 100n) : 0n
  const frac = v.totalSupply > 0n ? Number(shares) / Number(v.totalSupply) : 0
  const out0 = v.market.amount(0, v.assets[0]) * frac, out1 = v.market.amount(1, v.assets[1]) * frac
  // Withdraw minimums: 99% of the pro-rata amounts at the last read. Withdrawing also collects pending fees, which
  // only adds to what the vault pays out, so the transaction reverts only if the price or the range moved since.
  const minOut = (i: 0 | 1) => (v.totalSupply > 0n ? (((v.assets[i] * shares) / v.totalSupply) * 99n) / 100n : 0n)

  let cta: { label: string; onClick?: () => Promise<unknown>; disabled?: boolean }
  if (!account) cta = { label: 'Connect wallet', onClick: connect }
  else if (!chainOk) cta = { label: 'Switch network', onClick: switchNetwork }
  else if (tab === 'deposit') {
    if (!v.depositsOpen) cta = { label: 'Deposits closed', disabled: true }
    else if (amt0 === 0n && amt1 === 0n) cta = { label: 'Enter an amount', disabled: true }
    else if (u && (amt0 > u.bal[0] || amt1 > u.bal[1])) cta = { label: 'Insufficient balance', disabled: true }
    else if (u && amt0 > u.allowVault[0]) cta = { label: `Approve ${sym0}`, onClick: () => approve(v.key.currency0, sym0, v.address, amt0) }
    else if (u && amt1 > u.allowVault[1]) cta = { label: `Approve ${sym1}`, onClick: () => approve(v.key.currency1, sym1, v.address, amt1) }
    else cta = {
      label: 'Deposit',
      onClick: async () => {
        // Minimum shares: 99% of what simulating this deposit mints, the same tolerance as the withdraw minimums.
        const minShares = (r: unknown) => [amt0, amt1, ((r as readonly bigint[])[0] * 99n) / 100n]
        if (await send('Deposit', { address: v.address, abi: vaultAbi, functionName: 'deposit', args: [amt0, amt1, 0n], finalArgs: minShares })) { setA0(''); setA1('') }
      },
    }
  } else if (!u || u.shares === 0n) cta = { label: 'No shares to withdraw', disabled: true }
  else if (shares === 0n) cta = { label: 'Choose an amount', disabled: true }
  else cta = { label: 'Withdraw', onClick: () => send('Withdraw', { address: v.address, abi: vaultAbi, functionName: 'withdraw', args: [shares, minOut(0), minOut(1)] }) }
  const start = cta.onClick

  return (
    <Card className="action-card">
      <Tabs id={id} label="Deposit or withdraw" value={tab} onChange={setTab} options={[{ value: 'deposit', label: 'Deposit' }, { value: 'withdraw', label: 'Withdraw' }]} />
      <TabPanel id={id} value={tab}>
        {tab === 'deposit' ? (
          <div className="stack">
            <TokenInput label="Deposit up to" symbol={sym0} value={a0} onChange={setA0} balance={u && v.market.amount(0, u.bal[0])} onMax={() => u && setA0(formatUnits(u.bal[0], v.decimals[0]))} />
            <TokenInput label="and up to" symbol={sym1} value={a1} onChange={setA1} balance={u && v.market.amount(1, u.bal[1])} onMax={() => u && setA1(formatUnits(u.bal[1], v.decimals[1]))} />
            <p className="fine">The vault takes what fits its current token mix.</p>
          </div>
        ) : (
          <div className="stack">
            <div className="withdraw-amount">
              <div className="withdraw-top">
                <span className="token-input-label">Amount</span>
                <span className="withdraw-pct num">{pct}%</span>
              </div>
              <input className="slider" type="range" min={0} max={100} step={1} value={pct} onChange={(e) => setPct(Number(e.target.value))} aria-label="Withdraw percentage" />
              <div className="chips">
                {[25, 50, 75, 100].map((p) => (
                  <button key={p} type="button" className={pct === p ? 'chip active' : 'chip'} onClick={() => setPct(p)}>{p === 100 ? 'Max' : `${p}%`}</button>
                ))}
              </div>
            </div>
            <dl className="kv-list receive">
              <Row label={<span className="token-label"><TokenIcon symbol={sym0} size={16} />{sym0}</span>}>≈ {fmtNum(out0)}</Row>
              <Row label={<span className="token-label"><TokenIcon symbol={sym1} size={16} />{sym1}</span>}>≈ {fmtNum(out1)}</Row>
            </dl>
            <p className="fine">Withdrawals never depend on the curators, their bonds or the owner.</p>
          </div>
        )}
      </TabPanel>
      <button className="btn btn-primary btn-block btn-lg" disabled={busy || cta.disabled} onClick={start && (() => { setMine(true); start().finally(() => setMine(false)) })}>
        {busy && mine ? `${step}…` : cta.label}
      </button>
      {tab === 'deposit' && closed && (
        <p className="fine" style={{ marginTop: 8 }}>
          {closed}
          {onOwnerFix && <> <button type="button" className="text-btn" onClick={onOwnerFix}>Open owner controls</button></>}
        </p>
      )}
      {busy && !mine && <p className="fine" style={{ marginTop: 8 }}>Waiting for “{step}” to finish.</p>}
    </Card>
  )
}

function CuratorPanel({ v, seat, chainNow }: { v: VaultDetail; seat: CuratorSeat; chainNow: number }) {
  const { send, approve, busy, step } = useApp()
  const spacing = v.key.tickSpacing
  // About 600 ticks wide, as a whole number of spacings within the mandate's widths, centred on the current tick.
  const suggest = () => {
    const n = Math.max(1, Math.min(Math.floor(v.maxWidth / spacing), Math.max(Math.ceil(v.minWidth / spacing), Math.round(600 / spacing))))
    const lower = Math.round(v.tick / spacing - n / 2) * spacing
    return [lower, lower + n * spacing] as const
  }
  // The range is kept as ticks, the contract's arguments. People edit it as prices: the min price row edits the lower
  // tick, or the upper one when the market quotes the pair inverted (a higher tick is then a lower price).
  const [ticks, setTicks] = useState<readonly [number, number]>(suggest)
  const [draft, setDraft] = useState<{ i: 0 | 1; text: string }>()
  const [bond, setBond] = useState('')
  const [unbond, setUnbond] = useState('')
  const [l, h] = ticks
  const width = h - l
  const cooldownLeft = v.lastRebalance ? v.lastRebalance + v.minInterval - chainNow : 0
  const autonomous = v.config.mode === 0
  const rows = (v.market.invert ? [[1, 'Min price'], [0, 'Max price']] : [[0, 'Min price'], [1, 'Max price']]) as [0 | 1, string][]
  const up = v.market.invert ? -spacing : spacing
  const setTick = (i: 0 | 1, t: number) => setTicks((x) => (i === 0 ? [t, x[1]] : [x[0], t]))
  const onGrid = (t: number) => Number.isInteger(t) && t % spacing === 0 && Math.abs(t) <= 887272
  const checks = [
    { ok: [l, h].every(onGrid), text: [l, h].every(Number.isFinite) ? `Prices are on the pool’s grid (ticks in steps of ${spacing})` : 'Both prices are numbers above zero' },
    { ok: l < h, text: 'Min price is below max price' },
    { ok: width >= v.minWidth && width <= v.maxWidth, text: `Width ${v.minWidth}–${v.maxWidth} ticks (now ${Number.isFinite(width) ? width : '—'})` },
    { ok: v.tick >= l && v.tick < h, text: 'Contains the current price' },
    ...(autonomous
      ? [
          { ok: cooldownLeft <= 0, text: cooldownLeft > 0 ? `Cooldown: ${fmtDuration(cooldownLeft)} left` : 'Cooldown passed' },
          { ok: Number(v.devBps) <= v.maxDevBps, text: 'Price stable within this block' },
        ]
      : []),
  ]
  const allOk = checks.every((c) => c.ok) && seat.active && !seat.suspended
  // The Chainlink guard doesn't disable the button: a refused rebalance still counts as the curator's action.
  const oracleBlocked = v.oracle.guarded && v.oracle.deviationBps > v.config.maxOracleDeviationBps
  const oracleCheck = v.oracle.guarded
    ? {
        ok: !oracleBlocked,
        text: oracleBlocked
          ? `Pool price ${(v.oracle.deviationBps / 100).toFixed(1)}% from Chainlink (limit ${v.config.maxOracleDeviationBps / 100}%): ${autonomous ? 'the move is refused, but your attempt counts as your action' : 'it can be proposed, but not executed until the prices agree'}`
          : `Pool price within ${v.config.maxOracleDeviationBps / 100}% of Chainlink (now ${(v.oracle.deviationBps / 100).toFixed(1)}%)`,
      }
    : undefined
  const bondIdx = v.config.bondIsCurrency0 ? 0 : 1
  const bondSym = v.symbols[bondIdx]
  const bondToken = bondIdx === 0 ? v.key.currency0 : v.key.currency1
  const bondAmt = v.market.parse(bondIdx, bond)
  const unbondAmt = v.market.parse(bondIdx, unbond)
  const needsApproval = v.user ? bondAmt > v.user.allowManager : false
  const unlockIn = seat.bondUnlockAt ? seat.bondUnlockAt - chainNow : 0

  return (
    <Card title="Curator" id="curator-panel" action={<span className="you">You</span>}>
      {!seat.active ? (
        <p className="card-lede">You were removed from this vault. You can still withdraw your bond after the delay.</p>
      ) : seat.suspended ? (
        <p className="card-lede">You were slashed and are suspended in this vault.</p>
      ) : (
        <div className="stack">
          <p className="fine">{autonomous ? 'Move the position directly. The vault checks every mandate rule.' : `Propose a new range. Once it has ${approvalsText(v)}, anyone can execute it. Proposing also restarts your negligence clock${v.proposals.some((p) => p.status === 'pending' && sameAddr(p.proposer, seat.address)) ? ', and cancels your pending proposal' : ''}.`}</p>
          {rows.map(([i, label]) => (
            <div key={i} className="field">
              <label htmlFor={`range-${i}`}>{label} <span className="subtle">({v.market.quote} per {v.market.base})</span></label>
              <div className="inline-form">
                <button type="button" className="btn btn-secondary btn-sm" aria-label={`Lower the ${label.toLowerCase()} by one step`} disabled={!Number.isFinite(ticks[i])} onClick={() => { setDraft(undefined); setTick(i, ticks[i] - up) }}>−</button>
                <input
                  id={`range-${i}`}
                  className="mono"
                  style={{ flex: '1 1 0' }}
                  inputMode="decimal"
                  aria-invalid={!onGrid(ticks[i]) || undefined}
                  aria-describedby={`range-${i}-tick`}
                  value={draft?.i === i ? draft.text : priceText(v.market, ticks[i])}
                  onChange={(e) => { setDraft({ i, text: e.target.value }); setTick(i, v.market.tickAt(Number(e.target.value), spacing)) }}
                  onBlur={() => setDraft(undefined)}
                />
                <button type="button" className="btn btn-secondary btn-sm" aria-label={`Raise the ${label.toLowerCase()} by one step`} disabled={!Number.isFinite(ticks[i])} onClick={() => { setDraft(undefined); setTick(i, ticks[i] + up) }}>+</button>
              </div>
              <small className="mono" id={`range-${i}-tick`}>Tick {Number.isFinite(ticks[i]) ? ticks[i] : '—'}</small>
            </div>
          ))}
          <button type="button" className="text-btn left" onClick={() => { setDraft(undefined); setTicks(suggest()) }}>Centre on current price</button>
          <ul className="checks">{[...checks, ...(oracleCheck ? [oracleCheck] : [])].map((c) => <Check key={c.text} ok={c.ok}>{c.text}</Check>)}</ul>
          <button
            className="btn btn-primary btn-block"
            disabled={busy || !allOk}
            onClick={() => send(autonomous ? 'Rebalance' : 'Propose', { address: v.manager, abi: managerAbi, functionName: autonomous ? 'rebalance' : 'propose', args: [l, h] })}
          >
            {step === 'Rebalance' ? 'Rebalancing…' : step === 'Propose' ? 'Proposing…' : autonomous ? 'Rebalance' : 'Propose range'}
          </button>
        </div>
      )}
      <div className="divider" />
      <div className="stack">
        <dl className="kv-list">
          <Row label="Your bond">{fmtBond(v, seat.bond)} {bondSym}</Row>
          {seat.pendingWithdrawal > 0n && <Row label="Withdrawal requested">{fmtBond(v, seat.pendingWithdrawal)} {bondSym} · {unlockIn > 0 ? `unlocks in ${fmtDuration(unlockIn)}` : 'unlocked'}</Row>}
        </dl>
        {seat.active && !seat.suspended && (
          <>
            <label className="fine" htmlFor="bond-add">Add to your bond</label>
            <div className="inline-form">
              <div className="input-suffix grow">
                <input id="bond-add" inputMode="decimal" placeholder="0.0" value={bond} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setBond(e.target.value)} />
                <span>{bondSym}</span>
              </div>
              <button
                className="btn btn-secondary btn-sm"
                disabled={busy || bondAmt === 0n}
                onClick={() => (needsApproval ? approve(bondToken, bondSym, v.manager, bondAmt) : send('Post bond', { address: v.manager, abi: managerAbi, functionName: 'postBond', args: [bondAmt] }).then((ok) => ok && setBond('')))}
              >
                {needsApproval ? `Approve ${bondSym}` : 'Post bond'}
              </button>
            </div>
          </>
        )}
        {seat.bond > 0n && (
          seat.pendingWithdrawal > 0n && unlockIn <= 0 ? (
            <>
              <button className="btn btn-secondary btn-block" disabled={busy || seat.slashable} onClick={() => send('Withdraw bond', { address: v.manager, abi: managerAbi, functionName: 'executeBondWithdrawal' })}>Withdraw bond</button>
              {seat.slashable && <p className="fine">You can be slashed right now, so the bond can’t be paid out until that changes.</p>}
            </>
          ) : (
            <>
              <label className="fine" htmlFor="bond-request">Request a withdrawal, up to {fmtBond(v, seat.bond)} {bondSym}</label>
              <div className="inline-form">
                <div className="input-suffix grow">
                  <input id="bond-request" inputMode="decimal" placeholder="0.0" value={unbond} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setUnbond(e.target.value)} />
                  <span>{bondSym}</span>
                </div>
                <button className="btn btn-secondary btn-sm" disabled={busy || unbondAmt === 0n || unbondAmt > seat.bond} onClick={() => send('Request bond withdrawal', { address: v.manager, abi: managerAbi, functionName: 'requestBondWithdrawal', args: [unbondAmt] }).then((ok) => ok && setUnbond(''))}>
                  Request
                </button>
              </div>
            </>
          )
        )}
        <p className="fine">Bond withdrawals wait 7 days and stay slashable until paid out.</p>
      </div>
    </Card>
  )
}

function TestnetTools({ v }: { v: VaultDetail }) {
  const { send, approve, busy, step } = useApp()
  const [target, setTarget] = useState(String(v.lower - 300))
  const t = Number(target)
  const router = DEPLOYMENT!.router!

  async function swap() {
    if (!v.user || !Number.isInteger(t) || t === v.tick) return
    const zeroForOne = t < v.tick
    const i = zeroForOne ? 0 : 1
    const budget = v.user.bal[i]
    if (budget === 0n) return
    if (v.user.allowRouter[i] < budget && !(await approve(i === 0 ? v.key.currency0 : v.key.currency1, v.symbols[i], router, budget))) return
    await send('Swap', {
      address: router,
      abi: routerAbi,
      functionName: 'swap',
      args: [v.key, { zeroForOne, amountSpecified: -budget, sqrtPriceLimitX96: sqrtPriceAtTick(t) }, { takeClaims: false, settleUsingBurn: false }, '0x'],
    })
  }

  return (
    <details className="card tools">
      <summary>
        <span>Testnet tools <Tag kind="demo" /></span>
        <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
      </summary>
      <div className="stack tools-body">
        <GetTokens v={v} compact />
        <div className="divider" />
        <div className="stack">
          <div>
            <strong>Move the price</strong>
            <p className="fine">Swap against the pool until the price reaches a tick. This moves every vault in the pool. Outside a vault’s range ({v.lower} to {v.upper}) its clock starts.</p>
          </div>
          <div className="tool-row">
            <div className="input-suffix grow">
              <input className="mono" value={target} onChange={(e) => setTarget(e.target.value)} aria-label="Target tick" />
              <span>tick</span>
            </div>
            <button className="btn btn-secondary btn-sm" disabled={busy || !Number.isInteger(t) || t === v.tick} onClick={swap}>{step === 'Swap' ? 'Swapping…' : 'Swap'}</button>
          </div>
          <div className="chips">
            <button type="button" className="chip" onClick={() => setTarget(String(v.lower - 300))}>Below range</button>
            <button type="button" className="chip" onClick={() => setTarget(String(Math.round((v.lower + v.upper) / 2)))}>Middle</button>
            <button type="button" className="chip" onClick={() => setTarget(String(v.upper + 300))}>Above range</button>
          </div>
        </div>
      </div>
    </details>
  )
}

function Skeleton() {
  return (
    <div aria-busy="true" aria-label="Loading vault">
      <span className="sr-only" role="status">Loading the vault…</span>
      <div className="sk sk-title" />
      <div className="figures">
        {[0, 1, 2, 3].map((i) => (
          <div key={i} className="figure"><div className="sk sk-line" /><div className="sk sk-big" /></div>
        ))}
      </div>
      <div className="layout">
        <div className="main-col"><div className="card"><div className="sk sk-chart" /></div></div>
        <aside className="side-col"><div className="card"><div className="sk sk-chart" /></div></aside>
      </div>
    </div>
  )
}


