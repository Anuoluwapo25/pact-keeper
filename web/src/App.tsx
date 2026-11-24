import { useCallback, useEffect, useMemo, useState } from 'react'
import { isAddress, maxUint256, parseUnits, type Address, type Hash } from 'viem'
import { sepolia } from 'viem/chains'
import { ADDR, EXPLORER } from './config'
import { routerAbi, tokenAbi, vaultAbi } from './abi'
import { explainError, makePublicClient, makeWalletClient, readVault, sqrtPriceAtTick, type VaultState } from './chain'
import { Badge, Card, CopyAddress, Logo, PairIcon, Progress, RangeChart, Row, Tabs, TokenIcon, TokenInput, type Tone } from './ui'
import { fmtDuration, fmtNum, fmtPrice, fmtToken, priceAt, shortAddr, toNum, tokenColor } from './format'

type TxEntry = { id: number; label: string; status: 'pending' | 'ok' | 'error'; hash?: Hash; detail?: string }
type Call = { address: Address; abi: readonly unknown[]; functionName: string; args?: readonly unknown[] }
type Sender = (label: string, call: Call) => Promise<boolean>
type Approver = (token: Address, symbol: string, spender: Address) => Promise<boolean>

function initialVault(): Address {
  const fromUrl = new URLSearchParams(location.search).get('vault')
  return fromUrl && isAddress(fromUrl) ? fromUrl : ADDR.mainVault
}

const parse = (v: string) => {
  try { return parseUnits(v === '' || v === '.' ? '0' : v, 18) } catch { return 0n }
}

export default function App() {
  const pc = useMemo(() => makePublicClient(), [])
  const [vault] = useState<Address>(initialVault)
  const [account, setAccount] = useState<Address>()
  const [chainOk, setChainOk] = useState(true)
  const [s, setS] = useState<VaultState>()
  const [loadError, setLoadError] = useState<string>()
  const [step, setStep] = useState<string>() // label of the action in flight
  const [txs, setTxs] = useState<TxEntry[]>([])
  const [now, setNow] = useState(() => Math.floor(Date.now() / 1000))
  const [skew, setSkew] = useState(0)

  const refresh = useCallback(async () => {
    try {
      const next = await readVault(pc, vault, account)
      setS(next)
      setSkew(Math.floor(Date.now() / 1000) - next.blockTime)
      setLoadError(undefined)
    } catch (e) {
      setLoadError(explainError(e))
    }
  }, [pc, vault, account])

  useEffect(() => {
    refresh()
    const id = setInterval(refresh, 8000)
    return () => clearInterval(id)
  }, [refresh])

  useEffect(() => {
    const id = setInterval(() => setNow(Math.floor(Date.now() / 1000)), 1000)
    return () => clearInterval(id)
  }, [])

  useEffect(() => {
    const eth = window.ethereum
    if (!eth) return
    const onAccounts = (a: string[]) => setAccount(a[0] as Address | undefined)
    const onChain = (id: string) => setChainOk(Number(id) === sepolia.id)
    eth.request({ method: 'eth_accounts' }).then((a) => onAccounts(a as string[])).catch(() => {})
    eth.request({ method: 'eth_chainId' }).then((id) => onChain(id as string)).catch(() => {})
    eth.on?.('accountsChanged', onAccounts)
    eth.on?.('chainChanged', onChain)
    return () => {
      eth.removeListener?.('accountsChanged', onAccounts)
      eth.removeListener?.('chainChanged', onChain)
    }
  }, [])

  // ---------------------------------------------------------------- wallet + tx plumbing

  async function ensureSepolia() {
    const wc = makeWalletClient()
    if ((await wc.getChainId()) !== sepolia.id) await wc.switchChain({ id: sepolia.id })
    setChainOk(true)
  }

  async function connect() {
    try {
      const [a] = await makeWalletClient().requestAddresses()
      setAccount(a)
      await ensureSepolia()
    } catch (e) {
      addTx({ label: 'Connect wallet', status: 'error', detail: explainError(e) })
    }
  }

  function addTx(e: Omit<TxEntry, 'id'>) {
    const id = Date.now() + Math.random()
    setTxs((l) => [{ ...e, id }, ...l].slice(0, 8))
    return id
  }
  const patchTx = (id: number, p: Partial<TxEntry>) => setTxs((l) => l.map((x) => (x.id === id ? { ...x, ...p } : x)))

  /** Simulate (so a revert comes back with the contract's error name), send, wait for the receipt. */
  const send: Sender = async (label, call) => {
    if (!account) return false
    setStep(label)
    const id = addTx({ label, status: 'pending' })
    try {
      await ensureSepolia()
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const { request } = await pc.simulateContract({ ...(call as any), account })
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const hash = await makeWalletClient().writeContract({ ...(request as any), account })
      patchTx(id, { hash })
      const receipt = await pc.waitForTransactionReceipt({ hash })
      if (receipt.status !== 'success') throw new Error('Transaction reverted')
      patchTx(id, { status: 'ok' })
      return true
    } catch (e) {
      patchTx(id, { status: 'error', detail: explainError(e) })
      return false
    } finally {
      setStep(undefined)
      await refresh()
    }
  }

  const approve: Approver = (token, symbol, spender) =>
    send(`Approve ${symbol}`, { address: token, abi: tokenAbi, functionName: 'approve', args: [spender, maxUint256] })

  // ---------------------------------------------------------------- derived

  const busy = step !== undefined
  const isCurator = !!(s && account && s.curator.toLowerCase() === account.toLowerCase())
  const inRange = s ? s.tick >= s.lower && s.tick < s.upper : true
  const chainNow = now - skew
  const elapsed = s?.outOfRangeSince ? Math.max(0, chainNow - s.outOfRangeSince) : 0
  const slashable = !!(s && !s.suspended && s.outOfRangeSince && elapsed > s.maxOutOfRange)
  const price = s ? priceAt(s.tick) : 0
  const tvl = s ? toNum(s.assets[0]) * price + toNum(s.assets[1]) : 0
  const userFrac = s?.user && s.totalSupply > 0n ? Number(s.user.shares) / Number(s.totalSupply) : 0
  const [sym0, sym1] = s?.symbols ?? ['', '']
  const bondSym = s ? (s.bondIsToken0 ? sym0 : sym1) : ''

  let status: { tone: Tone; label: string } = { tone: 'positive', label: 'Active' }
  if (s?.suspended) status = { tone: 'neutral', label: 'Curator suspended' }
  else if (slashable) status = { tone: 'negative', label: 'Slashable' }
  else if (s && !inRange) status = { tone: 'warning', label: 'Out of range' }

  return (
    <>
      <header className="nav">
        <div className="container nav-inner">
          <a className="brand" href="/">
            <Logo />
            <span>Pact</span>
          </a>
          <nav className="nav-links" aria-label="Main">
            <a className="active" href="/">Vaults</a>
            <a href={`${EXPLORER}/address/${ADDR.hook}`} target="_blank" rel="noreferrer">Contracts</a>
          </nav>
          <div className="nav-right">
            <span className="network"><span className="network-dot" />Sepolia</span>
            {account ? (
              chainOk ? (
                <span className="account"><span className="account-avatar" />{shortAddr(account)}</span>
              ) : (
                <button className="btn btn-secondary btn-sm" onClick={ensureSepolia}>Switch network</button>
              )
            ) : (
              <button className="btn btn-primary btn-sm" onClick={connect}>Connect wallet</button>
            )}
          </div>
        </div>
      </header>

      <main className="container page">
        <div className="crumbs">
          <a href="/">Vaults</a>
          <span aria-hidden="true">/</span>
          <span>{s ? `${sym0} / ${sym1}` : 'Loading'}</span>
        </div>

        {loadError && !s && (
          <div className="notice notice-error">
            <span>Couldn’t load this vault. {loadError}</span>
            <button className="text-btn" onClick={refresh}>Retry</button>
          </div>
        )}

        {!s ? (
          !loadError && <Skeleton />
        ) : (
          <>
            <section className="vault-head">
              <div className="vault-title">
                <PairIcon a={sym0} b={sym1} size={36} />
                <div>
                  <div className="title-row">
                    <h1>{sym0} / {sym1}</h1>
                    <Badge tone={status.tone}>{status.label}</Badge>
                  </div>
                  <p className="subtle">
                    Uniswap v4 · {(s.key.fee / 10000).toFixed(2)}% fee · Curated by{' '}
                    <a className="mono" href={`${EXPLORER}/address/${s.curator}`} target="_blank" rel="noreferrer">{shortAddr(s.curator)}</a>
                    {isCurator && <span className="you">You</span>}
                  </p>
                </div>
              </div>
              <div className="vault-addr">
                <span className="subtle">Vault</span>
                <CopyAddress address={vault} href={`${EXPLORER}/address/${vault}`} />
              </div>
            </section>

            <section className="figures" aria-label="Key figures">
              <Figure label="Total value" value={`${fmtNum(tvl)} ${sym1}`} sub={`${fmtToken(s.assets[0])} ${sym0} · ${fmtToken(s.assets[1])} ${sym1}`} />
              <Figure label="Price" value={fmtPrice(price)} sub={`${sym1} per ${sym0}`} />
              <Figure label="Range" value={`${fmtPrice(priceAt(s.lower))} – ${fmtPrice(priceAt(s.upper))}`} sub={`${s.upper - s.lower} ticks wide`} />
              <Figure label="Curator bond" value={`${fmtToken(s.bond)} ${bondSym}`} sub={`Minimum ${fmtToken(s.minBond)}`} />
            </section>

            <div className="layout">
              <div className="main-col">
                <Card title="Position" action={<Badge tone={inRange ? 'positive' : 'warning'}>{inRange ? 'In range' : 'Out of range'}</Badge>}>
                  <RangeChart tick={s.tick} lower={s.lower} upper={s.upper} quote={`${sym1}/${sym0}`} />
                  <dl className="kv-grid">
                    <Row label="Min price">{fmtPrice(priceAt(s.lower))}</Row>
                    <Row label="Max price">{fmtPrice(priceAt(s.upper))}</Row>
                    <Row label="Current price">{fmtPrice(price)}</Row>
                  </dl>
                  <Composition s={s} price={price} />
                </Card>

                <Accountability
                  s={s}
                  elapsed={elapsed}
                  slashable={slashable}
                  inRange={inRange}
                  bondSym={bondSym}
                  canAct={!!account && !busy}
                  pending={step === 'Report negligence'}
                  onSlash={() => send('Report negligence', { address: vault, abi: vaultAbi, functionName: 'slashForNegligence' })}
                />

                <Card title="Mandate">
                  <p className="card-lede">Set when the vault was deployed. No one, including the curator, can change it.</p>
                  <dl className="kv-list">
                    <Row label="Range width">{s.minWidth}–{s.maxWidth} ticks, multiples of {s.key.tickSpacing}</Row>
                    <Row label="Rebalance cooldown">{fmtDuration(s.minInterval)}</Row>
                    <Row label="Max price move within a block">{(s.maxDevBps / 100).toFixed(2)}%</Row>
                    <Row label="Out-of-range limit">{fmtDuration(s.maxOutOfRange)}</Row>
                    <Row label="Slash per offense">{s.slashBps / 100}% of bond, {s.bountyBps / 100}% of that to the reporter</Row>
                    <Row label="Liquidity access">{s.registered ? 'Only this vault can add or remove liquidity in the pool' : 'Vault not registered with the hook'}</Row>
                    <Row label="Withdrawals">Always open, whatever the curator’s status</Row>
                  </dl>
                </Card>

                {txs.length > 0 && <Activity txs={txs} />}
              </div>

              <aside className="side-col">
                <ActionPanel s={s} vault={vault} account={account} chainOk={chainOk} busy={busy} step={step} connect={connect} ensureSepolia={ensureSepolia} send={send} approve={approve} />

                {account && s.user && s.user.shares > 0n && (
                  <Card title="Your position">
                    <dl className="kv-list">
                      <Row label="Value">≈ {fmtNum(tvl * userFrac)} {sym1}</Row>
                      <Row label="Share of vault">{(userFrac * 100).toFixed(2)}%</Row>
                      <Row label="Shares">{fmtToken(s.user.shares)}</Row>
                    </dl>
                  </Card>
                )}

                {isCurator && <CuratorPanel s={s} vault={vault} busy={busy} step={step} chainNow={chainNow} send={send} approve={approve} />}

                {account && <TestnetTools s={s} busy={busy} step={step} send={send} approve={approve} account={account} />}
              </aside>
            </div>
          </>
        )}
      </main>

      <footer className="container footer">
        <span>Pact · Ethereum Sepolia testnet · Unaudited</span>
        <span>
          Hook <a className="mono" href={`${EXPLORER}/address/${ADDR.hook}`} target="_blank" rel="noreferrer">{shortAddr(ADDR.hook)}</a>
          {' · '}
          PoolManager <a className="mono" href={`${EXPLORER}/address/${ADDR.poolManager}`} target="_blank" rel="noreferrer">{shortAddr(ADDR.poolManager)}</a>
        </span>
      </footer>
    </>
  )
}

// ---------------------------------------------------------------- sections

function Figure({ label, value, sub }: { label: string; value: string; sub?: string }) {
  return (
    <div className="figure">
      <span className="figure-label">{label}</span>
      <span className="figure-value">{value}</span>
      {sub && <span className="figure-sub">{sub}</span>}
    </div>
  )
}

function Composition({ s, price }: { s: VaultState; price: number }) {
  const v0 = toNum(s.assets[0]) * price
  const v1 = toNum(s.assets[1])
  const share0 = v0 + v1 > 0 ? v0 / (v0 + v1) : 0.5
  return (
    <div className="composition">
      <div className="composition-head">
        <span className="subtle">Composition</span>
      </div>
      <div className="composition-bar" aria-hidden="true">
        <span style={{ width: `${share0 * 100}%`, background: tokenColor(s.symbols[0]).fg }} />
        <span style={{ width: `${(1 - share0) * 100}%`, background: tokenColor(s.symbols[1]).fg }} />
      </div>
      <div className="composition-legend">
        <span><TokenIcon symbol={s.symbols[0]} size={16} /> {fmtToken(s.assets[0])} {s.symbols[0]} <em>{(share0 * 100).toFixed(0)}%</em></span>
        <span><TokenIcon symbol={s.symbols[1]} size={16} /> {fmtToken(s.assets[1])} {s.symbols[1]} <em>{((1 - share0) * 100).toFixed(0)}%</em></span>
      </div>
    </div>
  )
}

function Accountability(props: {
  s: VaultState
  elapsed: number
  slashable: boolean
  inRange: boolean
  bondSym: string
  canAct: boolean
  pending: boolean
  onSlash: () => void
}) {
  const { s, elapsed, slashable, inRange, bondSym, canAct, pending, onSlash } = props
  const slashAmt = (s.bond * BigInt(s.slashBps)) / 10000n
  const bounty = (slashAmt * BigInt(s.bountyBps)) / 10000n
  const counting = s.outOfRangeSince > 0 && !s.suspended
  const remaining = Math.max(0, s.maxOutOfRange - elapsed)

  let summary: string
  if (s.suspended) summary = 'The curator was slashed for negligence and can no longer rebalance. Deposits are closed. Withdrawals stay open.'
  else if (slashable) summary = `The position has been out of range for ${fmtDuration(elapsed)}, past the ${fmtDuration(s.maxOutOfRange)} limit. Anyone can report it and earn the bounty.`
  else if (counting) summary = `The position is out of range. The curator has ${fmtDuration(remaining)} to bring it back before the bond can be slashed.`
  else if (!inRange) summary = 'The position is out of range. The clock starts with the next swap.'
  else summary = 'If the position stays out of range longer than the mandate allows, anyone can slash the curator’s bond. Part goes to the reporter, the rest to LPs.'

  return (
    <Card
      title="Curator accountability"
      action={
        <button
          className={`btn btn-sm ${slashable ? 'btn-danger' : 'btn-secondary'}`}
          disabled={!canAct || !slashable}
          onClick={onSlash}
          title={s.suspended ? 'Already slashed' : !slashable ? 'Available once the out-of-range limit has passed' : undefined}
        >
          {pending ? 'Reporting…' : 'Report negligence'}
        </button>
      }
    >
      <p className="card-lede">{summary}</p>
      {counting && (
        <div className="clock">
          <div className="clock-row">
            <span>Out of range for <strong className="num">{fmtDuration(elapsed)}</strong></span>
            <span className="subtle">Limit {fmtDuration(s.maxOutOfRange)}</span>
          </div>
          <Progress value={elapsed / Math.max(1, s.maxOutOfRange)} tone={slashable ? 'negative' : 'warning'} />
        </div>
      )}
      <dl className="kv-grid">
        <Row label="Bond at stake">{fmtToken(s.bond)} {bondSym}</Row>
        <Row label="Slash amount">{fmtToken(slashAmt)} {bondSym}</Row>
        <Row label="Reporter bounty">{fmtToken(bounty)} {bondSym}</Row>
      </dl>
    </Card>
  )
}

function ActionPanel(props: {
  s: VaultState
  vault: Address
  account?: Address
  chainOk: boolean
  busy: boolean
  step?: string
  connect: () => void
  ensureSepolia: () => void
  send: Sender
  approve: Approver
}) {
  const { s, vault, account, chainOk, busy, step, connect, ensureSepolia, send, approve } = props
  const [tab, setTab] = useState<'deposit' | 'withdraw'>('deposit')
  const [a0, setA0] = useState('')
  const [a1, setA1] = useState('')
  const [pct, setPct] = useState(100)
  const [sym0, sym1] = s.symbols
  const u = s.user

  const amt0 = parse(a0), amt1 = parse(a1)
  const shares = u ? (pct >= 100 ? u.shares : (u.shares * BigInt(pct)) / 100n) : 0n
  const frac = s.totalSupply > 0n ? Number(shares) / Number(s.totalSupply) : 0
  const out0 = toNum(s.assets[0]) * frac, out1 = toNum(s.assets[1]) * frac

  // One primary button whose label walks the user through the next required step.
  let cta: { label: string; onClick?: () => void; disabled?: boolean }
  if (!account) cta = { label: 'Connect wallet', onClick: connect }
  else if (!chainOk) cta = { label: 'Switch to Sepolia', onClick: ensureSepolia }
  else if (tab === 'deposit') {
    if (s.suspended) cta = { label: 'Deposits closed', disabled: true }
    else if (s.bond < s.minBond) cta = { label: 'Curator bond below minimum', disabled: true }
    else if (amt0 === 0n && amt1 === 0n) cta = { label: 'Enter an amount', disabled: true }
    else if (u && (amt0 > u.bal[0] || amt1 > u.bal[1])) cta = { label: 'Insufficient balance', disabled: true }
    else if (u && amt0 > u.allowVault[0]) cta = { label: `Approve ${sym0}`, onClick: () => approve(s.key.currency0, sym0, vault) }
    else if (u && amt1 > u.allowVault[1]) cta = { label: `Approve ${sym1}`, onClick: () => approve(s.key.currency1, sym1, vault) }
    else cta = {
      label: 'Deposit',
      onClick: async () => {
        if (await send('Deposit', { address: vault, abi: vaultAbi, functionName: 'deposit', args: [amt0, amt1] })) { setA0(''); setA1('') }
      },
    }
  } else if (!u || u.shares === 0n) cta = { label: 'No shares to withdraw', disabled: true }
  else if (shares === 0n) cta = { label: 'Choose an amount', disabled: true }
  else cta = { label: 'Withdraw', onClick: () => send('Withdraw', { address: vault, abi: vaultAbi, functionName: 'withdraw', args: [shares] }) }

  return (
    <Card className="action-card">
      <Tabs value={tab} onChange={setTab} options={[{ value: 'deposit', label: 'Deposit' }, { value: 'withdraw', label: 'Withdraw' }]} />

      {tab === 'deposit' ? (
        <div className="stack">
          <TokenInput label="Deposit up to" symbol={sym0} value={a0} onChange={setA0} balance={u?.bal[0]} onMax={() => u && setA0(String(toNum(u.bal[0])))} />
          <TokenInput label="and up to" symbol={sym1} value={a1} onChange={setA1} balance={u?.bal[1]} onMax={() => u && setA1(String(toNum(u.bal[1])))} />
          <p className="fine">You receive shares in the vault’s current token mix. The vault takes the largest amount that fits both limits, so you may spend less of one token.</p>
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
          <p className="fine">Uncollected fees are added at withdrawal. Withdrawals never depend on the curator.</p>
        </div>
      )}

      <button className="btn btn-primary btn-block btn-lg" disabled={busy || cta.disabled} onClick={cta.onClick}>
        {busy ? `${step}…` : cta.label}
      </button>
    </Card>
  )
}

function CuratorPanel(props: { s: VaultState; vault: Address; busy: boolean; step?: string; chainNow: number; send: Sender; approve: Approver }) {
  const { s, vault, busy, step, chainNow, send, approve } = props
  const spacing = s.key.tickSpacing
  const suggest = () => {
    const half = Math.max(spacing, Math.round(Math.min(s.maxWidth, Math.max(s.minWidth, 600)) / 2 / spacing) * spacing)
    const center = Math.round(s.tick / spacing) * spacing
    return [center - half, center + half] as const
  }
  const [lo, setLo] = useState(() => String(suggest()[0]))
  const [hi, setHi] = useState(() => String(suggest()[1]))
  const [bond, setBond] = useState('')

  const l = Number(lo), h = Number(hi)
  const width = h - l
  const cooldownLeft = s.lastRebalance ? s.lastRebalance + s.minInterval - chainNow : 0
  const checks = [
    { ok: Number.isInteger(l) && Number.isInteger(h) && l % spacing === 0 && h % spacing === 0, text: `Ticks are multiples of ${spacing}` },
    { ok: width >= s.minWidth && width <= s.maxWidth, text: `Width ${s.minWidth}–${s.maxWidth} ticks (currently ${Number.isFinite(width) ? width : '—'})` },
    { ok: s.tick >= l && s.tick < h, text: 'Contains the current price' },
    { ok: cooldownLeft <= 0, text: cooldownLeft > 0 ? `Cooldown: ${fmtDuration(cooldownLeft)} left` : 'Cooldown passed' },
    { ok: Number(s.devBps) <= s.maxDevBps, text: 'Price stable within this block' },
  ]
  const allOk = checks.every((c) => c.ok) && !s.suspended
  const bondAmt = parse(bond)
  const bondIdx = s.bondIsToken0 ? 0 : 1
  const bondSym = s.symbols[bondIdx]
  const bondToken = bondIdx === 0 ? s.key.currency0 : s.key.currency1
  const needsApproval = s.user ? bondAmt > s.user.allowVault[bondIdx] : false

  return (
    <Card title="Curator" action={<span className="you">You</span>}>
      {s.suspended ? (
        <p className="card-lede">You were slashed and are suspended. You can no longer rebalance this vault.</p>
      ) : (
        <div className="stack">
          <div className="field-pair">
            <label className="field">
              <span>Lower tick</span>
              <input className="mono" value={lo} onChange={(e) => setLo(e.target.value)} />
              <small>Price {Number.isFinite(l) ? fmtPrice(priceAt(l)) : '—'}</small>
            </label>
            <label className="field">
              <span>Upper tick</span>
              <input className="mono" value={hi} onChange={(e) => setHi(e.target.value)} />
              <small>Price {Number.isFinite(h) ? fmtPrice(priceAt(h)) : '—'}</small>
            </label>
          </div>
          <button type="button" className="text-btn left" onClick={() => { const [a, b] = suggest(); setLo(String(a)); setHi(String(b)) }}>
            Centre on current price
          </button>
          <ul className="checks">
            {checks.map((c) => (
              <li key={c.text} className={c.ok ? 'ok' : 'fail'}>
                <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true">
                  {c.ok
                    ? <path d="M3 8.5l3 3 7-7" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" />
                    : <path d="M4 4l8 8M12 4l-8 8" fill="none" stroke="currentColor" strokeWidth="1.8" strokeLinecap="round" />}
                </svg>
                {c.text}
              </li>
            ))}
          </ul>
          <button className="btn btn-secondary btn-block" disabled={busy || !allOk} onClick={() => send('Rebalance', { address: vault, abi: vaultAbi, functionName: 'rebalance', args: [l, h] })}>
            {step === 'Rebalance' ? 'Rebalancing…' : 'Rebalance'}
          </button>
        </div>
      )}
      <div className="divider" />
      <div className="stack">
        <label className="field">
          <span>Add to bond</span>
          <div className="input-suffix">
            <input inputMode="decimal" placeholder="0" value={bond} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setBond(e.target.value)} />
            <span>{bondSym}</span>
          </div>
        </label>
        <button
          className="btn btn-secondary btn-block"
          disabled={busy || bondAmt === 0n}
          onClick={() => (needsApproval ? approve(bondToken, bondSym, vault) : send('Post bond', { address: vault, abi: vaultAbi, functionName: 'postBond', args: [bondAmt] }).then((ok) => ok && setBond('')))}
        >
          {needsApproval ? `Approve ${bondSym}` : step === 'Post bond' ? 'Posting…' : 'Post bond'}
        </button>
      </div>
    </Card>
  )
}

function TestnetTools(props: { s: VaultState; account: Address; busy: boolean; step?: string; send: Sender; approve: Approver }) {
  const { s, account, busy, step, send, approve } = props
  const [target, setTarget] = useState(String(s.lower - 300))
  const [sym0, sym1] = s.symbols
  const t = Number(target)

  async function mint() {
    const amt = parseUnits('1000', 18)
    await send(`Mint ${sym0}`, { address: s.key.currency0, abi: tokenAbi, functionName: 'mint', args: [account, amt] })
    await send(`Mint ${sym1}`, { address: s.key.currency1, abi: tokenAbi, functionName: 'mint', args: [account, amt] })
  }

  async function swap() {
    if (!s.user || !Number.isInteger(t) || t === s.tick) return
    const zeroForOne = t < s.tick
    const i = zeroForOne ? 0 : 1
    const budget = s.user.bal[i]
    if (budget === 0n) return
    if (s.user.allowRouter[i] < budget && !(await approve(i === 0 ? s.key.currency0 : s.key.currency1, s.symbols[i], ADDR.router))) return
    await send('Swap', {
      address: ADDR.router,
      abi: routerAbi,
      functionName: 'swap',
      args: [s.key, { zeroForOne, amountSpecified: -budget, sqrtPriceLimitX96: sqrtPriceAtTick(t) }, { takeClaims: false, settleUsingBurn: false }, '0x'],
    })
  }

  return (
    <details className="card tools">
      <summary>
        <span>Testnet tools</span>
        <svg width="14" height="14" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 6l4 4 4-4" fill="none" stroke="currentColor" strokeWidth="1.6" strokeLinecap="round" strokeLinejoin="round" /></svg>
      </summary>
      <div className="stack tools-body">
        <div className="tool-row">
          <div>
            <strong>Test tokens</strong>
            <p className="fine">Mint 1,000 {sym0} and 1,000 {sym1} to your wallet.</p>
          </div>
          <button className="btn btn-secondary btn-sm" disabled={busy} onClick={mint}>{step?.startsWith('Mint') ? 'Minting…' : 'Mint'}</button>
        </div>
        <div className="divider" />
        <div className="stack">
          <div>
            <strong>Move the price</strong>
            <p className="fine">Swap against the pool until the price reaches a tick. Outside the vault’s range ({s.lower} to {s.upper}) the curator’s clock starts.</p>
          </div>
          <div className="tool-row">
            <div className="input-suffix grow">
              <input className="mono" value={target} onChange={(e) => setTarget(e.target.value)} aria-label="Target tick" />
              <span>tick</span>
            </div>
            <button className="btn btn-secondary btn-sm" disabled={busy || !Number.isInteger(t) || t === s.tick} onClick={swap}>
              {step === 'Swap' ? 'Swapping…' : 'Swap'}
            </button>
          </div>
          <div className="chips">
            <button type="button" className="chip" onClick={() => setTarget(String(s.lower - 300))}>Below range</button>
            <button type="button" className="chip" onClick={() => setTarget(String(Math.round((s.lower + s.upper) / 2)))}>Middle</button>
            <button type="button" className="chip" onClick={() => setTarget(String(s.upper + 300))}>Above range</button>
          </div>
        </div>
      </div>
    </details>
  )
}

function Activity({ txs }: { txs: TxEntry[] }) {
  return (
    <Card title="Recent activity">
      <ul className="activity">
        {txs.map((t) => (
          <li key={t.id}>
            <span className={`status-dot ${t.status}`} aria-hidden="true" />
            <span className="activity-label">{t.label}</span>
            <span className={`activity-detail ${t.status === 'error' ? 'err' : ''}`}>
              {t.status === 'pending' ? 'Pending' : t.status === 'ok' ? 'Confirmed' : t.detail}
            </span>
            {t.hash && <a className="mono" href={`${EXPLORER}/tx/${t.hash}`} target="_blank" rel="noreferrer">{shortAddr(t.hash)}</a>}
          </li>
        ))}
      </ul>
    </Card>
  )
}

function Skeleton() {
  return (
    <div aria-busy="true" aria-label="Loading vault">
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
