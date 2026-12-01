import {
  createPublicClient,
  createWalletClient,
  custom,
  encodeAbiParameters,
  http,
  keccak256,
  parseAbi,
  BaseError,
  ContractFunctionRevertedError,
  type Address,
  type EIP1193Provider,
  type Hex,
  type PublicClient,
} from 'viem'
import { factoryAbi, hookAbi, managerAbi, registryAbi, vaultAbi } from '../generated/abis'
import { CHAIN, DEPLOYMENT, RPC_URL } from './config'

declare global {
  interface Window {
    ethereum?: EIP1193Provider
  }
}

/** Reads always go to the app's chain over HTTP, whatever network the wallet is on. Sepolia batches via multicall3. */
export const publicClient: PublicClient = createPublicClient({
  chain: CHAIN,
  transport: http(RPC_URL, { batch: { batchSize: 50 } }),
  batch: CHAIN.contracts?.multicall3 ? { multicall: { wait: 16 } } : undefined,
}) as PublicClient

export function walletClient() {
  if (!window.ethereum) throw new Error('No browser wallet found. Install MetaMask or Rabby.')
  return createWalletClient({ chain: CHAIN, transport: custom(window.ethereum) })
}

export const tokenAbi = parseAbi([
  'function symbol() view returns (string)',
  'function decimals() view returns (uint8)',
  'function deposit() payable',
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address, address) view returns (uint256)',
  'function approve(address, uint256) returns (bool)',
  'function mint(address to, uint256 value)',
  'error ERC20InsufficientBalance(address sender, uint256 balance, uint256 needed)',
  'error ERC20InsufficientAllowance(address spender, uint256 allowance, uint256 needed)',
])

export const routerAbi = parseAbi([
  'function swap((address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks) key, (bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96) params, (bool takeClaims, bool settleUsingBurn) testSettings, bytes hookData) payable returns (int256)',
])

const poolManagerAbi = parseAbi(['function extsload(bytes32 slot) view returns (bytes32)'])

/** sqrtPriceX96 and tick straight from PoolManager storage: slot0 of pools[poolId] (POOLS_SLOT = 6). */
export async function readSlot0(poolId: Hex): Promise<{ tick: number; sqrtPriceX96: bigint }> {
  if (!DEPLOYMENT) throw new Error('Not deployed on this chain')
  const slot = keccak256(encodeAbiParameters([{ type: 'bytes32' }, { type: 'uint256' }], [poolId, 6n]))
  const word = BigInt(
    await publicClient.readContract({ address: DEPLOYMENT.poolManager, abi: poolManagerAbi, functionName: 'extsload', args: [slot] }),
  )
  const raw = Number((word >> 160n) & 0xffffffn)
  return { tick: raw >= 0x800000 ? raw - 0x1000000 : raw, sqrtPriceX96: word & ((1n << 160n) - 1n) }
}

/** sqrtPriceX96 at a tick, used only as a swap price limit (float precision is fine for that). */
export function sqrtPriceAtTick(tick: number): bigint {
  return BigInt(Math.floor(Math.sqrt(1.0001 ** tick) * 2 ** 96))
}

/** Every Pact contract error. A revert can bubble up from another contract (a vault error inside a manager call, a
 *  vault or manager error inside createVault), so transactions decode reverts against all of them. */
export const errorAbi = [vaultAbi, managerAbi, factoryAbi, hookAbi, registryAbi].flatMap((abi) => abi.filter((x) => x.type === 'error'))

export const sameAddr = (a?: string, b?: string) => !!a && !!b && a.toLowerCase() === b.toLowerCase()
export const ZERO: Address = '0x0000000000000000000000000000000000000000'

/** Turns a viem error into a short message, naming the contract's custom error when there is one. */
export function explainError(e: unknown): string {
  if (e instanceof BaseError) {
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError)
    if (revert instanceof ContractFunctionRevertedError && revert.data?.errorName) {
      const name = revert.data.errorName
      return ERROR_HINTS[name] ? `${ERROR_HINTS[name]} (${name})` : name
    }
    if (/User rejected|denied/i.test(e.shortMessage)) return 'Cancelled in wallet'
    return e.shortMessage
  }
  return e instanceof Error ? e.message : String(e)
}

const ERROR_HINTS: Record<string, string> = {
  // vault
  NotManager: 'only the vault’s manager can do this',
  DepositsClosed: 'deposits are closed while a curator is unbonded, suspended or slashable, and for good once a vault is pruned',
  InvalidRange: 'width outside the mandate or ticks not aligned to the tick spacing',
  RangeNotContainingPrice: 'the range must contain the current price',
  RebalanceTooSoon: 'the mandate’s minimum time between rebalances has not passed',
  PriceDeviationTooHigh: 'the price moved too far within this block',
  DepositTooSmall: 'amount too small',
  EmptyVault: 'the vault is empty',
  Slippage: 'the amounts fell outside your limits, usually because the price moved',
  InvalidMandate: 'the rules are not valid: check the range widths, and that the rebalance wait is shorter than the out-of-range limit',
  // manager
  NotOwner: 'only the vault owner can do this',
  NotCurator: 'only an active curator of this vault can do this',
  CuratorIsSuspended: 'this curator was slashed and is suspended',
  WrongMode: 'not available in this vault’s management mode',
  InsufficientBond: 'amount is more than the bond',
  NoPendingWithdrawal: 'no bond withdrawal was requested',
  WithdrawalLocked: 'the 7-day bond withdrawal delay has not passed',
  BondBelowMinimum: 'the bond can’t go below the minimum while LPs are in the vault',
  ProposalNotPending: 'the proposal is no longer pending',
  ProposalExpired: 'the proposal expired',
  ProposalStale: 'the vault was rebalanced since this proposal, or its proposer was removed',
  SelfApproval: 'you can’t approve your own proposal',
  AlreadyApproved: 'you already approved this proposal',
  NotEnoughApprovals: 'not enough approvals yet',
  NotAuthorized: 'you are not allowed to do this',
  NotNegligent: 'this curator is not slashable: the vault is in range, or they acted within the limit',
  ChangeNotReady: 'the change delay has not passed',
  CuratorNotRegistered: 'that address is not a registered curator',
  CuratorAlreadyActive: 'already a curator of this vault',
  TooManyCurators: 'this vault can’t take another curator in its mode',
  InvalidConfig: 'the management settings are not valid for this mode (in Approval mode the owner can’t be a curator)',
  UnknownChange: 'this change no longer applies (the curator’s state changed since), or it was already applied or cancelled',
  SeatPriceAboveMax: 'the seat price rose above your maximum, or your new price is above the cap',
  // registry / factory / hook
  AlreadyRegistered: 'this address is already registered',
  EmptyName: 'a name is required',
  WrongHook: 'the pool must use the Pact hook',
  DynamicFeeNotSupported: 'Pact pools need a fixed fee tier',
  TooManyVaults: 'this pool already has the maximum number of vaults',
  PoolNotInitialized: 'the pool does not exist yet',
}
