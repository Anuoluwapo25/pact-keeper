import { useMemo, useState, type ReactNode } from 'react'
import type { Address, Hex } from 'viem'
import { factoryAbi } from '../generated/abis'
import { listCurators, listVaults, MODE_NAME, readVaultDetail, type Mode, type PoolKey } from '../lib/data'
import { useApp, useLoad } from '../lib/app'
import { CHAIN_ID, DEPLOYMENT, ETH_USD_FEED } from '../lib/config'
import { publicClient, readSlot0, sameAddr } from '../lib/chain'
import { navigate, Link } from '../lib/router'
import { PageHead } from '../components/Shell'
import { Avatar, Badge, Card, Check, Loading, PairIcon, ReadError, Tag } from '../ui'
import { fmtDuration, fmtPrice, shortAddr } from '../format'
import type { Market } from '../lib/market'
import { keccak256, encodeAbiParameters } from 'viem'

type PoolOption = { key: PoolKey; symbols: [string, string]; tick?: number; exists: boolean; vaults: number }

const STEPS = ['Pool', 'Rules', 'Management', 'Bonds', 'Review'] as const

const PRESETS = {
  tight: { label: 'Tight', desc: 'Narrow ranges, frequent care. More fees while in range, more work for curators.', minW: 120, maxW: 600, interval: 1, dev: 100, oor: 12, slip: 100, minDep: 8000, exp: 10000 },
  balanced: { label: 'Balanced', desc: 'A sensible default for most pairs.', minW: 240, maxW: 1200, interval: 4, dev: 100, oor: 24, slip: 200, minDep: 8000, exp: 10000 },
  wide: { label: 'Wide', desc: 'Wide ranges, rare rebalances. Fewer fees, fewer moving parts.', minW: 600, maxW: 2400, interval: 12, dev: 200, oor: 72, slip: 300, minDep: 6000, exp: 10000 },
} as const

const FEE_TIERS = [
  { fee: 500, spacing: 10 },
  { fee: 3000, spacing: 60 },
  { fee: 10000, spacing: 200 },
]

const poolIdOf = (k: PoolKey) =>
  keccak256(
    encodeAbiParameters(
      [{ type: 'address' }, { type: 'address' }, { type: 'uint24' }, { type: 'int24' }, { type: 'address' }],
      [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks],
    ),
  )

export default function CreateVault() {
  const { account, connect, send, busy, step: txStep } = useApp()
  const vaultsLoad = useLoad('vaults', listVaults, 0)
  const vaults = vaultsLoad.data
  const curatorsLoad = useLoad('curators', listCurators, 0)
  const curators = curatorsLoad.data
  const [step, setStep] = useState(0)
  const [creating, setCreating] = useState(false)

  // ---- pool
  const pairs = useMemo(() => {
    const m = new Map<string, { c0: Address; c1: Address; symbols: [string, string]; market: Market; refPool: Hex }>()
    for (const v of vaults ?? []) m.set(`${v.key.currency0}-${v.key.currency1}`, { c0: v.key.currency0, c1: v.key.currency1, symbols: v.symbols, market: v.market, refPool: v.poolId })
    return [...m.values()]
  }, [vaults])
  const [pairIdx, setPairIdx] = useState(0)
  const [fee, setFee] = useState(3000)
  const pair = pairs[pairIdx]
  const tier = FEE_TIERS.find((t) => t.fee === fee)!
  const key: PoolKey | undefined = pair && DEPLOYMENT ? { currency0: pair.c0, currency1: pair.c1, fee, tickSpacing: tier.spacing, hooks: DEPLOYMENT.hook } : undefined
  // Until a pool's first read arrives, useLoad still returns the previous pool's, so each read carries the pool it is
  // for and only a read of the pool selected now counts.
  const poolId = key ? poolIdOf(key) : undefined
  const slot0Load = useLoad(`slot0:${poolId}`, async () => (poolId ? { poolId, ...(await readSlot0(poolId)) } : undefined), 15_000)
  const slot0Read = slot0Load.data
  const slot0 = slot0Read && slot0Read.poolId === poolId ? slot0Read : undefined
  const poolExists = !!slot0 && slot0.sqrtPriceX96 > 0n
  const vaultsInPool = (vaults ?? []).filter((v) => key && v.poolId === poolIdOf(key)).length
  // A new fee tier starts at the price of an existing pool for the same pair, so the vault isn't born mispriced.
  // Without that price there is nothing safe to start from, so creating a pool waits for it.
  const refLoad = useLoad(`slot0:${pair?.refPool}`, async () => (pair ? { poolId: pair.refPool, ...(await readSlot0(pair.refPool)) } : undefined), 15_000)
  const refRead = refLoad.data
  const ref = refRead && refRead.poolId === pair?.refPool && refRead.sqrtPriceX96 > 0n ? refRead : undefined
  const tick = poolExists ? slot0!.tick : ref?.tick ?? 0
  const market = pair?.market
  const quoteIdx: 0 | 1 = market?.invert ? 0 : 1

  // ---- rules
  const [preset, setPreset] = useState<keyof typeof PRESETS | 'custom'>('balanced')
  const [minW, setMinW] = useState(240)
  const [maxW, setMaxW] = useState(1200)
  const [intervalH, setIntervalH] = useState(4)
  const [devBps, setDevBps] = useState(100)
  const [oorH, setOorH] = useState(24)
  const [slipBps, setSlipBps] = useState(200)
  const [minDepPct, setMinDepPct] = useState(80)
  const [expPct, setExpPct] = useState(100)
  const [oracleOn, setOracleOn] = useState(true)
  const [oraclePct, setOraclePct] = useState(10)
  const applyPreset = (p: keyof typeof PRESETS) => {
    const x = PRESETS[p]
    setPreset(p)
    setMinW(x.minW)
    setMaxW(x.maxW)
    setIntervalH(x.interval)
    setDevBps(x.dev)
    setOorH(x.oor)
    setSlipBps(x.slip)
    setMinDepPct(x.minDep / 100)
    setExpPct(x.exp / 100)
  }
  const sp = tier.spacing
  const initWidth = Math.min(maxW, Math.max(minW, Math.round(Math.max(minW, 600) / (2 * sp)) * 2 * sp))
  const center = Math.round(tick / sp) * sp
  const initLower = center - Math.floor(initWidth / 2 / sp) * sp
  const initUpper = initLower + Math.ceil(initWidth / sp) * sp

  // ---- management
  const [mode, setMode] = useState<Mode>(1)
  const [picked, setPicked] = useState<Address[]>([])
  const [threshold, setThreshold] = useState(1)
  const [ttlH, setTtlH] = useState(24)
  const [delayH, setDelayH] = useState(24)
  const [seatOn, setSeatOn] = useState(true)
  const [taxPct, setTaxPct] = useState(1)
  const seatBps = mode === 0 && seatOn ? Math.round(taxPct * 100) : 0
  const toggle = (a: Address) =>
    setPicked((l) => (l.some((x) => sameAddr(x, a)) ? l.filter((x) => !sameAddr(x, a)) : mode === 0 ? [a] : l.length >= 5 ? l : [...l, a]))

  // ---- bonds
  const [minBond, setMinBond] = useState('10')
  const [slashPct, setSlashPct] = useState(50)
  const [bountyPct, setBountyPct] = useState(10)
  const [bondChoice, setBondChoice] = useState<0 | 1>()
  const [perfFeePct, setPerfFeePct] = useState(10)
  const bondIdx: 0 | 1 = bondChoice ?? quoteIdx // default: bond in the pair's quote currency (e.g. USDC)
  const bond0 = bondIdx === 0
  const setBond0 = (b: boolean) => setBondChoice(b ? 0 : 1)

  // ---- validation (mirrors the contracts so the transaction won't revert)
  const ruleChecks = [
    { ok: minW > 0 && minW <= maxW, text: 'Minimum width is positive and not above the maximum' },
    { ok: initUpper - initLower >= minW && initUpper - initLower <= maxW, text: `Starting range fits the width limits (${initUpper - initLower} ticks)` },
    { ok: devBps > 0 && devBps <= 10000, text: 'Price-move limit between 0.01% and 100%' },
    { ok: oorH > 0, text: 'Out-of-range limit is set' },
    { ok: Math.round(intervalH * 3600) < Math.round(oorH * 3600), text: 'Wait between rebalances is shorter than the out-of-range limit' },
    { ok: slipBps >= 0 && slipBps <= 10000, text: 'Swap price limit between 0% (never swap) and 100%' },
    { ok: expPct > 0 && expPct <= 100, text: 'Maximum exposure above 0% and at most 100%' },
    { ok: minDepPct >= 0 && minDepPct <= expPct, text: 'Minimum deployed is not above the maximum exposure' },
    { ok: !oracleOn || (oraclePct > 0 && oraclePct <= 100), text: 'Chainlink distance limit above 0% and at most 100%' },
  ]
  const mgmtChecks = [
    { ok: mode !== 0 || picked.length === 1, text: 'Autonomous: exactly one curator' },
    { ok: mode !== 0 || !seatOn || (seatBps > 0 && seatBps <= 1000), text: 'Autonomous seat tax: above 0% and at most 10% per day' },
    { ok: mode !== 1 || picked.length >= 1, text: 'Approval: at least one curator' },
    { ok: mode !== 1 || !picked.some((a) => sameAddr(a, account)), text: 'Approval: you approve every move, so you can’t also be one of the curators' },
    { ok: mode !== 2 || picked.length >= 2, text: 'Collaborative: at least two curators' },
    { ok: mode !== 2 || (threshold >= 1 && threshold <= picked.length - 1), text: 'Collaborative: approvals needed are between 1 and the number of other curators' },
    { ok: mode === 0 || (ttlH * 3600 >= 600 && ttlH <= 720), text: 'Proposals last between 10 minutes and 30 days' },
  ].filter((c) => (mode === 0 ? c.text.startsWith('Autonomous') : mode === 1 ? c.text.startsWith('Approval') || c.text.startsWith('Proposals') : !c.text.startsWith('Autonomous') && !c.text.startsWith('Approval')))
  const bondAmt = (() => {
    try {
      return market ? market.parse(bondIdx, minBond || '0') : 0n
    } catch {
      return 0n
    }
  })()
  const bondChecks = [
    { ok: bondAmt > 0n, text: 'Minimum bond is above zero' },
    { ok: slashPct > 0 && slashPct <= 100, text: 'Slash between 1% and 100% of the bond' },
    { ok: bountyPct >= 0 && bountyPct <= 100, text: 'Bounty between 0% and 100% of the slash' },
    { ok: perfFeePct >= 0 && perfFeePct <= 20, text: 'Performance fee between 0% and 20% of the gain' },
  ]
  const poolOk = !!key && !!slot0 && vaultsInPool < 8 && (poolExists || !!ref)
  const stepOk = [poolOk, ruleChecks.every((c) => c.ok), mgmtChecks.every((c) => c.ok), bondChecks.every((c) => c.ok), true]
  const allOk = stepOk.every(Boolean)
  const failing = [[], ruleChecks, mgmtChecks, bondChecks, []][step].filter((c) => !c.ok).length
  // Step 0 says nothing when the card above already does: a failed read of the pools, or no pools at all.
  const continueBlock = step === 0
    ? !key ? (vaults || vaultsLoad.error ? undefined : 'Loading pools…')
      : !slot0 ? (slot0Load.error ? 'Couldn’t check the pool.' : 'Checking the pool…')
      : vaultsInPool >= 8 ? 'This pool already has 8 vaults.'
      : refRead?.poolId !== pair?.refPool ? (refLoad.error ? 'Couldn’t read the existing pool’s price.' : 'Checking the pool…')
      : 'No existing pool for this pair to take a starting price from.'
    : `Fix ${failing} rule${failing === 1 ? '' : 's'} above to continue.`

  const [sym0, sym1] = pair?.symbols ?? ['', '']
  // Chainlink ETH / USD guard: offered for WETH/USDC pools on networks with a feed.
  const ethFeed = ETH_USD_FEED[CHAIN_ID] as Address | undefined
  const ethUsdPair = (sym0 === 'WETH' && sym1 === 'USDC') || (sym0 === 'USDC' && sym1 === 'WETH')
  const guardOn = !!ethFeed && ethUsdPair && oracleOn
  const name = `Pact ${MODE_NAME[mode]} ${market?.base ?? sym0}/${market?.quote ?? sym1}`

  async function create() {
    if (!key || !account || !DEPLOYMENT) return
    if (!poolExists) {
      if (!ref) return
      const ok = await send('Create pool', { address: DEPLOYMENT.factory, abi: factoryAbi, functionName: 'initializePool', args: [key, ref.sqrtPriceX96] })
      if (!ok) return
    }
    const ok = await send('Create vault', {
      address: DEPLOYMENT.factory,
      abi: factoryAbi,
      functionName: 'createVault',
      args: [
        {
          key,
          minWidthTicks: minW,
          maxWidthTicks: maxW,
          minRebalanceInterval: Math.round(intervalH * 3600),
          maxPriceDeviationBps: devBps,
          maxOutOfRangeDuration: Math.round(oorH * 3600),
          maxSwapSlippageBps: slipBps,
          minDeployedBps: Math.round(minDepPct * 100),
          maxExposureBps: Math.round(expPct * 100),
          initialTickLower: initLower,
          initialTickUpper: initUpper,
          management: {
            mode,
            threshold: mode === 2 ? threshold : 0,
            proposalTtl: mode === 0 ? 0 : Math.round(ttlH * 3600),
            changeDelay: Math.round(delayH * 3600),
            minBond: bondAmt,
            slashBps: slashPct * 100,
            reporterBountyBps: bountyPct * 100,
            bondIsCurrency0: bond0,
            seatTaxBpsPerDay: seatBps,
            priceFeed: guardOn ? ethFeed! : '0x0000000000000000000000000000000000000000',
            feedPricesToken1: sym1 === 'WETH', // ETH / USD prices WETH
            maxOracleDeviationBps: guardOn ? Math.round(oraclePct * 100) : 0,
            performanceFeeBps: Math.round(perfFeePct * 100),
          },
          curators: picked,
          name,
          symbol: `p${MODE_NAME[mode].slice(0, 4).toUpperCase()}`,
        },
      ],
    })
    if (!ok) return
    const rows = await publicClient.readContract({ address: DEPLOYMENT.factory, abi: factoryAbi, functionName: 'allVaults' })
    const mine = [...rows].reverse().find((r) => sameAddr(r.owner, account))
    if (!mine) return
    // Open the vault once it can be read: right after the transaction, the RPC node may still be a block behind.
    for (let i = 0; i < 15; i++) {
      try {
        await readVaultDetail(mine.vault, account)
        break
      } catch {
        await new Promise((r) => setTimeout(r, 2000))
      }
    }
    navigate(`/vaults/${mine.vault}`)
  }

  const pctOf = (ticks: number) => ((1.0001 ** (ticks / 2) - 1) * 100).toFixed(ticks < 200 ? 2 : 1)

  return (
    <>
      <PageHead
        title="Create a vault"
        lede="Your rules, your curators, enforced by the hook."
      />

      <ol className="stepper" aria-label="Steps">
        {STEPS.map((s, i) => {
          const reachable = i <= step || stepOk.slice(0, i).every(Boolean)
          return (
            <li key={s} className={i === step ? 'current' : i < step ? 'done' : undefined}>
              <button type="button" aria-current={i === step ? 'step' : undefined} aria-disabled={!reachable || undefined} title={reachable ? undefined : 'Finish the earlier steps first'} onClick={() => reachable ? setStep(i) : undefined}>
                <span className="stepper-num" aria-hidden="true">{i < step ? '✓' : i + 1}</span>
                {s}
                {i < step && <span className="sr-only">, done</span>}
              </button>
            </li>
          )
        })}
      </ol>

      <div className="layout create-layout">
        <div className="main-col">
          {step === 0 && (
            <Card title="Choose a pool">
              <p className="card-lede">Pact vaults provide liquidity to Uniswap v4 pools that use the Pact hook. Several vaults (up to 8) can share a pool, each with its own position.</p>
              {!vaults ? (
                vaultsLoad.error ? <ReadError what="pools" load={vaultsLoad} /> : <Loading what="pools" className="sk-line" />
              ) : pairs.length === 0 ? (
                <p className="fine">No Pact pools exist yet on this network.</p>
              ) : (
                <div className="stack">
                  <div className="option-grid">
                    {pairs.map((p, i) => (
                      <button key={i} type="button" className={`option ${i === pairIdx ? 'selected' : ''}`} aria-pressed={i === pairIdx} onClick={() => setPairIdx(i)}>
                        <PairIcon a={p.market.base} b={p.market.quote} size={26} />
                        <strong>{p.market.base} / {p.market.quote}</strong>
                      </button>
                    ))}
                  </div>
                  <h3 className="mini-h">Fee tier</h3>
                  <div className="option-grid">
                    {FEE_TIERS.map((t) => (
                      <button key={t.fee} type="button" className={`option ${t.fee === fee ? 'selected' : ''}`} aria-pressed={t.fee === fee} onClick={() => setFee(t.fee)}>
                        <strong>{(t.fee / 10000).toFixed(2)}%</strong>
                        <span className="subtle">Tick spacing {t.spacing}</span>
                      </button>
                    ))}
                  </div>
                  <dl className="kv-list">
                    <div className="kv"><dt>Pool</dt><dd>{!slot0 ? <span className="subtle">{slot0Load.error ? 'Couldn’t check' : 'Checking…'}</span> : poolExists ? 'Exists' : <Badge tone="neutral">Will be created at the same price as the existing pool</Badge>}</dd></div>
                    {market && (poolExists || ref) && <div className="kv"><dt>{poolExists ? 'Current price' : 'Starting price'}</dt><dd>{fmtPrice(market.price(tick))} {market.quote} per {market.base}</dd></div>}
                    <div className="kv"><dt>Vaults in this pool</dt><dd>{vaultsInPool} of 8</dd></div>
                  </dl>
                  <ReadError what="the pool" load={slot0Load} />
                  {slot0 && !poolExists && <ReadError what="the existing pool’s price" load={refLoad} />}
                </div>
              )}
            </Card>
          )}

          {step === 1 && (
            <Card title="Set the rules (mandate)">
              <p className="card-lede">These are hard limits. Every rebalance is checked against them when it executes, whoever approved it. They can never be changed.</p>
              <div className="option-grid three">
                {(Object.keys(PRESETS) as (keyof typeof PRESETS)[]).map((p) => (
                  <button key={p} type="button" className={`option tall ${preset === p ? 'selected' : ''}`} aria-pressed={preset === p} onClick={() => applyPreset(p)}>
                    <strong>{PRESETS[p].label}</strong>
                    <span className="subtle">{PRESETS[p].desc}</span>
                  </button>
                ))}
              </div>
              <div className="form-grid">
                <NumField label="Narrowest range" suffix="ticks" value={minW} onChange={(n) => { setMinW(n); setPreset('custom') }} hint={`about ±${pctOf(minW)}% around the price`} />
                <NumField label="Widest range" suffix="ticks" value={maxW} onChange={(n) => { setMaxW(n); setPreset('custom') }} hint={`about ±${pctOf(maxW)}%`} />
                <NumField label="Wait between rebalances" suffix="hours" value={intervalH} step={0.25} onChange={(n) => { setIntervalH(n); setPreset('custom') }} hint="Stops curators from churning the position" />
                <NumField label="Max price move within a block" suffix="bps" value={devBps} onChange={(n) => { setDevBps(n); setPreset('custom') }} hint={`${(devBps / 100).toFixed(2)}%. Blocks rebalancing into a manipulated price.`} />
                <NumField label="Out-of-range limit" suffix="hours" value={oorH} step={0.5} onChange={(n) => { setOorH(n); setPreset('custom') }} hint="After this, curators who did nothing can be slashed" />
                <NumField label="Max price move of a rebalance swap" suffix="bps" value={slipBps} onChange={(n) => { setSlipBps(n); setPreset('custom') }} hint={slipBps === 0 ? 'The vault never swaps' : `${(slipBps / 100).toFixed(2)}%, plus the pool fee. Lets a rebalance buy the token its new range needs.`} />
                <NumField label="Minimum deployed" suffix="%" value={minDepPct} onChange={(n) => { setMinDepPct(n); setPreset('custom') }} hint="A rebalance must put at least this much of the vault to work, so a manager can't look active while the money sits idle" />
                <NumField label="Maximum exposure" suffix="%" value={expPct} onChange={(n) => { setExpPct(n); setPreset('custom') }} hint="A rebalance may put at most this much of the vault into the position; the rest stays as a reserve" />
                {ethFeed && ethUsdPair && (
                  <div className="field">
                    <label className="check-row">
                      <input type="checkbox" checked={oracleOn} onChange={(e) => setOracleOn(e.target.checked)} />
                      <span>Chainlink price guard</span>
                    </label>
                    {oracleOn && <NumField label="Max distance from Chainlink ETH / USD" suffix="%" value={oraclePct} step={0.5} onChange={setOraclePct} hint="A rebalance is refused while the pool price is further than this from Chainlink's, so a pool price pushed over several blocks can't steer it" />}
                  </div>
                )}
              </div>
              <ul className="checks">{ruleChecks.map((c) => <Check key={c.text} ok={c.ok}>{c.text}</Check>)}</ul>
              {market && <p className="fine">Starting range: {fmtPrice(market.range(initLower, initUpper)[0])} – {fmtPrice(market.range(initLower, initUpper)[1])} {market.quote} per {market.base}, centred on the current price.</p>}
            </Card>
          )}

          {step === 2 && (
            <>
              <Card title="How much authority do curators get?">
                <div className="mode-cards">
                  {([0, 1, 2] as Mode[]).map((m) => (
                    <button key={m} type="button" className={`mode-card ${mode === m ? 'selected' : ''}`} aria-pressed={mode === m} onClick={() => { setMode(m); if (m === 0) setPicked((l) => l.slice(0, 1)) }}>
                      <span className={`mode-dot mode-${m}`} aria-hidden="true" />
                      <strong>{MODE_NAME[m]}</strong>
                      <span className="mode-card-sub">{MODE_COPY[m].sub}</span>
                      <ul>{MODE_COPY[m].points.map((p) => <li key={p}>{p}</li>)}</ul>
                    </button>
                  ))}
                </div>
              </Card>
              <Card title={mode === 0 ? 'Choose a curator' : 'Choose curators'} action={<Link to="/curators" className="text-btn">Compare curators</Link>}>
                <p className="card-lede">{mode === 0 ? 'One curator manages the position on their own, within your rules.' : mode === 1 ? 'Curators propose moves. You approve or reject each one.' : 'Curators propose and approve each other’s moves. Nobody can approve their own.'}</p>
                {!curators ? (
                  curatorsLoad.error ? <ReadError what="curators" load={curatorsLoad} /> : <Loading what="curators" className="sk-line" />
                ) : (
                  <ul className="pick-list">
                    {curators.map((c) => {
                      const on = picked.some((x) => sameAddr(x, c.address))
                      return (
                        <li key={c.address}>
                          <button type="button" className={`pick ${on ? 'selected' : ''}`} onClick={() => toggle(c.address)} aria-pressed={on}>
                            <Avatar address={c.address} size={30} />
                            <span className="pick-main">
                              <strong>{c.name}</strong>
                              <span className="subtle mono">{shortAddr(c.address)}</span>
                            </span>
                            <span className="pick-stats">
                              <span>{c.stats.rebalances} rebalance{c.stats.rebalances === 1 ? '' : 's'}</span>
                              <span>{c.stats.activeVaults} vault{c.stats.activeVaults === 1 ? '' : 's'}</span>
                              {c.stats.slashes ? <Badge tone="negative">Slashed {c.stats.slashes}×</Badge> : <span className="subtle">Never slashed</span>}
                            </span>
                            <span className={`pick-box ${on ? 'on' : ''}`} aria-hidden="true">{on ? '✓' : ''}</span>
                          </button>
                        </li>
                      )
                    })}
                  </ul>
                )}
                {mode === 0 && (
                  <div className={`seat-option ${seatOn ? 'on' : ''}`}>
                    <label className="toggle">
                      <input type="checkbox" checked={seatOn} onChange={(e) => setSeatOn(e.target.checked)} />
                      <span className="toggle-track" aria-hidden="true"><span /></span>
                      <span>
                        <strong>Open seat (Harberger market)</strong>
                        <span className="subtle">The curator names a price for the job and pays a daily tax on it to your LPs. Anyone can buy the seat at that price, so an underperforming curator gets replaced by the market. The seat starts at 20× the minimum bond.</span>
                      </span>
                    </label>
                    {seatOn && (
                      <NumField label="Seat tax" suffix="% of price per day" value={taxPct} step={0.1} onChange={setTaxPct} hint="Higher tax means more income for LPs and seats that change hands more easily" />
                    )}
                  </div>
                )}
                <div className="form-grid">
                  {mode === 2 && (
                    <NumField label="Approvals needed" suffix={`of ${Math.max(picked.length - 1, 0)} others`} value={threshold} onChange={setThreshold} hint="From curators other than the proposer" />
                  )}
                  {mode !== 0 && <NumField label="Proposals expire after" suffix="hours" value={ttlH} step={0.5} onChange={setTtlH} hint="Stale proposals can’t be executed" />}
                  {!(mode === 0 && seatOn) && <NumField label="Curator changes take effect after" suffix="hours" value={delayH} step={1} onChange={setDelayH} hint="Your notice period for adding or removing curators. LPs can leave meanwhile." />}
                </div>
                <ul className="checks">{mgmtChecks.map((c) => <Check key={c.text} ok={c.ok}>{c.text}</Check>)}</ul>
              </Card>
            </>
          )}

          {step === 3 && (
            <Card title="Bonds and slashing">
              <p className="card-lede">Each curator posts a bond in one of the pool’s tokens. If the position stays out of range past your limit and a curator did nothing about it, anyone can slash that curator’s bond. Most of it goes to the vault’s LPs.</p>
              <div className="form-grid">
                <label className="field">
                  <span>Minimum bond per curator</span>
                  <div className="input-suffix">
                    <input inputMode="decimal" value={minBond} onChange={(e) => /^\d*\.?\d*$/.test(e.target.value) && setMinBond(e.target.value)} />
                    <span>{bond0 ? sym0 : sym1}</span>
                  </div>
                  <small>Deposits open only once every curator has posted it</small>
                </label>
                <label className="field">
                  <span>Bond token</span>
                  <select value={bond0 ? '0' : '1'} onChange={(e) => setBond0(e.target.value === '0')}>
                    <option value="0">{sym0}</option>
                    <option value="1">{sym1}</option>
                  </select>
                  <small>Must be a pool token so slashed bonds become LP assets</small>
                </label>
                <NumField label="Slash per offense" suffix="% of bond" value={slashPct} onChange={setSlashPct} />
                <NumField label="Reporter bounty" suffix="% of slash" value={bountyPct} onChange={setBountyPct} hint="Pays whoever reports the negligence" />
                <NumField label="Performance fee" suffix="% of gain" value={perfFeePct} step={1} onChange={setPerfFeePct} hint="Curators earn this share of the vault's gain over simply holding the tokens, in vault shares, with a high-water mark. 0 = no fee; at most 20%." />
              </div>
              <ul className="checks">{bondChecks.map((c) => <Check key={c.text} ok={c.ok}>{c.text}</Check>)}</ul>
            </Card>
          )}

          {step === 4 && (
            <Card title="Review">
              <div className="review-grid">
                <Review title="Pool">
                  <span className="vault-cell"><PairIcon a={market?.base ?? sym0} b={market?.quote ?? sym1} size={22} />{market?.base}/{market?.quote} · {(fee / 10000).toFixed(2)}%</span>
                  {!poolExists && <span className="subtle">The pool is created first (one extra transaction).</span>}
                </Review>
                <Review title="Rules">
                  <span>Range {minW}–{maxW} ticks · rebalance at most every {fmtDuration(intervalH * 3600)}</span>
                  <span>Price-move limit {(devBps / 100).toFixed(2)}% · out-of-range limit {fmtDuration(oorH * 3600)}</span>
                  <span>{slipBps === 0 ? 'Never swaps' : `Swaps move the price at most ${(slipBps / 100).toFixed(2)}%`} · deploys {minDepPct}–{expPct}% of the vault</span>
                  <span>{guardOn ? `Chainlink price guard: within ${oraclePct}% of ETH / USD` : 'No Chainlink price guard'}</span>
                </Review>
                <Review title="Management">
                  <span>{MODE_NAME[mode]}{seatBps ? `, open seat with ${taxPct}% daily tax to LPs` : ''}{mode === 2 ? `, ${threshold} approval${threshold === 1 ? '' : 's'} from other curators` : mode === 1 ? ', you approve every move' : ''}</span>
                  <span className="avatar-stack">{picked.map((a) => <span key={a}><Avatar address={a} size={20} /></span>)} {picked.map((a) => curators?.find((c) => sameAddr(c.address, a))?.name ?? shortAddr(a)).join(', ')}</span>
                  <span className="subtle">{mode === 0 && seatOn ? 'Curators change through the seat market' : `Curator changes after ${fmtDuration(delayH * 3600)}`}{mode !== 0 ? ` · proposals last ${fmtDuration(ttlH * 3600)}` : ''}</span>
                </Review>
                <Review title="Bonds">
                  <span>Min {minBond} {bond0 ? sym0 : sym1} per curator · slash {slashPct}% · bounty {bountyPct}%</span>
                  <span className="subtle">{perfFeePct > 0 ? `Curators earn ${perfFeePct}% of the gain over holding` : 'No performance fee'}</span>
                </Review>
              </div>
              <div className="callout">
                <Tag kind="onchain">Your guarantees</Tag>
                <ul className="bullets small">
                  <li>You and every other LP can withdraw at any time.</li>
                  <li>Curators can never move funds out of the vault. They can only move the range, within these rules.</li>
                  <li>The rules can’t be changed later, by you or anyone else.</li>
                </ul>
              </div>
            </Card>
          )}

          <div className="wizard-nav">
            <button className="btn btn-secondary" disabled={step === 0} onClick={() => setStep((s) => s - 1)}>Back</button>
            {step < STEPS.length - 1 ? (
              <>
                {!stepOk[step] && continueBlock && <span className="fine" style={{ alignSelf: 'center' }}>{continueBlock}</span>}
                <button className="btn btn-primary" disabled={!stepOk[step]} onClick={() => setStep((s) => s + 1)}>Continue</button>
              </>
            ) : !account ? (
              <button className="btn btn-primary" onClick={connect}>Connect wallet</button>
            ) : (
              <button className="btn btn-primary" disabled={!allOk || busy} onClick={() => { setCreating(true); create().finally(() => setCreating(false)) }}>{busy && creating ? `${txStep}…` : 'Create vault'}</button>
            )}
          </div>
        </div>

        <aside className="side-col">
          <Card title="Your vault" className="summary-card">
            <dl className="kv-list">
              <div className="kv"><dt>Pool</dt><dd>{market ? `${market.base}/${market.quote} ${(fee / 10000).toFixed(2)}%` : '—'}</dd></div>
              <div className="kv"><dt>Range width</dt><dd>{minW}–{maxW} ticks</dd></div>
              <div className="kv"><dt>Out-of-range limit</dt><dd>{fmtDuration(oorH * 3600)}</dd></div>
              <div className="kv"><dt>Mode</dt><dd>{MODE_NAME[mode]}{seatBps ? ' · open seat' : ''}</dd></div>
              <div className="kv"><dt>Curators</dt><dd>{picked.length || '—'}</dd></div>
              <div className="kv"><dt>Min bond</dt><dd>{minBond || '0'} {bond0 ? sym0 : sym1}</dd></div>
            </dl>
          </Card>
        </aside>
      </div>
    </>
  )
}

const MODE_COPY: Record<Mode, { sub: string; points: string[] }> = {
  0: { sub: 'One curator decides', points: ['Fastest response to price moves', 'Optional open seat: the market replaces a bad curator', 'Still bound by every rule you set'] },
  1: { sub: 'You approve each move', points: ['Nothing moves without your approval', 'Curators are never slashed for waiting on you', 'Needs you to respond in time'] },
  2: { sub: 'Curators check each other', points: ['A move needs approvals from other curators', 'No single curator can act alone', 'Only curators who did nothing get slashed'] },
}

function NumField({ label, suffix, value, onChange, hint, step = 1 }: { label: string; suffix: string; value: number; onChange: (n: number) => void; hint?: string; step?: number }) {
  return (
    <label className="field">
      <span>{label}</span>
      <div className="input-suffix">
        <input type="number" step={step} min={0} value={Number.isFinite(value) ? value : ''} onChange={(e) => onChange(Number(e.target.value))} />
        <span>{suffix}</span>
      </div>
      {hint && <small>{hint}</small>}
    </label>
  )
}

function Review({ title, children }: { title: string; children: ReactNode }) {
  return (
    <div className="review-item">
      <h3 className="mini-h">{title}</h3>
      {children}
    </div>
  )
}

export type { PoolOption }
