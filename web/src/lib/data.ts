import type { Address, Hex } from 'viem'
import { factoryAbi, hookAbi, managerAbi, registryAbi, vaultAbi } from '../generated/abis'
import { DEPLOYMENT } from './config'
import { publicClient as pc, readSlot0, sameAddr, tokenAbi } from './chain'
import { makeMarket, type Market } from './market'

// ---------------------------------------------------------------- types

export type Mode = 0 | 1 | 2
export const MODE = { Autonomous: 0, Approval: 1, Collaborative: 2 } as const
export const MODE_NAME = ['Autonomous', 'Approval', 'Collaborative'] as const
export const MODE_SHORT = ['One curator decides', 'You approve each move', 'Curators approve each other'] as const

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address }

export type ManagerConfig = {
  mode: Mode
  threshold: number
  proposalTtl: number
  changeDelay: number
  minBond: bigint
  slashBps: number
  reporterBountyBps: number
  bondIsCurrency0: boolean
  /** Harberger seat tax per day in bps of the seat price; 0 = no seat market. */
  seatTaxBpsPerDay: number
  /** Chainlink price feed guarding rebalances; the zero address when there is no guard. */
  priceFeed: Address
  feedPricesToken1: boolean
  maxOracleDeviationBps: number
  /** Curators' share of the vault's gain over holding, in bps; 0 = no performance fee. */
  performanceFeeBps: number
}

/** The Harberger seat of a single-curator vault. Prices and tax are in the bond token. */
export type SeatInfo = {
  holder?: Address
  price: bigint // the holder's self-assessed price
  buyPrice: bigint // what buying costs right now (0 when the holder is slashed or out of bond)
  taxOwed: bigint
  taxPerDay: bigint
  totalTaxPaid: bigint
  sales: number
}

/** Objective, on-chain performance record. Uptime is measured by the hook; fees by the vault. */
export type Performance = {
  inRangeSeconds: number
  totalSeconds: number
  uptime: number // 0..1, NaN while the hook has no record of the vault (pruned, or registered this block)
  feesEarned: [bigint, bigint]
  feesValue: number // in the market's quote token
  feeApr: number // feesValue / tvl, annualised over the vault's age; NaN until the vault is APR_MIN_AGE old
  ageSeconds: number
  /** When the performance-fee mark was set (0 = not yet). */
  markSetAt: number
  /** Value per share now against holding the tokens it had at the mark, both at today's price: +0.02 = beat holding
   *  by 2%. NaN without a mark. Trading fees not yet collected aren't counted. */
  vsHold: number
}

/** Fee APR is shown only once a vault is this old (seconds). Annualising a few hours of fees gives absurd numbers. */
const APR_MIN_AGE = 86400

export type CuratorSeat = {
  address: Address
  name?: string // self-reported, from the registry
  listed: boolean
  active: boolean
  suspended: boolean
  activatedAt: number
  removedAt: number
  lastActionAt: number
  bondUnlockAt: number
  bond: bigint
  pendingWithdrawal: bigint
  slashable: boolean
  slashableIn: number
}

export type ProposalStatus = 'pending' | 'executed' | 'cancelled' | 'expired' | 'stale'

export type Proposal = {
  id: number
  proposer: Address
  lower: number
  upper: number
  epoch: number
  createdAt: number
  deadline: number
  status: ProposalStatus
  have: number
  need: number
  approvers: Address[] // addresses whose approval is recorded (current curators + owner)
}

export type CuratorChange = { id: number; curator: Address; add: boolean; eta: number; done: boolean }

export type VaultSummary = {
  address: Address
  manager: Address
  owner: Address
  createdAt: number
  name: string
  poolId: Hex
  key: PoolKey
  symbols: [string, string]
  decimals: [number, number]
  /** Decimals-aware prices and amounts for this vault's pair. */
  market: Market
  tick: number
  lower: number
  upper: number
  inRange: boolean
  outOfRangeSince: number
  assets: [bigint, bigint]
  /** Vault value in the market's quote token at the current price. */
  tvl: number
  totalSupply: bigint
  config: ManagerConfig
  curators: CuratorSeat[]
  depositsOpen: boolean
  /** Chain time when this was read; use it (not the browser clock) for durations. */
  blockTime: number
  seat?: SeatInfo
  perf: Performance
}

export type VaultDetail = VaultSummary & {
  minWidth: number
  maxWidth: number
  minInterval: number
  maxDevBps: number
  maxSwapSlippageBps: number
  minDeployedBps: number
  maxExposureBps: number
  /** Distance between the pool price and the Chainlink price, in bps; `guarded` is false without a usable feed. */
  oracle: { guarded: boolean; deviationBps: number }
  maxOutOfRange: number
  lastRebalance: number
  rebalanceCount: number
  devBps: bigint
  idle: [bigint, bigint]
  liquidity: bigint
  proposals: Proposal[]
  changes: CuratorChange[]
  user?: {
    shares: bigint
    bal: [bigint, bigint]
    allowVault: [bigint, bigint]
    allowManager: bigint // bond token
    allowRouter: [bigint, bigint]
  }
}

export type CuratorProfile = {
  address: Address
  name: string
  metadataURI: string
  registeredAt: number
  stats: {
    vaultsJoined: number
    activeVaults: number
    rebalances: number
    proposals: number
    approvals: number
    slashes: number
    lastActionAt: number
    totalSlashed: bigint
  }
  vaults: Address[]
}

// ---------------------------------------------------------------- small caches

const symbolCache = new Map<string, Promise<string>>()
export function symbolOf(token: Address): Promise<string> {
  const k = token.toLowerCase()
  if (!symbolCache.has(k)) symbolCache.set(k, pc.readContract({ address: token, abi: tokenAbi, functionName: 'symbol' }))
  return symbolCache.get(k)!
}

const decimalsCache = new Map<string, Promise<number>>()
export function decimalsOf(token: Address): Promise<number> {
  const k = token.toLowerCase()
  if (!decimalsCache.has(k)) decimalsCache.set(k, pc.readContract({ address: token, abi: tokenAbi, functionName: 'decimals' }).then(Number))
  return decimalsCache.get(k)!
}

const nameCache = new Map<string, Promise<string | undefined>>()
function curatorName(a: Address): Promise<string | undefined> {
  const k = a.toLowerCase()
  if (!nameCache.has(k)) {
    nameCache.set(
      k,
      pc
        .readContract({ address: DEPLOYMENT!.registry, abi: registryAbi, functionName: 'profile', args: [a] })
        .then((p) => (p.registeredAt ? p.name : undefined)),
    )
  }
  return nameCache.get(k)!
}
export const forgetCuratorName = (a: Address) => nameCache.delete(a.toLowerCase())

// ---------------------------------------------------------------- factory

export type VaultRecord = { vault: Address; manager: Address; owner: Address; createdAt: number }

export async function listVaultRecords(): Promise<VaultRecord[]> {
  if (!DEPLOYMENT) return []
  const rows = await pc.readContract({ address: DEPLOYMENT.factory, abi: factoryAbi, functionName: 'allVaults' })
  return rows.map((r) => ({ vault: r.vault, manager: r.manager, owner: r.owner, createdAt: Number(r.createdAt) }))
}

export async function recordFor(vault: Address): Promise<VaultRecord | undefined> {
  if (!DEPLOYMENT) return undefined
  const i = await pc.readContract({ address: DEPLOYMENT.factory, abi: factoryAbi, functionName: 'indexOf', args: [vault] })
  if (i === 0n) return undefined
  const r = await pc.readContract({ address: DEPLOYMENT.factory, abi: factoryAbi, functionName: 'vaultAt', args: [i - 1n] })
  return { vault: r.vault, manager: r.manager, owner: r.owner, createdAt: Number(r.createdAt) }
}

// ---------------------------------------------------------------- vaults

async function readSeat(manager: Address, a: Address): Promise<CuratorSeat> {
  const m = { address: manager, abi: managerAbi } as const
  const [info, slashable, slashableIn, name] = await Promise.all([
    pc.readContract({ ...m, functionName: 'curatorInfo', args: [a] }),
    pc.readContract({ ...m, functionName: 'isSlashable', args: [a] }),
    pc.readContract({ ...m, functionName: 'slashableIn', args: [a] }),
    curatorName(a),
  ])
  return {
    address: a,
    name,
    listed: info.listed,
    active: info.active,
    suspended: info.suspended,
    activatedAt: Number(info.activatedAt),
    removedAt: Number(info.removedAt),
    lastActionAt: Number(info.lastActionAt),
    bondUnlockAt: Number(info.bondUnlockAt),
    bond: info.bond,
    pendingWithdrawal: info.pendingBondWithdrawal,
    slashable,
    slashableIn: Number(slashableIn),
  }
}

export async function readVaultSummary(r: VaultRecord): Promise<VaultSummary> {
  const v = { address: r.vault, abi: vaultAbi } as const
  const m = { address: r.manager, abi: managerAbi } as const
  const [key, poolId, range, assets, totalSupply, name, cfg, list, depositsOpen, since] = await Promise.all([
    pc.readContract({ ...v, functionName: 'poolKey' }),
    pc.readContract({ ...v, functionName: 'poolId' }),
    pc.readContract({ ...v, functionName: 'activeRange' }),
    pc.readContract({ ...v, functionName: 'totalAmounts' }),
    pc.readContract({ ...v, functionName: 'totalSupply' }),
    pc.readContract({ ...v, functionName: 'name' }),
    pc.readContract({ ...m, functionName: 'config' }),
    pc.readContract({ ...m, functionName: 'curatorList' }),
    pc.readContract({ ...m, functionName: 'depositsOpen' }),
    pc.readContract({ address: DEPLOYMENT!.hook, abi: hookAbi, functionName: 'outOfRangeSince', args: [r.vault] }),
  ])
  const [slot0, sym0, sym1, dec0, dec1, curators, up, fees0, fees1, createdAt, block, seat, mark] = await Promise.all([
    readSlot0(poolId),
    symbolOf(key.currency0),
    symbolOf(key.currency1),
    decimalsOf(key.currency0),
    decimalsOf(key.currency1),
    Promise.all(list.map((a) => readSeat(r.manager, a))),
    pc.readContract({ address: DEPLOYMENT!.hook, abi: hookAbi, functionName: 'uptime', args: [r.vault] }),
    pc.readContract({ ...v, functionName: 'feesEarned0' }),
    pc.readContract({ ...v, functionName: 'feesEarned1' }),
    pc.readContract({ ...v, functionName: 'createdAt' }),
    pc.getBlock(),
    cfg.seatTaxBpsPerDay > 0 ? readSeatInfo(r.manager, cfg.seatTaxBpsPerDay) : Promise.resolve(undefined),
    pc.readContract({ ...m, functionName: 'performance' }),
  ])
  const [lower, upper] = range
  const market = makeMarket([sym0, sym1], [dec0, dec1])
  const tvl = market.value(assets, slot0.tick)
  const ageSeconds = Math.max(1, Number(block.timestamp) - Number(createdAt))
  const feesValue = market.value([fees0, fees1], slot0.tick)
  const perf: Performance = {
    inRangeSeconds: Number(up[0]),
    totalSeconds: Number(up[1]),
    uptime: up[1] > 0n ? Number(up[0]) / Number(up[1]) : NaN,
    feesEarned: [fees0, fees1],
    feesValue,
    feeApr: ageSeconds < APR_MIN_AGE ? NaN : tvl > 0 ? (feesValue / tvl) * ((365 * 86400) / ageSeconds) : 0,
    ageSeconds,
    markSetAt: Number(mark[0]),
    vsHold: mark[1] > 0n ? Number(mark[2]) / Number(mark[1]) - 1 : NaN,
  }
  return {
    address: r.vault,
    manager: r.manager,
    owner: r.owner,
    createdAt: r.createdAt,
    name,
    poolId,
    key: { ...key },
    symbols: [sym0, sym1],
    decimals: [dec0, dec1],
    market,
    tick: slot0.tick,
    lower,
    upper,
    inRange: slot0.tick >= lower && slot0.tick < upper,
    outOfRangeSince: Number(since),
    assets: [assets[0], assets[1]],
    tvl,
    totalSupply,
    config: {
      mode: cfg.mode as Mode,
      threshold: cfg.threshold,
      proposalTtl: cfg.proposalTtl,
      changeDelay: cfg.changeDelay,
      minBond: cfg.minBond,
      slashBps: cfg.slashBps,
      reporterBountyBps: cfg.reporterBountyBps,
      bondIsCurrency0: cfg.bondIsCurrency0,
      seatTaxBpsPerDay: cfg.seatTaxBpsPerDay,
      priceFeed: cfg.priceFeed,
      feedPricesToken1: cfg.feedPricesToken1,
      maxOracleDeviationBps: cfg.maxOracleDeviationBps,
      performanceFeeBps: cfg.performanceFeeBps,
    },
    curators,
    depositsOpen,
    blockTime: Number(block.timestamp),
    seat,
    perf,
  }
}

async function readSeatInfo(manager: Address, taxBps: number): Promise<SeatInfo> {
  const m = { address: manager, abi: managerAbi } as const
  const [holder, price, buyPrice, taxOwed, totalTaxPaid, sales] = await Promise.all([
    pc.readContract({ ...m, functionName: 'seatHolder' }),
    pc.readContract({ ...m, functionName: 'seatPrice' }),
    pc.readContract({ ...m, functionName: 'currentSeatPrice' }),
    pc.readContract({ ...m, functionName: 'seatTaxOwed' }),
    pc.readContract({ ...m, functionName: 'totalTaxPaid' }),
    pc.readContract({ ...m, functionName: 'seatSales' }),
  ])
  return {
    holder: holder === '0x0000000000000000000000000000000000000000' ? undefined : holder,
    price,
    buyPrice,
    taxOwed,
    taxPerDay: (price * BigInt(taxBps)) / 10000n,
    totalTaxPaid,
    sales: Number(sales),
  }
}

export async function listVaults(): Promise<VaultSummary[]> {
  const records = await listVaultRecords()
  let firstError: unknown
  const out = await Promise.all(
    records.map((r) =>
      readVaultSummary(r).catch((e) => {
        firstError ??= e
        return undefined
      }),
    ),
  )
  const ok = out.filter((x): x is VaultSummary => !!x)
  // Vaults exist but none can be read: almost always contracts older than this app. Say so instead of "no vaults".
  if (records.length > 0 && ok.length === 0) {
    throw new Error(
      `The ${records.length} vault${records.length === 1 ? '' : 's'} on this network can't be read by this version of the app. The contracts here are probably an older deployment: redeploy with script/DeployPact.s.sol and run npm run sync. (${firstError instanceof Error ? firstError.message.split('\n')[0] : 'read failed'})`,
    )
  }
  return ok
}

export async function readVaultDetail(vault: Address, account?: Address): Promise<VaultDetail> {
  const record = await recordFor(vault)
  if (!record) throw new Error('This address is not a vault created by the Pact factory on this network.')
  const v = { address: vault, abi: vaultAbi } as const
  const m = { address: record.manager, abi: managerAbi } as const

  const [mandate, summary, minW, maxW, minInt, maxDev, maxOOR, lastReb, rebCount, devBps, idle0, idle1, liq, pCount, cCount, oracleDev, block] =
    await Promise.all([
      pc.readContract({ ...v, functionName: 'mandate' }),
      readVaultSummary(record),
      pc.readContract({ ...v, functionName: 'minWidthTicks' }),
      pc.readContract({ ...v, functionName: 'maxWidthTicks' }),
      pc.readContract({ ...v, functionName: 'minRebalanceInterval' }),
      pc.readContract({ ...v, functionName: 'maxPriceDeviationBps' }),
      pc.readContract({ ...v, functionName: 'maxOutOfRangeDuration' }),
      pc.readContract({ ...v, functionName: 'lastRebalance' }),
      pc.readContract({ ...v, functionName: 'rebalanceCount' }),
      pc.readContract({ ...v, functionName: 'priceDeviationBps' }),
      pc.readContract({ ...v, functionName: 'idle0' }),
      pc.readContract({ ...v, functionName: 'idle1' }),
      pc.readContract({ ...v, functionName: 'positionLiquidity' }),
      pc.readContract({ ...m, functionName: 'proposalCount' }),
      pc.readContract({ ...m, functionName: 'changeCount' }),
      pc.readContract({ ...m, functionName: 'oracleDeviationBps' }),
      pc.getBlock(),
    ])
  const now = Number(block.timestamp)
  const epoch = Number(rebCount)

  // Newest 20 proposals and changes are plenty for the UI.
  const pIds = Array.from({ length: Math.min(Number(pCount), 20) }, (_, i) => Number(pCount) - 1 - i)
  const cIds = Array.from({ length: Math.min(Number(cCount), 20) }, (_, i) => Number(cCount) - 1 - i)
  const voters = [...summary.curators.map((c) => c.address), record.owner]

  const proposals = await Promise.all(
    pIds.map(async (id) => {
      const [p, approvals, status] = await Promise.all([
        pc.readContract({ ...m, functionName: 'getProposal', args: [BigInt(id)] }),
        Promise.all(voters.map((a) => pc.readContract({ ...m, functionName: 'hasApproved', args: [BigInt(id), a] }))),
        pc.readContract({ ...m, functionName: 'approvalStatus', args: [BigInt(id)] }),
      ])
      const proposer = p.proposer
      const proposerSeat = summary.curators.find((c) => sameAddr(c.address, proposer))
      let st: ProposalStatus = (['pending', 'pending', 'executed', 'cancelled'] as const)[p.status]
      if (st === 'pending') {
        if (now > Number(p.deadline)) st = 'expired'
        else if (Number(p.epoch) !== epoch || !proposerSeat?.active || proposerSeat.suspended) st = 'stale'
      }
      return {
        id,
        proposer,
        lower: p.tickLower,
        upper: p.tickUpper,
        epoch: Number(p.epoch),
        createdAt: Number(p.createdAt),
        deadline: Number(p.deadline),
        status: st,
        have: Number(status[0]),
        need: Number(status[1]),
        approvers: voters.filter((_, i) => approvals[i]),
      } satisfies Proposal
    }),
  )

  const changes = await Promise.all(
    cIds.map(async (id) => {
      const c = await pc.readContract({ ...m, functionName: 'getChange', args: [BigInt(id)] })
      return { id, curator: c.curator, add: c.add, eta: Number(c.eta), done: c.done } satisfies CuratorChange
    }),
  )

  let user: VaultDetail['user']
  if (account) {
    const t0 = { address: summary.key.currency0, abi: tokenAbi } as const
    const t1 = { address: summary.key.currency1, abi: tokenAbi } as const
    const bondTok = summary.config.bondIsCurrency0 ? t0 : t1
    const router = DEPLOYMENT!.router ?? record.vault
    const [shares, b0, b1, av0, av1, am, ar0, ar1] = await Promise.all([
      pc.readContract({ ...v, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t0, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t1, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t0, functionName: 'allowance', args: [account, vault] }),
      pc.readContract({ ...t1, functionName: 'allowance', args: [account, vault] }),
      pc.readContract({ ...bondTok, functionName: 'allowance', args: [account, record.manager] }),
      pc.readContract({ ...t0, functionName: 'allowance', args: [account, router] }),
      pc.readContract({ ...t1, functionName: 'allowance', args: [account, router] }),
    ])
    user = { shares, bal: [b0, b1], allowVault: [av0, av1], allowManager: am, allowRouter: [ar0, ar1] }
  }

  return {
    ...summary,
    blockTime: now,
    minWidth: Number(minW),
    maxWidth: Number(maxW),
    minInterval: Number(minInt),
    maxDevBps: Number(maxDev),
    maxSwapSlippageBps: Number(mandate.maxSwapSlippageBps),
    minDeployedBps: Number(mandate.minDeployedBps),
    maxExposureBps: Number(mandate.maxExposureBps),
    oracle: { guarded: oracleDev[0], deviationBps: Number(oracleDev[1]) },
    maxOutOfRange: Number(maxOOR),
    lastRebalance: Number(lastReb),
    rebalanceCount: epoch,
    devBps,
    idle: [idle0, idle1],
    liquidity: liq,
    proposals,
    changes,
    user,
  }
}

// ---------------------------------------------------------------- curators

export async function readCuratorProfile(a: Address): Promise<CuratorProfile | undefined> {
  if (!DEPLOYMENT) return undefined
  const r = { address: DEPLOYMENT.registry, abi: registryAbi } as const
  const [p, s, vaults] = await Promise.all([
    pc.readContract({ ...r, functionName: 'profile', args: [a] }),
    pc.readContract({ ...r, functionName: 'stats', args: [a] }),
    pc.readContract({ ...r, functionName: 'vaultsOf', args: [a] }),
  ])
  if (!p.registeredAt) return undefined
  return {
    address: a,
    name: p.name,
    metadataURI: p.metadataURI,
    registeredAt: Number(p.registeredAt),
    stats: {
      vaultsJoined: s.vaultsJoined,
      activeVaults: s.activeVaults,
      rebalances: s.rebalances,
      proposals: s.proposals,
      approvals: s.approvals,
      slashes: s.slashes,
      lastActionAt: Number(s.lastActionAt),
      totalSlashed: s.totalSlashed,
    },
    vaults: [...vaults],
  }
}

export async function listCurators(): Promise<CuratorProfile[]> {
  if (!DEPLOYMENT) return []
  const all = await pc.readContract({ address: DEPLOYMENT.registry, abi: registryAbi, functionName: 'allCurators' })
  const out = await Promise.all(all.map((a) => readCuratorProfile(a)))
  return out.filter((x): x is CuratorProfile => !!x)
}

/** Each curator's seat (bond, status) in every vault, keyed by lower-cased curator address. */
export function seatsByCurator(vaults: VaultSummary[]) {
  const map = new Map<string, { vault: VaultSummary; seat: CuratorSeat }[]>()
  for (const vault of vaults) {
    for (const seat of vault.curators) {
      const k = seat.address.toLowerCase()
      if (!map.has(k)) map.set(k, [])
      map.get(k)!.push({ vault, seat })
    }
  }
  return map
}

// ---------------------------------------------------------------- activity (event logs)

export type ActivityItem = {
  kind: 'rebalanced' | 'proposed' | 'approved' | 'cancelled' | 'slashed' | 'bonded' | 'added' | 'removed' | 'seatBought' | 'seatPriced' | 'taxPaid'
  vault: Address
  manager: Address
  actor?: Address
  curator?: Address
  block: bigint
  tx: Hex
  detail?: string
}

/** Management events of the given managers, newest first. Scans in chunks; returns [] if the RPC refuses. */
export async function readActivity(managers: { vault: Address; manager: Address }[], curator?: Address): Promise<ActivityItem[]> {
  if (!DEPLOYMENT || managers.length === 0) return []
  const latest = await pc.getBlockNumber()
  const from = BigInt(DEPLOYMENT.startBlock)
  const CHUNK = 49_000n
  const items: ActivityItem[] = []
  const byManager = new Map(managers.map((x) => [x.manager.toLowerCase(), x.vault]))
  for (let start = from; start <= latest; start += CHUNK) {
    const end = start + CHUNK - 1n > latest ? latest : start + CHUNK - 1n
    const logs = await pc.getContractEvents({
      address: managers.map((x) => x.manager),
      abi: managerAbi,
      fromBlock: start,
      toBlock: end,
    })
    for (const l of logs) {
      const vault = byManager.get(l.address.toLowerCase())!
      const base = { vault, manager: l.address, block: l.blockNumber, tx: l.transactionHash }
      // eslint-disable-next-line @typescript-eslint/no-explicit-any
      const a = l.args as any
      switch (l.eventName) {
        case 'Rebalanced':
          items.push({ ...base, kind: 'rebalanced', curator: a.curator, detail: `${a.tickLower} → ${a.tickUpper}` })
          break
        case 'ProposalCreated':
          items.push({ ...base, kind: 'proposed', curator: a.proposer, detail: `#${a.proposalId}: ${a.tickLower} → ${a.tickUpper}` })
          break
        case 'ProposalApproved':
          items.push({ ...base, kind: 'approved', curator: a.approver, detail: `#${a.proposalId}` })
          break
        case 'ProposalCancelled':
          items.push({ ...base, kind: 'cancelled', actor: a.by, detail: `#${a.proposalId}` })
          break
        case 'Slashed':
          items.push({ ...base, kind: 'slashed', curator: a.curator, actor: a.reporter, detail: String(a.slashAmount) })
          break
        case 'BondPosted':
          items.push({ ...base, kind: 'bonded', curator: a.curator, detail: String(a.amount) })
          break
        case 'SeatBought':
          items.push({ ...base, kind: 'seatBought', curator: a.to, actor: a.from, detail: String(a.pricePaid) })
          break
        case 'SeatPriceSet':
          items.push({ ...base, kind: 'seatPriced', curator: a.holder, detail: String(a.price) })
          break
        case 'SeatTaxPaid':
          items.push({ ...base, kind: 'taxPaid', curator: a.holder, detail: String(a.amount) })
          break
        case 'CuratorAdded':
          items.push({ ...base, kind: 'added', curator: a.curator })
          break
        case 'CuratorRemoved':
          items.push({ ...base, kind: 'removed', curator: a.curator })
          break
      }
    }
  }
  const filtered = curator ? items.filter((i) => sameAddr(i.curator, curator) || sameAddr(i.actor, curator)) : items
  return filtered.sort((x, y) => (x.block > y.block ? -1 : x.block < y.block ? 1 : 0))
}

/** A bond amount of `v` as a number, in the bond token's own decimals. */
export const bondAmount = (v: VaultSummary, x: bigint) => v.market.amount(v.config.bondIsCurrency0 ? 0 : 1, x)
export const bondSymbol = (v: VaultSummary) => v.symbols[v.config.bondIsCurrency0 ? 0 : 1]
