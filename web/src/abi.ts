import { parseAbi } from 'viem'

const vaultErrors = [
  'error NotCurator()',
  'error CuratorIsSuspended()',
  'error InsufficientBond()',
  'error InvalidRange()',
  'error RangeNotContainingPrice()',
  'error RebalanceTooSoon()',
  'error PriceDeviationTooHigh(uint256 deviationBps)',
  'error ZeroAmount()',
  'error DepositTooSmall()',
  'error EmptyVault()',
  'error Slippage()',
  'error NoPendingWithdrawal()',
  'error WithdrawalLocked()',
  'error BondBelowMinimum()',
  'error NotNegligent()',
  'error ERC20InsufficientBalance(address sender, uint256 balance, uint256 needed)',
  'error ERC20InsufficientAllowance(address spender, uint256 allowance, uint256 needed)',
] as const

export const vaultAbi = parseAbi([
  ...vaultErrors,
  'function poolId() view returns (bytes32)',
  'function poolKey() view returns ((address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks))',
  'function activeRange() view returns (int24, int24)',
  'function curator() view returns (address)',
  'function bond() view returns (uint256)',
  'function minBond() view returns (uint256)',
  'function curatorSuspended() view returns (bool)',
  'function idle0() view returns (uint256)',
  'function idle1() view returns (uint256)',
  'function totalAmounts() view returns (uint256, uint256)',
  'function totalSupply() view returns (uint256)',
  'function balanceOf(address) view returns (uint256)',
  'function positionLiquidity() view returns (uint128)',
  'function maxOutOfRangeDuration() view returns (uint32)',
  'function minRebalanceInterval() view returns (uint32)',
  'function lastRebalance() view returns (uint256)',
  'function minWidthTicks() view returns (int24)',
  'function maxWidthTicks() view returns (int24)',
  'function maxPriceDeviationBps() view returns (uint16)',
  'function slashBps() view returns (uint16)',
  'function reporterBountyBps() view returns (uint16)',
  'function bondIsCurrency0() view returns (bool)',
  'function priceDeviationBps() view returns (uint256)',
  'function deposit(uint256 amount0Max, uint256 amount1Max) returns (uint256, uint256, uint256)',
  'function withdraw(uint256 shares) returns (uint256, uint256)',
  'function rebalance(int24 newTickLower, int24 newTickUpper)',
  'function postBond(uint256 amount)',
  'function slashForNegligence()',
])

export const hookAbi = parseAbi([
  'function outOfRangeSince(bytes32) view returns (uint256)',
  'function vaultOf(bytes32) view returns (address)',
])

export const poolManagerAbi = parseAbi(['function extsload(bytes32 slot) view returns (bytes32)'])

export const tokenAbi = parseAbi([
  'function symbol() view returns (string)',
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address, address) view returns (uint256)',
  'function approve(address, uint256) returns (bool)',
  'function mint(address to, uint256 value)',
])

export const routerAbi = parseAbi([
  'function swap((address currency0, address currency1, uint24 fee, int24 tickSpacing, address hooks) key, (bool zeroForOne, int256 amountSpecified, uint160 sqrtPriceLimitX96) params, (bool takeClaims, bool settleUsingBurn) testSettings, bytes hookData) payable returns (int256)',
])
