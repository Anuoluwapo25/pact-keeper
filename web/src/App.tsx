import { useCallback, useEffect, useMemo, useState } from 'react'
import { formatUnits, isAddress, maxUint256, parseUnits, type Address, type Hash } from 'viem'
import { sepolia } from 'viem/chains'
import { ADDR, EXPLORER } from './config'
import { routerAbi, tokenAbi, vaultAbi } from './abi'
import { explainError, makePublicClient, makeWalletClient, readVault, sqrtPriceAtTick, type VaultState } from './chain'

type LogEntry = { id: number; label: string; status: 'pending' | 'ok' | 'error'; hash?: Hash; detail?: string }

const fmt = (x: bigint, dp = 4) => {
  const n = Number(formatUnits(x, 18))
  return n.toLocaleString(undefined, { maximumFractionDigits: dp })
}
const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`
const duration = (s: number) => {
  if (s <= 0) return '0s'
  const d = Math.floor(s / 86400), h = Math.floor((s % 86400) / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60
  return [d && `${d}d`, h && `${h}h`, m && `${m}m`, (!d && !h) && `${sec}s`].filter(Boolean).join(' ')
}
const roundTo = (x: number, step: number) => Math.round(x / step) * step

function initialVault(): Address {
  const fromUrl = new URLSearchParams(location.search).get('vault')
  if (fromUrl && isAddress(fromUrl)) return fromUrl
  try {
    const saved = localStorage.getItem('pact.vault')
    if (saved && isAddress(saved)) return saved
  } catch { /* storage unavailable */ }
  return ADDR.mainVault
}

export default function App() {
  const pc = useMemo(() => makePublicClient(), [])
  const [vault, setVault] = useState<Address>(initialVault)
  const [vaultInput, setVaultInput] = useState('')
  const [account, setAccount] = useState<Address>()
  const [chainOk, setChainOk] = useState(true)
  const [state, setState] = useState<VaultState>()
  const [loadError, setLoadError] = useState<string>()
  const [busy, setBusy] = useState(false)
  const [log, setLog] = useState<LogEntry[]>([])
  const [now, setNow] = useState(() => Math.floor(Date.now() / 1000))

  // form inputs
  const [dep0, setDep0] = useState('10')
  const [dep1, setDep1] = useState('10')
  const [wPct, setWPct] = useState('100')
  const [targetTick, setTargetTick] = useState('-600')
  const [newLower, setNewLower] = useState('')
  const [newUpper, setNewUpper] = useState('')
  const [bondAmt, setBondAmt] = useState('10')

  const refresh = useCallback(async () => {
    try {
      const s = await readVault(pc, vault, account)
      setState(s)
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
    try { localStorage.setItem('pact.vault', vault) } catch { /* ignore */ }
  }, [vault])

  // Wallet: pick up an already-connected account and react to account / network changes.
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

  async function connect() {
    try {
      const wc = makeWalletClient()
      const [a] = await wc.requestAddresses()
      setAccount(a)
      await ensureSepolia()
    } catch (e) {
      pushLog({ label: 'Connect wallet', status: 'error', detail: explainError(e) })
    }
  }

  async function ensureSepolia() {
    const wc = makeWalletClient()
    if ((await wc.getChainId()) !== sepolia.id) await wc.switchChain({ id: sepolia.id })
    setChainOk(true)
  }

  function pushLog(e: Omit<LogEntry, 'id'>) {
    const id = Date.now() + Math.random()
    setLog((l) => [{ ...e, id }, ...l].slice(0, 12))
    return id
  }
  const updateLog = (id: number, patch: Partial<LogEntry>) =>
    setLog((l) => l.map((x) => (x.id === id ? { ...x, ...patch } : x)))

  /** Simulates first (so reverts come back with the contract's error name), then sends and waits. */
  async function send(label: string, call: { address: Address; abi: readonly unknown[]; functionName: string; args?: readonly unknown[] }) {
    if (!account) return
    const id = pushLog({ label, status: 'pending' })
    try {
      await ensureSepolia()
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const { request } = await pc.simulateContract({ ...(call as any), account })
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const hash = await makeWalletClient().writeContract({ ...(request as any), account })
      updateLog(id, { hash })
      const receipt = await pc.waitForTransactionReceipt({ hash })
      if (receipt.status !== 'success') throw new Error('Transaction reverted')
      updateLog(id, { status: 'ok' })
      return true
    } catch (e) {
      updateLog(id, { status: 'error', detail: explainError(e) })
      return false
    } finally {
      await refresh()
    }
  }

  async function withBusy(fn: () => Promise<unknown>) {
    setBusy(true)
    try { await fn() } finally { setBusy(false) }
  }

  // ---------------------------------------------------------------- actions

  const mintTokens = () => withBusy(async () => {
    if (!state || !account) return
    const amt = parseUnits('1000', 18)
    await send(`Mint 1,000 ${state.symbols[0]}`, { address: state.key.currency0, abi: tokenAbi, functionName: 'mint', args: [account, amt] })
    await send(`Mint 1,000 ${state.symbols[1]}`, { address: state.key.currency1, abi: tokenAbi, functionName: 'mint', args: [account, amt] })
  })

  async function approveIfNeeded(i: 0 | 1, spender: Address, have: bigint, need: bigint) {
    if (!state || have >= need) return true
    const token = i === 0 ? state.key.currency0 : state.key.currency1
    return send(`Approve ${state.symbols[i]}`, { address: token, abi: tokenAbi, functionName: 'approve', args: [spender, maxUint256] })
  }

  const deposit = () => withBusy(async () => {
    if (!state?.user) return
    const a0 = parseUnits(dep0 || '0', 18), a1 = parseUnits(dep1 || '0', 18)
    if (!(await approveIfNeeded(0, vault, state.user.allowVault[0], a0))) return
    if (!(await approveIfNeeded(1, vault, state.user.allowVault[1], a1))) return
    await send('Deposit', { address: vault, abi: vaultAbi, functionName: 'deposit', args: [a0, a1] })
  })

  const withdraw = () => withBusy(async () => {
    if (!state?.user) return
    const pct = Math.min(100, Math.max(0, Number(wPct) || 0))
    const shares = pct === 100 ? state.user.shares : (state.user.shares * BigInt(Math.round(pct * 100))) / 10000n
    await send(`Withdraw ${pct}%`, { address: vault, abi: vaultAbi, functionName: 'withdraw', args: [shares] })
  })

  const pushPrice = () => withBusy(async () => {
    if (!state?.user) return
    const t = Number(targetTick)
    if (!Number.isInteger(t) || t === state.tick) return
    const zeroForOne = t < state.tick
    const i = zeroForOne ? 0 : 1
    const budget = state.user.bal[i]
    if (budget === 0n) {
      pushLog({ label: 'Swap', status: 'error', detail: `You have no ${state.symbols[i]}. Mint test tokens first.` })
      return
    }
    if (!(await approveIfNeeded(i as 0 | 1, ADDR.router, state.user.allowRouter[i], budget))) return
    await send(`Swap ${state.symbols[i]} → price to tick ${t}`, {
      address: ADDR.router,
      abi: routerAbi,
      functionName: 'swap',
      args: [state.key, { zeroForOne, amountSpecified: -budget, sqrtPriceLimitX96: sqrtPriceAtTick(t) }, { takeClaims: false, settleUsingBurn: false }, '0x'],
    })
  })

  const rebalance = () => withBusy(async () => {
    await send(`Rebalance to [${newLower}, ${newUpper})`, { address: vault, abi: vaultAbi, functionName: 'rebalance', args: [Number(newLower), Number(newUpper)] })
  })

  const postBond = () => withBusy(async () => {
    if (!state?.user) return
    const amt = parseUnits(bondAmt || '0', 18)
    const i = state.bondIsToken0 ? 0 : 1
    if (!(await approveIfNeeded(i, vault, state.user.allowVault[i], amt))) return
    await send('Post bond', { address: vault, abi: vaultAbi, functionName: 'postBond', args: [amt] })
  })

  const slash = () => withBusy(async () => {
    await send('Slash for negligence', { address: vault, abi: vaultAbi, functionName: 'slashForNegligence' })
  })

  // ---------------------------------------------------------------- derived view state

  const s = state
  const isCurator = !!(s && account && s.curator.toLowerCase() === account.toLowerCase())
  const inRange = s ? s.tick >= s.lower && s.tick < s.upper : true
  // Offset between the local clock and the chain, so the countdown ticks every second between refreshes.
  const clockSkew = useMemo(() => (s ? Math.floor(Date.now() / 1000) - s.blockTime : 0), [s])
  const nowOnChain = now - clockSkew
  const elapsed = s && s.outOfRangeSince ? Math.max(0, nowOnChain - s.outOfRangeSince) : 0
  const remaining = s ? s.maxOutOfRange - elapsed : 0
  const slashable = !!(s && !s.suspended && s.outOfRangeSince && elapsed > s.maxOutOfRange)

  let statusTone: 'good' | 'warn' | 'bad' | 'muted' = 'good'
  let statusTitle = 'Curator in good standing'
  let statusText = 'The position is in range and earning fees.'
  if (s?.suspended) {
    statusTone = 'muted'; statusTitle = 'Curator suspended'
    statusText = 'The bond was slashed for negligence. The curator can no longer rebalance. LPs can still withdraw at any time.'
  } else if (slashable) {
    statusTone = 'bad'; statusTitle = 'Slashable now'
    statusText = `Out of range for ${duration(elapsed)}, longer than the mandate's ${duration(s!.maxOutOfRange)}. Anyone can slash the curator's bond.`
  } else if (s?.outOfRangeSince) {
    statusTone = 'warn'; statusTitle = 'Out of range'
    statusText = `The curator has ${duration(remaining)} to bring the position back in range before anyone can slash the bond.`
  } else if (s && !inRange) {
    statusTone = 'warn'; statusTitle = 'Out of range'
    statusText = 'The clock starts on the next swap.'
  }

  // Suggest a mandate-compliant range centred on the current price.
  useEffect(() => {
    if (!s || newLower !== '') return
    const spacing = s.key.tickSpacing
    const half = roundTo(Math.max(s.minWidth, Math.min(s.maxWidth, 600)) / 2, spacing)
    const center = Math.floor(s.tick / spacing) * spacing
    setNewLower(String(center - half))
    setNewUpper(String(center + half))
  }, [s, newLower])

  const slashAmount = s ? (s.bond * BigInt(s.slashBps)) / 10000n : 0n
  const bounty = (slashAmount * BigInt(s?.bountyBps ?? 0)) / 10000n

  return (
    <div className="page">
      <header className="top">
        <div>
          <h1>PactLiquidity</h1>
          <p className="sub">Curated Uniswap v4 liquidity under an on-chain mandate, with a slashable curator bond.</p>
        </div>
        <div className="wallet">
          <span className="pill">Sepolia</span>
          {account ? (
            <>
              <span className="pill mono" title={account}>{short(account)}</span>
              {!chainOk && <button onClick={ensureSepolia}>Switch to Sepolia</button>}
            </>
          ) : (
            <button className="primary" onClick={connect}>Connect wallet</button>
          )}
        </div>
      </header>

      <section className="vaultbar">
        <label>Vault</label>
        <a className="mono" href={`${EXPLORER}/address/${vault}`} target="_blank" rel="noreferrer">{vault}</a>
        {vault.toLowerCase() !== ADDR.mainVault.toLowerCase() && (
          <button className="link" onClick={() => setVault(ADDR.mainVault)}>Main vault</button>
        )}
        <form onSubmit={(e) => { e.preventDefault(); if (isAddress(vaultInput)) { setVault(vaultInput); setVaultInput(''); setState(undefined) } }}>
          <input className="mono" placeholder="Open another vault (e.g. the slash-demo vault) 0x…" value={vaultInput} onChange={(e) => setVaultInput(e.target.value.trim())} />
          <button disabled={!isAddress(vaultInput)}>Open</button>
        </form>
      </section>

      {loadError && <div className="banner bad">Could not read this vault: {loadError}</div>}
      {!s && !loadError && <div className="banner">Loading vault state…</div>}

      {s && (
        <>
          <section className={`status ${statusTone}`}>
            <div>
              <h2>{statusTitle}</h2>
              <p>{statusText}</p>
            </div>
            {s.outOfRangeSince > 0 && !s.suspended && (
              <div className="clock">
                <div className="clockbar"><div style={{ width: `${Math.min(100, (elapsed / Math.max(1, s.maxOutOfRange)) * 100)}%` }} /></div>
                <span className="mono">{duration(elapsed)} / {duration(s.maxOutOfRange)}</span>
              </div>
            )}
          </section>

          <RangeBar tick={s.tick} lower={s.lower} upper={s.upper} spacing={s.key.tickSpacing} />

          <section className="grid">
            <Stat label="Price" value={`${(1.0001 ** s.tick).toFixed(4)} ${s.symbols[1]}/${s.symbols[0]}`} hint={`tick ${s.tick}`} />
            <Stat label="Vault range" value={`${s.lower} … ${s.upper}`} hint={inRange ? 'in range' : 'out of range'} />
            <Stat label="LP assets" value={`${fmt(s.assets[0])} ${s.symbols[0]}`} hint={`${fmt(s.assets[1])} ${s.symbols[1]}`} />
            <Stat label="Curator bond" value={`${fmt(s.bond)} ${s.bondIsToken0 ? s.symbols[0] : s.symbols[1]}`} hint={`minimum ${fmt(s.minBond)}`} />
            <Stat label="Curator" value={short(s.curator)} hint={isCurator ? 'that’s you' : s.suspended ? 'suspended' : 'active'} />
            <Stat label="Your shares" value={s.user ? fmt(s.user.shares) : '—'} hint={s.user && s.totalSupply > 0n ? `${((Number(s.user.shares) / Number(s.totalSupply)) * 100).toFixed(2)}% of vault` : 'connect a wallet'} />
          </section>

          <details className="mandate">
            <summary>Mandate (fixed at deployment, cannot change)</summary>
            <ul>
              <li>Range width {s.minWidth} – {s.maxWidth} ticks, aligned to tick spacing {s.key.tickSpacing}</li>
              <li>At most one rebalance every {duration(s.minInterval)}</li>
              <li>Rebalance blocked if price moved more than {(s.maxDevBps / 100).toFixed(2)}% within the block (now: {s.devBps > 10n ** 30n ? 'very large' : `${(Number(s.devBps) / 100).toFixed(2)}%`})</li>
              <li>Slashable after {duration(s.maxOutOfRange)} out of range: {s.slashBps / 100}% of the bond, {s.bountyBps / 100}% of that to the reporter</li>
              <li>Hook registration: {s.registered ? 'this vault is the only address allowed to add or remove liquidity in its pool' : 'not registered with the hook'}</li>
            </ul>
          </details>

          {!account ? (
            <div className="banner">Connect MetaMask (Sepolia) to deposit, swap, rebalance or slash.</div>
          ) : (
            <section className="actions">
              <Card title="Liquidity provider" note="Withdrawals never depend on the curator. They work even after a slash.">
                <div className="row">
                  <span className="muted">Wallet: {fmt(s.user?.bal[0] ?? 0n, 2)} {s.symbols[0]} · {fmt(s.user?.bal[1] ?? 0n, 2)} {s.symbols[1]}</span>
                  <button disabled={busy} onClick={mintTokens}>Get test tokens</button>
                </div>
                <div className="row">
                  <input value={dep0} onChange={(e) => setDep0(e.target.value)} aria-label={`${s.symbols[0]} max`} />
                  <span className="unit">{s.symbols[0]}</span>
                  <input value={dep1} onChange={(e) => setDep1(e.target.value)} aria-label={`${s.symbols[1]} max`} />
                  <span className="unit">{s.symbols[1]}</span>
                  <button className="primary" disabled={busy || s.suspended} onClick={deposit}>Deposit</button>
                </div>
                <div className="row">
                  <input value={wPct} onChange={(e) => setWPct(e.target.value)} aria-label="Withdraw percent" />
                  <span className="unit">% of shares</span>
                  <button disabled={busy || !s.user?.shares} onClick={withdraw}>Withdraw</button>
                </div>
              </Card>

              <Card title="Trader" note="Swaps move the price. Pushing it outside the vault's range starts the negligence clock.">
                <div className="row">
                  <span className="unit">Move price to tick</span>
                  <input value={targetTick} onChange={(e) => setTargetTick(e.target.value)} aria-label="Target tick" />
                  <button disabled={busy} onClick={pushPrice}>Swap</button>
                </div>
                <div className="row quick">
                  <button className="link" onClick={() => setTargetTick(String(s.lower - 300))}>below range ({s.lower - 300})</button>
                  <button className="link" onClick={() => setTargetTick(String(Math.floor((s.lower + s.upper) / 2)))}>back to middle</button>
                  <button className="link" onClick={() => setTargetTick(String(s.upper + 300))}>above range ({s.upper + 300})</button>
                </div>
              </Card>

              <Card title="Curator" note={isCurator ? 'You are the curator. Every move is checked against the mandate.' : 'Only the curator can rebalance. Try it to see the mandate reject you.'}>
                <div className="row">
                  <input value={newLower} onChange={(e) => setNewLower(e.target.value)} aria-label="New lower tick" />
                  <span className="unit">to</span>
                  <input value={newUpper} onChange={(e) => setNewUpper(e.target.value)} aria-label="New upper tick" />
                  <button disabled={busy} onClick={rebalance}>Rebalance</button>
                </div>
                <div className="row quick">
                  <button className="link" onClick={() => setNewLower('')}>suggest range around current price</button>
                </div>
                {isCurator && (
                  <div className="row">
                    <input value={bondAmt} onChange={(e) => setBondAmt(e.target.value)} aria-label="Bond amount" />
                    <span className="unit">{s.bondIsToken0 ? s.symbols[0] : s.symbols[1]}</span>
                    <button disabled={busy} onClick={postBond}>Post bond</button>
                  </div>
                )}
              </Card>

              <Card title="Anyone: report negligence" note={`Slashing takes ${fmt(slashAmount, 2)} from the bond: ${fmt(bounty, 2)} to you as a bounty, ${fmt(slashAmount - bounty, 2)} to the LPs.`}>
                <div className="row">
                  <button className={slashable ? 'danger' : ''} disabled={busy || s.suspended} onClick={slash}>
                    {s.suspended ? 'Already slashed' : slashable ? 'Slash curator' : 'Try to slash'}
                  </button>
                  {!slashable && !s.suspended && <span className="muted">It will be rejected unless the clock has run out.</span>}
                </div>
              </Card>
            </section>
          )}

          {log.length > 0 && (
            <section className="log">
              <h3>Activity</h3>
              <ul>
                {log.map((e) => (
                  <li key={e.id} className={e.status}>
                    <span className="dot" />
                    <span>{e.label}</span>
                    {e.hash && <a className="mono" href={`${EXPLORER}/tx/${e.hash}`} target="_blank" rel="noreferrer">{short(e.hash)}</a>}
                    <span className="muted">{e.status === 'pending' ? 'waiting…' : e.status === 'ok' ? 'confirmed' : e.detail}</span>
                  </li>
                ))}
              </ul>
            </section>
          )}
        </>
      )}

      <footer>
        Hook <a className="mono" href={`${EXPLORER}/address/${ADDR.hook}`} target="_blank" rel="noreferrer">{short(ADDR.hook)}</a> ·
        PoolManager <a className="mono" href={`${EXPLORER}/address/${ADDR.poolManager}`} target="_blank" rel="noreferrer">{short(ADDR.poolManager)}</a> ·
        Testnet demo, not audited
      </footer>
    </div>
  )
}

function Stat({ label, value, hint }: { label: string; value: string; hint?: string }) {
  return (
    <div className="stat">
      <span className="label">{label}</span>
      <span className="value">{value}</span>
      {hint && <span className="hint">{hint}</span>}
    </div>
  )
}

function Card({ title, note, children }: { title: string; note?: string; children: React.ReactNode }) {
  return (
    <div className="card">
      <h3>{title}</h3>
      {note && <p className="muted">{note}</p>}
      {children}
    </div>
  )
}

/** The vault's range on a tick axis, with the current price marked. */
function RangeBar({ tick, lower, upper, spacing }: { tick: number; lower: number; upper: number; spacing: number }) {
  const width = upper - lower
  const lo = Math.min(lower - width, tick - spacing * 2)
  const hi = Math.max(upper + width, tick + spacing * 2)
  const pos = (t: number) => ((t - lo) / (hi - lo)) * 100
  const inRange = tick >= lower && tick < upper
  return (
    <section className="rangebar" aria-label={`Vault range ${lower} to ${upper}, current tick ${tick}`}>
      <div className="track">
        <div className="range" style={{ left: `${pos(lower)}%`, width: `${pos(upper) - pos(lower)}%` }} />
        <div className={`marker ${inRange ? 'in' : 'out'}`} style={{ left: `${pos(tick)}%` }}>
          <span>price · {tick}</span>
        </div>
      </div>
      <div className="axis mono">
        <span style={{ left: `${pos(lower)}%` }}>{lower}</span>
        <span style={{ left: `${pos(upper)}%` }}>{upper}</span>
      </div>
    </section>
  )
}
