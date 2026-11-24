import {
  createPublicClient,
  createWalletClient,
  custom,
  encodeAbiParameters,
  http,
  keccak256,
  BaseError,
  ContractFunctionRevertedError,
  type Address,
  type EIP1193Provider,
  type Hex,
  type PublicClient,
} from 'viem'
import { sepolia } from 'viem/chains'
import { ADDR, PUBLIC_RPC } from './config'
import { hookAbi, poolManagerAbi, tokenAbi, vaultAbi } from './abi'

declare global {
  interface Window {
    ethereum?: EIP1193Provider
  }
}

/** Reads go through the wallet's provider when one exists (more reliable than free public RPCs). */
export function makePublicClient(): PublicClient {
  const transport = window.ethereum ? custom(window.ethereum) : http(PUBLIC_RPC)
  return createPublicClient({ chain: sepolia, transport }) as PublicClient
}

export function makeWalletClient() {
  if (!window.ethereum) throw new Error('No wallet found. Install MetaMask.')
  return createWalletClient({ chain: sepolia, transport: custom(window.ethereum) })
}

export type PoolKey = {
  currency0: Address
  currency1: Address
  fee: number
  tickSpacing: number
  hooks: Address
}

export type VaultState = {
  blockTime: number
  poolId: Hex
  key: PoolKey
  symbols: [string, string]
  tick: number
  lower: number
  upper: number
  curator: Address
  bond: bigint
  minBond: bigint
  suspended: boolean
  totalSupply: bigint
  assets: [bigint, bigint]
  idle: [bigint, bigint]
  liquidity: bigint
  outOfRangeSince: number
  maxOutOfRange: number
  minInterval: number
  lastRebalance: number
  minWidth: number
  maxWidth: number
  maxDevBps: number
  slashBps: number
  bountyBps: number
  bondIsToken0: boolean
  devBps: bigint
  registered: boolean
  user?: {
    shares: bigint
    bal: [bigint, bigint]
    allowVault: [bigint, bigint]
    allowRouter: [bigint, bigint]
  }
}

/**
 * Current tick straight from PoolManager storage: slot0 of pools[poolId] (POOLS_SLOT = 6 in v4-core's
 * StateLibrary). Layout: sqrtPriceX96 in bits 0-159, tick (int24) in bits 160-183.
 */
async function readTick(pc: PublicClient, poolId: Hex): Promise<number> {
  const slot = keccak256(encodeAbiParameters([{ type: 'bytes32' }, { type: 'uint256' }], [poolId, 6n]))
  const word = BigInt(await pc.readContract({ address: ADDR.poolManager, abi: poolManagerAbi, functionName: 'extsload', args: [slot] }))
  const raw = Number((word >> 160n) & 0xffffffn)
  return raw >= 0x800000 ? raw - 0x1000000 : raw
}

export async function readVault(pc: PublicClient, vault: Address, account?: Address): Promise<VaultState> {
  const v = { address: vault, abi: vaultAbi } as const
  const [poolId, key, range, curator, bond, minBond, suspended, totalSupply, assets, idle0, idle1, liquidity] =
    await Promise.all([
      pc.readContract({ ...v, functionName: 'poolId' }),
      pc.readContract({ ...v, functionName: 'poolKey' }),
      pc.readContract({ ...v, functionName: 'activeRange' }),
      pc.readContract({ ...v, functionName: 'curator' }),
      pc.readContract({ ...v, functionName: 'bond' }),
      pc.readContract({ ...v, functionName: 'minBond' }),
      pc.readContract({ ...v, functionName: 'curatorSuspended' }),
      pc.readContract({ ...v, functionName: 'totalSupply' }),
      pc.readContract({ ...v, functionName: 'totalAmounts' }),
      pc.readContract({ ...v, functionName: 'idle0' }),
      pc.readContract({ ...v, functionName: 'idle1' }),
      pc.readContract({ ...v, functionName: 'positionLiquidity' }),
    ])
  const [maxOOR, minInterval, lastRebalance, minWidth, maxWidth, maxDev, slashBps, bountyBps, bond0, devBps] =
    await Promise.all([
      pc.readContract({ ...v, functionName: 'maxOutOfRangeDuration' }),
      pc.readContract({ ...v, functionName: 'minRebalanceInterval' }),
      pc.readContract({ ...v, functionName: 'lastRebalance' }),
      pc.readContract({ ...v, functionName: 'minWidthTicks' }),
      pc.readContract({ ...v, functionName: 'maxWidthTicks' }),
      pc.readContract({ ...v, functionName: 'maxPriceDeviationBps' }),
      pc.readContract({ ...v, functionName: 'slashBps' }),
      pc.readContract({ ...v, functionName: 'reporterBountyBps' }),
      pc.readContract({ ...v, functionName: 'bondIsCurrency0' }),
      pc.readContract({ ...v, functionName: 'priceDeviationBps' }),
    ])
  const t0 = { address: key.currency0, abi: tokenAbi } as const
  const t1 = { address: key.currency1, abi: tokenAbi } as const
  const [tick, since, registeredVault, sym0, sym1, block] = await Promise.all([
    readTick(pc, poolId),
    pc.readContract({ address: ADDR.hook, abi: hookAbi, functionName: 'outOfRangeSince', args: [poolId] }),
    pc.readContract({ address: ADDR.hook, abi: hookAbi, functionName: 'vaultOf', args: [poolId] }),
    pc.readContract({ ...t0, functionName: 'symbol' }),
    pc.readContract({ ...t1, functionName: 'symbol' }),
    pc.getBlock(),
  ])

  let user: VaultState['user']
  if (account) {
    const [shares, b0, b1, av0, av1, ar0, ar1] = await Promise.all([
      pc.readContract({ ...v, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t0, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t1, functionName: 'balanceOf', args: [account] }),
      pc.readContract({ ...t0, functionName: 'allowance', args: [account, vault] }),
      pc.readContract({ ...t1, functionName: 'allowance', args: [account, vault] }),
      pc.readContract({ ...t0, functionName: 'allowance', args: [account, ADDR.router] }),
      pc.readContract({ ...t1, functionName: 'allowance', args: [account, ADDR.router] }),
    ])
    user = { shares, bal: [b0, b1], allowVault: [av0, av1], allowRouter: [ar0, ar1] }
  }

  return {
    blockTime: Number(block.timestamp),
    poolId,
    key: { ...key },
    symbols: [sym0, sym1],
    tick,
    lower: range[0],
    upper: range[1],
    curator,
    bond,
    minBond,
    suspended,
    totalSupply,
    assets: [assets[0], assets[1]],
    idle: [idle0, idle1],
    liquidity,
    outOfRangeSince: Number(since),
    maxOutOfRange: Number(maxOOR),
    minInterval: Number(minInterval),
    lastRebalance: Number(lastRebalance),
    minWidth: Number(minWidth),
    maxWidth: Number(maxWidth),
    maxDevBps: Number(maxDev),
    slashBps: Number(slashBps),
    bountyBps: Number(bountyBps),
    bondIsToken0: bond0,
    devBps,
    registered: registeredVault.toLowerCase() === vault.toLowerCase(),
    user,
  }
}

/** sqrtPriceX96 at a tick, used only as a swap price limit (float precision is fine for that). */
export function sqrtPriceAtTick(tick: number): bigint {
  return BigInt(Math.floor(Math.sqrt(1.0001 ** tick) * 2 ** 96))
}

/** Turns a viem error into a short message, naming the contract's custom error when there is one. */
export function explainError(e: unknown): string {
  if (e instanceof BaseError) {
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError)
    if (revert instanceof ContractFunctionRevertedError && revert.data?.errorName) {
      return `${revert.data.errorName}${ERROR_HINTS[revert.data.errorName] ? ` (${ERROR_HINTS[revert.data.errorName]})` : ''}`
    }
    return e.shortMessage
  }
  return e instanceof Error ? e.message : String(e)
}

const ERROR_HINTS: Record<string, string> = {
  NotCurator: 'only the curator can do this',
  CuratorIsSuspended: 'the curator was slashed and is suspended',
  InsufficientBond: 'the curator bond is below the mandate minimum',
  InvalidRange: 'width outside the mandate or ticks not aligned to the tick spacing',
  RangeNotContainingPrice: 'the new range must contain the current price',
  RebalanceTooSoon: 'the minimum rebalance interval has not passed',
  PriceDeviationTooHigh: 'price moved too far within this block',
  NotNegligent: 'the position has not been out of range longer than the mandate allows',
  DepositTooSmall: 'amount too small',
  Slippage: 'amounts exceed your maximum',
}
