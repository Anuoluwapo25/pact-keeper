// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {IPactVault, Mandate} from "./interfaces/IPactVault.sol";
import {IPactHook} from "./interfaces/IPactHook.sol";
import {IPactManager} from "./interfaces/IPactManager.sol";

/// @title PactVault
/// @notice A single-pool LP vault whose position is moved only through its PactManager, and only within an
///         immutable mandate. LPs hold ERC20 shares: a pro-rata claim on the position liquidity plus idle tokens.
///         Who may trigger a rebalance (one curator, curator + vault owner, or M-of-N curators) is decided by the
///         manager; *whether* a rebalance is allowed is decided here, at execution time, every time.
///         Curator bonds live in the manager; slashed bonds are credited to this vault's LPs.
///         Withdrawals never depend on the manager, the curators or their bonds.
contract PactVault is ERC20, ReentrancyGuard, IPactVault, IUnlockCallback {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------
    // Constants
    // ------------------------------------------------------------------

    uint256 internal constant BPS = 10_000;
    /// @notice Shares minted to DEAD on the first deposit. They are never withdrawable, which blocks
    ///         share-inflation attacks and keeps totalSupply > 0 forever.
    uint256 public constant MIN_SHARES = 1000;
    address internal constant DEAD = 0x000000000000000000000000000000000000dEaD;

    enum Action {
        Deposit,
        Withdraw,
        Rebalance,
        CollectFees
    }

    // ------------------------------------------------------------------
    // Immutable mandate (Solidity has no immutable structs, so fields are stored one by one)
    // ------------------------------------------------------------------

    IPoolManager public immutable poolManager;
    Currency internal immutable currency0;
    Currency internal immutable currency1;
    uint24 internal immutable fee;
    int24 internal immutable tickSpacing;
    IHooks internal immutable hooks;
    PoolId internal immutable _poolId;

    /// @notice The PactManager: the only address that can trigger rebalances and credit slashed bonds.
    address public immutable manager;
    int24 public immutable minWidthTicks;
    int24 public immutable maxWidthTicks;
    uint32 public immutable minRebalanceInterval;
    uint16 public immutable maxPriceDeviationBps;
    uint32 public immutable maxOutOfRangeDuration;
    /// @notice How far a rebalance's own swap may move the pool price, in bps of price (the pool fee comes on top).
    ///         0 means the vault never swaps: tokens that don't fit the new range stay idle.
    uint16 public immutable maxSwapSlippageBps;
    /// @notice Smallest share of the vault's value, in bps, a rebalance must put into the new position. Stops a
    ///         rebalance from looking active (the hook sees an in-range position) while the vault's money sits idle.
    uint16 public immutable minDeployedBps;
    /// @notice Largest share of the vault's value, in bps, a rebalance may put into the position. The rest stays
    ///         idle as a reserve.
    uint16 public immutable maxExposureBps;
    /// @notice When the vault was deployed. Used with `feesEarned0/1` to compute its fee yield.
    uint64 public immutable createdAt;

    // ------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------

    /// @notice Lower tick of the vault's position.
    int24 public tickLower;
    /// @notice Upper tick of the vault's position.
    int24 public tickUpper;
    /// @notice Tokens owned by shareholders but not in the position (fees, leftovers, slashed bond).
    /// @dev Tracked explicitly instead of via balanceOf, so tokens sent to the vault directly can't move share prices.
    uint256 public idle0;
    uint256 public idle1;

    uint256 public lastRebalance;
    /// @inheritdoc IPactVault
    uint64 public rebalanceCount;
    /// @notice Every trading fee the position has ever earned, in token0 and token1. Only grows. Together with the
    ///         hook's uptime it is the curator's objective performance record.
    uint256 public feesEarned0;
    uint256 public feesEarned1;

    // ------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------

    error NotPoolManager();
    error NotManager();
    error DepositsClosed();
    error InvalidMandate();
    error InvalidRange();
    error RangeNotContainingPrice();
    error RebalanceTooSoon();
    error PriceDeviationTooHigh(uint256 deviationBps);
    error DeploymentTooLow(uint256 deployedBps);
    error ZeroAmount();
    error DepositTooSmall();
    error EmptyVault();
    error Slippage();

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------

    event Deposit(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 oldTickLower, int24 oldTickUpper, int24 newTickLower, int24 newTickUpper, uint128 liquidity);
    /// @notice The swap a rebalance made to fund its new range: `amountIn` of one token for `amountOut` of the other.
    event RebalanceSwap(bool zeroForOne, uint256 amountIn, uint256 amountOut);
    event FeesCollected(uint256 fees0, uint256 fees1);
    event SlashReceived(uint256 amount, bool inCurrency0);

    modifier onlyManager() {
        if (msg.sender != manager) revert NotManager();
        _;
    }

    /// @param m The mandate. Immutable after deployment.
    /// @param initialTickLower Starting lower tick, validated against the mandate.
    /// @param initialTickUpper Starting upper tick, validated against the mandate.
    constructor(
        IPoolManager _poolManager,
        Mandate memory m,
        int24 initialTickLower,
        int24 initialTickUpper,
        string memory name_,
        string memory symbol_
    ) ERC20(name_, symbol_) {
        // The rebalance cooldown must end before the out-of-range limit (so the limit is never zero): otherwise an
        // Autonomous curator could become slashable while every rebalance still reverts with RebalanceTooSoon.
        if (
            m.manager == address(0) || m.minWidthTicks <= 0 || m.minWidthTicks > m.maxWidthTicks
                || m.maxPriceDeviationBps > BPS || m.minRebalanceInterval >= m.maxOutOfRangeDuration
                || m.maxSwapSlippageBps > BPS || m.maxExposureBps == 0 || m.maxExposureBps > BPS
                || uint256(m.minDeployedBps) * 20 > uint256(m.maxExposureBps) * 19 // leave 5% of the cap for fees
                || m.poolKey.currency0.isAddressZero() // ERC20 pools only
        ) revert InvalidMandate();

        poolManager = _poolManager;
        currency0 = m.poolKey.currency0;
        currency1 = m.poolKey.currency1;
        fee = m.poolKey.fee;
        tickSpacing = m.poolKey.tickSpacing;
        hooks = m.poolKey.hooks;
        _poolId = m.poolKey.toId();

        manager = m.manager;
        minWidthTicks = m.minWidthTicks;
        maxWidthTicks = m.maxWidthTicks;
        minRebalanceInterval = m.minRebalanceInterval;
        maxPriceDeviationBps = m.maxPriceDeviationBps;
        maxOutOfRangeDuration = m.maxOutOfRangeDuration;
        maxSwapSlippageBps = m.maxSwapSlippageBps;
        minDeployedBps = m.minDeployedBps;
        maxExposureBps = m.maxExposureBps;
        createdAt = uint64(block.timestamp);

        _checkRangeShape(initialTickLower, initialTickUpper, m.poolKey.tickSpacing, m.minWidthTicks, m.maxWidthTicks);
        tickLower = initialTickLower;
        tickUpper = initialTickUpper;
    }

    // ------------------------------------------------------------------
    // LP functions
    // ------------------------------------------------------------------

    /// @notice Deposits up to `amount0Max`/`amount1Max` and mints shares. The vault takes the largest pro-rata slice
    ///         of its current composition (position liquidity + idle tokens) those amounts can pay for.
    /// @dev Reverts while the manager reports deposits closed (a curator is under-bonded, suspended or slashable, or
    ///      the vault was pruned).
    /// @return shares Shares minted to the caller.
    /// @return amount0 Token0 actually paid.
    /// @return amount1 Token1 actually paid.
    function deposit(uint256 amount0Max, uint256 amount1Max)
        external
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        return deposit(amount0Max, amount1Max, 0);
    }

    /// @notice Same as `deposit(amount0Max, amount1Max)` with a minimum share amount (protects against price
    ///         manipulation: a pushed price shifts the composition, so the same budget buys fewer shares). The
    ///         budgets are real token amounts: a sentinel such as `type(uint256).max` reverts.
    /// @dev Seat tax accrued so far is paid to the current LPs first, so new shares are priced with it included.
    ///      That happens before the reentrancy lock is taken, because the manager pays it in through `receiveSlash`.
    function deposit(uint256 amount0Max, uint256 amount1Max, uint256 minShares)
        public
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        IPactManager(manager).settleSeatTax();
        return _depositLocked(amount0Max, amount1Max, minShares);
    }

    function _depositLocked(uint256 amount0Max, uint256 amount1Max, uint256 minShares)
        internal
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (!IPactManager(manager).depositsOpen()) revert DepositsClosed();
        if (amount0Max == 0 && amount1Max == 0) revert ZeroAmount();
        bytes memory res =
            poolManager.unlock(abi.encode(Action.Deposit, abi.encode(msg.sender, amount0Max, amount1Max)));
        (shares, amount0, amount1) = abi.decode(res, (uint256, uint256, uint256));
        if (shares < minShares) revert Slippage();
        emit Deposit(msg.sender, shares, amount0, amount1);
    }

    /// @notice Burns `shares` and returns the caller's pro-rata liquidity and idle tokens (including collected fees).
    /// @dev Deliberately independent of the manager, curator status, suspension and bonds.
    function withdraw(uint256 shares) external returns (uint256 amount0, uint256 amount1) {
        return withdraw(shares, 0, 0);
    }

    /// @notice Same as `withdraw(shares)` with minimum output amounts (protects against price manipulation).
    function withdraw(uint256 shares, uint256 amount0Min, uint256 amount1Min)
        public
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroAmount();
        bytes memory res = poolManager.unlock(abi.encode(Action.Withdraw, abi.encode(msg.sender, shares)));
        (amount0, amount1) = abi.decode(res, (uint256, uint256));
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
        emit Withdraw(msg.sender, shares, amount0, amount1);
    }

    // ------------------------------------------------------------------
    // Manager functions
    // ------------------------------------------------------------------

    /// @notice Moves the position to [newTickLower, newTickUpper). If the mandate allows swaps, the vault first swaps
    ///         toward the token mix the new range needs, moving the price at most `maxSwapSlippageBps` and never out
    ///         of the new range. It then deploys up to `maxExposureBps` of its value; the rest stays idle and still
    ///         counts toward share value.
    /// @dev Mandate checks: width and tick alignment, minimum interval, in-block price deviation, the new range
    ///      must contain the current tick, and at least `minDeployedBps` of the vault's value must end up in the
    ///      position. They run here, at execution, however many parties approved.
    function rebalance(int24 newTickLower, int24 newTickUpper) external nonReentrant onlyManager {
        checkRange(newTickLower, newTickUpper);
        if (lastRebalance != 0 && block.timestamp < lastRebalance + minRebalanceInterval) revert RebalanceTooSoon();
        uint256 deviation = priceDeviationBps();
        if (deviation > maxPriceDeviationBps) revert PriceDeviationTooHigh(deviation);

        int24 oldLower = tickLower;
        int24 oldUpper = tickUpper;
        bytes memory res = poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(newTickLower, newTickUpper)));
        uint128 newLiquidity = abi.decode(res, (uint128));

        lastRebalance = block.timestamp;
        ++rebalanceCount;
        emit Rebalance(oldLower, oldUpper, newTickLower, newTickUpper, newLiquidity);
    }

    /// @notice Collects the position's pending trading fees into the vault. Anyone can call it, so the vault's
    ///         performance record (`feesEarned0/1`) can always be brought up to date.
    function collectFees() external nonReentrant {
        poolManager.unlock(abi.encode(Action.CollectFees, bytes("")));
    }

    /// @notice Credits `amount` of a slashed curator bond to the LPs. The manager must have approved the transfer.
    /// @dev Pulled with transferFrom so the credited amount is exactly what arrived.
    function receiveSlash(uint256 amount, bool inCurrency0) external nonReentrant onlyManager {
        if (amount == 0) return;
        IERC20(Currency.unwrap(inCurrency0 ? currency0 : currency1)).safeTransferFrom(manager, address(this), amount);
        if (inCurrency0) idle0 += amount;
        else idle1 += amount;
        emit SlashReceived(amount, inCurrency0);
    }

    /// @notice Mints performance-fee shares to a curator. Only the manager calls it, and only out of the vault's
    ///         measured gain over holding (see `PactManager.claimPerformanceFee`).
    function mintFeeShares(address to, uint256 shares) external onlyManager {
        _mint(to, shares);
    }

    // ------------------------------------------------------------------
    // Unlock callback
    // ------------------------------------------------------------------

    /// @notice Called by the PoolManager during `unlock`. All deltas are settled before returning.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != address(poolManager)) revert NotPoolManager();
        (Action action, bytes memory params) = abi.decode(data, (Action, bytes));
        if (action == Action.Deposit) return _deposit(params);
        if (action == Action.Withdraw) return _withdraw(params);
        if (action == Action.CollectFees) {
            (int256 n0, int256 n1) = _collectFees();
            _settle(currency0, n0);
            _settle(currency1, n1);
            return "";
        }
        return _rebalance(params);
    }

    function _deposit(bytes memory params) internal returns (bytes memory) {
        (address depositor, uint256 max0, uint256 max1) = abi.decode(params, (address, uint256, uint256));
        (int256 net0, int256 net1) = _collectFees();

        uint256 supply = totalSupply();
        (uint256 shares, uint128 addLiquidity, uint256 idleIn0, uint256 idleIn1) = _quoteDeposit(max0, max1, supply);

        uint256 pay0 = idleIn0;
        uint256 pay1 = idleIn1;
        if (addLiquidity > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, int256(uint256(addLiquidity)));
            // Fees were just collected, so this delta is principal only (negative = owed to the pool).
            net0 += d.amount0();
            net1 += d.amount1();
            pay0 += uint256(uint128(-d.amount0()));
            pay1 += uint256(uint128(-d.amount1()));
        }
        if (pay0 > max0 || pay1 > max1) revert Slippage();

        idle0 += idleIn0;
        idle1 += idleIn1;
        if (pay0 > 0) IERC20(Currency.unwrap(currency0)).safeTransferFrom(depositor, address(this), pay0);
        if (pay1 > 0) IERC20(Currency.unwrap(currency1)).safeTransferFrom(depositor, address(this), pay1);
        _settle(currency0, net0);
        _settle(currency1, net1);

        if (supply == 0) {
            _mint(DEAD, MIN_SHARES);
            shares -= MIN_SHARES;
        }
        _mint(depositor, shares);
        return abi.encode(shares, pay0, pay1);
    }

    function _withdraw(bytes memory params) internal returns (bytes memory) {
        (address owner, uint256 shares) = abi.decode(params, (address, uint256));
        (int256 net0, int256 net1) = _collectFees();

        uint256 supply = totalSupply();
        uint128 removeLiquidity = uint128(FullMath.mulDiv(_positionLiquidity(), shares, supply));
        uint256 out0 = FullMath.mulDiv(idle0, shares, supply);
        uint256 out1 = FullMath.mulDiv(idle1, shares, supply);
        idle0 -= out0;
        idle1 -= out1;
        _burn(owner, shares); // reverts if the owner doesn't have the shares

        if (removeLiquidity > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, -int256(uint256(removeLiquidity)));
            net0 += d.amount0();
            net1 += d.amount1();
            out0 += uint256(uint128(d.amount0()));
            out1 += uint256(uint128(d.amount1()));
        }
        _settle(currency0, net0);
        _settle(currency1, net1);

        if (out0 > 0) IERC20(Currency.unwrap(currency0)).safeTransfer(owner, out0);
        if (out1 > 0) IERC20(Currency.unwrap(currency1)).safeTransfer(owner, out1);
        return abi.encode(out0, out1);
    }

    function _rebalance(bytes memory params) internal returns (bytes memory) {
        (int24 newLower, int24 newUpper) = abi.decode(params, (int24, int24));
        // 0. Collect fees first, so they are recorded as fees and not mixed into the principal removed below.
        (int256 net0, int256 net1) = _collectFees();

        // 1. Remove everything from the old range.
        uint128 liquidity = _positionLiquidity();
        if (liquidity > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, -int256(uint256(liquidity)));
            net0 += d.amount0();
            net1 += d.amount1();
            idle0 += uint256(uint128(d.amount0()));
            idle1 += uint256(uint128(d.amount1()));
        }

        // 2. Swap toward the token mix the new range needs, within the mandate's slippage limit. This runs before
        //    the range switch, so the hook's swap callback still sees the old range.
        if (maxSwapSlippageBps != 0) {
            BalanceDelta d = _swapForRange(newLower, newUpper);
            net0 += d.amount0();
            net1 += d.amount1();
        }

        // 3. Switch range before adding: the hook checks adds against the range it has stored for this vault,
        //    and restarts the vault's out-of-range clock for the new range.
        tickLower = newLower;
        tickUpper = newUpper;
        IPactHook(address(hooks)).onRangeChanged(newLower, newUpper);

        // 4. Add as much liquidity as the idle balances and the exposure cap allow; leftovers stay idle.
        uint128 newLiquidity = _liquidityToDeploy(newLower, newUpper);
        if (newLiquidity > 0) {
            BalanceDelta d = _modify(newLower, newUpper, int256(uint256(newLiquidity)));
            net0 += d.amount0();
            net1 += d.amount1();
            idle0 -= uint256(uint128(-d.amount0()));
            idle1 -= uint256(uint128(-d.amount1()));
        }

        _settle(currency0, net0);
        _settle(currency1, net1);
        return abi.encode(newLiquidity);
    }

    /// @dev Swaps idle tokens so that `maxExposureBps` of the vault's value can be deployed in [lower, upper) at the
    ///      current price. The swap's price limit is `maxSwapSlippageBps` away from the start-of-block price (not the
    ///      current one, so a price pushed earlier in the block can't widen it), clamped so the price stays inside the
    ///      new range: a swap that would go further fills partially instead of reverting, and
    ///      the minimum-deployment check in `_liquidityToDeploy` decides whether that was enough.
    function _swapForRange(int24 lower, int24 upper) internal returns (BalanceDelta delta) {
        (uint160 sqrtP,,,) = poolManager.getSlot0(_poolId);
        (bool zeroForOne, uint256 amountIn) = _swapNeeded(lower, upper, sqrtP);
        if (amountIn == 0) return delta;

        uint160 ref = IPactHook(address(hooks)).getStartOfBlockPrice(_poolId);
        uint160 limit;
        if (zeroForOne) {
            limit = uint160(FullMath.mulDiv(ref, 2 * BPS - maxSwapSlippageBps, 2 * BPS));
            uint160 floor = TickMath.getSqrtPriceAtTick(lower + 1);
            if (limit < floor) limit = floor;
            if (limit >= sqrtP) return delta;
        } else {
            // sqrt(1 + x) >= 1 + x/2 - x^2/8, so this never lets the price move more than the mandate allows.
            uint256 b = maxSwapSlippageBps;
            limit = uint160(FullMath.mulDiv(ref, 8 * BPS * BPS + 4 * BPS * b - b * b, 8 * BPS * BPS));
            uint160 ceiling = TickMath.getSqrtPriceAtTick(upper) - 1;
            if (limit > ceiling) limit = ceiling;
            if (limit <= sqrtP) return delta;
        }

        delta = poolManager.swap(poolKey(), SwapParams(zeroForOne, -SafeCast.toInt256(amountIn), limit), bytes(""));
        (int128 a0, int128 a1) = (delta.amount0(), delta.amount1());
        // The vault pays one token (negative) and receives the other (positive).
        idle0 = a0 < 0 ? idle0 - uint256(uint128(-a0)) : idle0 + uint256(uint128(a0));
        idle1 = a1 < 0 ? idle1 - uint256(uint128(-a1)) : idle1 + uint256(uint128(a1));
        emit RebalanceSwap(zeroForOne, uint256(uint128(zeroForOne ? -a0 : -a1)), uint256(uint128(zeroForOne ? a1 : a0)));
    }

    /// @dev Which token to sell, and how much, so the idle balances can fund `maxExposureBps` of the vault's value
    ///      in [lower, upper) at `sqrtP`. Ignores price impact; the pool fee is grossed up.
    function _swapNeeded(int24 lower, int24 upper, uint160 sqrtP)
        internal
        view
        returns (bool zeroForOne, uint256 amountIn)
    {
        // The range's token mix: amounts for a reference liquidity, valued at the current price.
        uint128 ref = uint128(1 << 96);
        uint256 r0 =
            _value(SqrtPriceMath.getAmount0Delta(sqrtP, TickMath.getSqrtPriceAtTick(upper), ref, false), 0, sqrtP);
        uint256 r1 =
            _value(0, SqrtPriceMath.getAmount1Delta(TickMath.getSqrtPriceAtTick(lower), sqrtP, ref, false), sqrtP);
        if (r0 + r1 == 0) return (false, 0);

        // Share of the range's value held in token1, as a WAD fraction.
        uint256 w1 = FullMath.mulDiv(r1, 1e18, r0 + r1);
        uint256 w0 = 1e18 - w1;
        uint256 have0 = _value(idle0, 0, sqrtP);
        uint256 have1 = _value(0, idle1, sqrtP);
        uint256 target = FullMath.mulDiv(have0 + have1, maxExposureBps, BPS);
        uint256 need1 = FullMath.mulDiv(target, w1, 1e18);
        uint256 need0 = target - need1;

        // Sell enough to reach the target (fee grossed up) or, when the fee makes the target unreachable, the amount
        // that leaves both sides in the range's exact mix. Values are in `_value` units until converted.
        if (have1 < need1) {
            zeroForOne = true;
            amountIn = FullMath.mulDiv(_min(_grossUp(need1 - have1), _balanced(have0, have1, w1)), 1 << 96, sqrtP);
            if (amountIn > idle0) amountIn = idle0;
        } else if (have0 < need0) {
            amountIn = FullMath.mulDiv(_min(_grossUp(need0 - have0), _balanced(have1, have0, w0)), sqrtP, 1 << 96);
            if (amountIn > idle1) amountIn = idle1;
        }
    }

    /// @dev Value to sell so the received side, after the pool fee, makes up `x`.
    function _grossUp(uint256 x) internal view returns (uint256) {
        return FullMath.mulDiv(x, 1e6, 1e6 - fee);
    }

    /// @dev Value of the sold side to swap so that, after the pool fee, the two sides are in the range's exact mix.
    ///      `wBuy` is the bought side's WAD share of the range's value. Solves
    ///      (buyHave + x(1 - fee)) / (sellHave - x) = wBuy / (1 - wBuy).
    function _balanced(uint256 sellHave, uint256 buyHave, uint256 wBuy) internal view returns (uint256) {
        uint256 wSell = 1e18 - wBuy;
        uint256 a = FullMath.mulDiv(sellHave, wBuy, 1e18);
        uint256 c = FullMath.mulDiv(buyHave, wSell, 1e18);
        if (a <= c) return 0;
        return FullMath.mulDiv(a - c, 1e18, 1e18 - FullMath.mulDiv(fee, wSell, 1e6));
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    /// @dev The liquidity a rebalance adds to [lower, upper): as much as the idle balances fund, capped at
    ///      `maxExposureBps` of the vault's value, and reverting below `minDeployedBps`. Vaults without LPs are
    ///      exempt from the minimum: they hold nothing worth deploying.
    function _liquidityToDeploy(int24 lower, int24 upper) internal view returns (uint128 liquidity) {
        (uint160 sqrtP, int24 tick,,) = poolManager.getSlot0(_poolId);
        liquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtP, TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(upper), _sub1(idle0), _sub1(idle1)
        );
        uint256 total = _value(idle0, idle1, sqrtP);
        if (total == 0) return liquidity;
        (uint256 u0, uint256 u1) = _amountsForLiquidity(liquidity, tick, sqrtP, lower, upper, true);
        uint256 deployed = _value(u0, u1, sqrtP);

        uint256 cap = FullMath.mulDiv(total, maxExposureBps, BPS);
        if (deployed > cap) {
            liquidity = uint128(FullMath.mulDiv(liquidity, cap, deployed));
            deployed = cap;
        }
        if (minDeployedBps != 0 && totalSupply() > MIN_SHARES) {
            uint256 deployedBps = FullMath.mulDiv(deployed, BPS, total);
            if (deployedBps < minDeployedBps) revert DeploymentTooLow(deployedBps);
        }
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @inheritdoc IPactVault
    function poolId() external view returns (PoolId) {
        return _poolId;
    }

    /// @notice The pool key this vault is bound to.
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey(currency0, currency1, fee, tickSpacing, hooks);
    }

    /// @notice The full immutable mandate.
    function mandate() external view returns (Mandate memory) {
        return Mandate({
            poolKey: poolKey(),
            manager: manager,
            minWidthTicks: minWidthTicks,
            maxWidthTicks: maxWidthTicks,
            minRebalanceInterval: minRebalanceInterval,
            maxPriceDeviationBps: maxPriceDeviationBps,
            maxOutOfRangeDuration: maxOutOfRangeDuration,
            maxSwapSlippageBps: maxSwapSlippageBps,
            minDeployedBps: minDeployedBps,
            maxExposureBps: maxExposureBps
        });
    }

    /// @inheritdoc IPactVault
    function activeRange() external view returns (int24, int24) {
        return (tickLower, tickUpper);
    }

    /// @inheritdoc IPactVault
    function widthLimits() external view returns (int24, int24) {
        return (minWidthTicks, maxWidthTicks);
    }

    /// @inheritdoc IPactVault
    function hasLPs() external view returns (bool) {
        return totalSupply() > MIN_SHARES;
    }

    /// @inheritdoc IPactVault
    function checkRange(int24 lower, int24 upper) public view {
        _checkRangeShape(lower, upper, tickSpacing, minWidthTicks, maxWidthTicks);
        (, int24 tick,,) = poolManager.getSlot0(_poolId);
        if (tick < lower || tick >= upper) revert RangeNotContainingPrice();
    }

    /// @notice The vault's position liquidity.
    function positionLiquidity() external view returns (uint128) {
        return _positionLiquidity();
    }

    /// @notice Tokens attributable to shareholders: position principal (rounded down) plus idle balances.
    /// @dev Excludes fees not yet collected. Every deposit, withdraw and rebalance collects them first.
    function totalAmounts() public view returns (uint256 amount0, uint256 amount1) {
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(_poolId);
        (amount0, amount1) = _amountsForLiquidity(_positionLiquidity(), tick, sqrtPriceX96, tickLower, tickUpper, false);
        amount0 += idle0;
        amount1 += idle1;
    }

    /// @notice How far the current price is from the start-of-block price, in bps of price (not sqrt price).
    function priceDeviationBps() public view returns (uint256) {
        (uint160 current,,,) = poolManager.getSlot0(_poolId);
        uint256 start = IPactHook(address(hooks)).getStartOfBlockPrice(_poolId);
        // current²/start = start × (price ratio). If sqrt prices differ by 2x or more, the price ratio is at
        // least 4x: report the maximum and avoid overflow.
        if (current >= 2 * start || start >= 2 * uint256(current)) return type(uint256).max;
        uint256 scaled = FullMath.mulDiv(current, current, start);
        uint256 diff = scaled > start ? scaled - start : start - scaled;
        return FullMath.mulDiv(diff, BPS, start);
    }

    // ------------------------------------------------------------------
    // Internal helpers
    // ------------------------------------------------------------------

    function _checkRangeShape(int24 lower, int24 upper, int24 spacing, int24 minWidth, int24 maxWidth) internal pure {
        if (lower >= upper || lower % spacing != 0 || upper % spacing != 0) revert InvalidRange();
        if (lower < TickMath.minUsableTick(spacing) || upper > TickMath.maxUsableTick(spacing)) revert InvalidRange();
        int24 width = upper - lower;
        if (width < minWidth || width > maxWidth) revert InvalidRange();
    }

    function _positionLiquidity() internal view returns (uint128 liquidity) {
        (liquidity,,) = poolManager.getPositionInfo(_poolId, address(this), tickLower, tickUpper, bytes32(0));
    }

    function _modify(int24 lower, int24 upper, int256 liquidityDelta) internal returns (BalanceDelta delta) {
        (delta,) = poolManager.modifyLiquidity(
            poolKey(), ModifyLiquidityParams(lower, upper, liquidityDelta, bytes32(0)), bytes("")
        );
    }

    /// @dev Zero-delta "poke" that collects the position's fees into idle balances. Skipped for an empty position
    ///      (v4 reverts with CannotUpdateEmptyPosition).
    function _collectFees() internal returns (int256 net0, int256 net1) {
        if (_positionLiquidity() == 0) return (0, 0);
        BalanceDelta d = _modify(tickLower, tickUpper, 0);
        net0 = d.amount0();
        net1 = d.amount1();
        if (net0 > 0 || net1 > 0) {
            idle0 += uint256(net0);
            idle1 += uint256(net1);
            feesEarned0 += uint256(net0);
            feesEarned1 += uint256(net1);
            emit FeesCollected(uint256(net0), uint256(net1));
        }
    }

    /// @dev Pays (net < 0) or takes (net > 0) the vault's net delta in one currency.
    function _settle(Currency currency, int256 net) internal {
        if (net < 0) {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransfer(address(poolManager), uint256(-net));
            poolManager.settle();
        } else if (net > 0) {
            poolManager.take(currency, address(this), uint256(net));
        }
    }

    /// @dev Works out shares and what they cost, after fees were collected.
    function _quoteDeposit(uint256 max0, uint256 max1, uint256 supply)
        internal
        view
        returns (uint256 shares, uint128 addLiquidity, uint256 idleIn0, uint256 idleIn1)
    {
        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(_poolId);
        if (supply == 0) {
            // First deposit: shares = liquidity. Size it 1 wei under the budget, because the pool rounds
            // amounts up and LiquidityAmounts rounds down. Any idle tokens already in the vault (rare: e.g.
            // a slash before any deposit) go to the first depositor.
            addLiquidity = LiquidityAmounts.getLiquidityForAmounts(
                sqrtPriceX96,
                TickMath.getSqrtPriceAtTick(tickLower),
                TickMath.getSqrtPriceAtTick(tickUpper),
                _sub1(max0),
                _sub1(max1)
            );
            if (addLiquidity <= MIN_SHARES) revert DepositTooSmall();
            return (addLiquidity, addLiquidity, 0, 0);
        }
        uint128 liquidity = _positionLiquidity();
        shares = _sharesForBudget(max0, max1, DepositCtx(supply, liquidity, tick, sqrtPriceX96));
        // Checked: a budget large enough to need more than 2^128 liquidity reverts instead of wrapping.
        addLiquidity = SafeCast.toUint128(FullMath.mulDivRoundingUp(liquidity, shares, supply));
        idleIn0 = FullMath.mulDivRoundingUp(idle0, shares, supply);
        idleIn1 = FullMath.mulDivRoundingUp(idle1, shares, supply);
    }

    /// @dev Pool state used to price a deposit. A struct keeps the stack shallow.
    struct DepositCtx {
        uint256 supply;
        uint128 liquidity;
        int24 tick;
        uint160 sqrtPriceX96;
    }

    /// @dev Largest share amount whose cost (rounded up in the vault's favour) fits within the budget.
    function _sharesForBudget(uint256 max0, uint256 max1, DepositCtx memory ctx)
        internal
        view
        returns (uint256 shares)
    {
        (uint256 total0, uint256 total1) = _amountsForLiquidity(
            ctx.liquidity, ctx.tick, ctx.sqrtPriceX96, tickLower, tickUpper, true
        );
        total0 += idle0;
        total1 += idle1;
        if (total0 == 0 && total1 == 0) revert EmptyVault();

        shares = type(uint256).max;
        if (total0 > 0) shares = FullMath.mulDiv(max0, ctx.supply, total0);
        if (total1 > 0) {
            uint256 s1 = FullMath.mulDiv(max1, ctx.supply, total1);
            if (s1 < shares) shares = s1;
        }
        // Rounding up the cost can overshoot the budget by a few wei. Step shares down until it fits.
        for (uint256 i; i < 4 && shares > 0; ++i) {
            (uint256 c0, uint256 c1) = _depositCost(shares, ctx);
            if (c0 <= max0 && c1 <= max1) return shares;
            uint256 cut = 1;
            if (c0 > max0) cut = FullMath.mulDivRoundingUp(c0 - max0, ctx.supply, total0) + 1;
            if (c1 > max1) {
                uint256 cut1 = FullMath.mulDivRoundingUp(c1 - max1, ctx.supply, total1) + 1;
                if (cut1 > cut) cut = cut1;
            }
            shares = shares > cut ? shares - cut : 0;
        }
        if (shares == 0) revert DepositTooSmall();
        revert Slippage();
    }

    function _depositCost(uint256 shares, DepositCtx memory ctx) internal view returns (uint256 c0, uint256 c1) {
        uint128 addLiquidity = SafeCast.toUint128(FullMath.mulDivRoundingUp(ctx.liquidity, shares, ctx.supply));
        (c0, c1) = _amountsForLiquidity(addLiquidity, ctx.tick, ctx.sqrtPriceX96, tickLower, tickUpper, true);
        c0 += FullMath.mulDivRoundingUp(idle0, shares, ctx.supply);
        c1 += FullMath.mulDivRoundingUp(idle1, shares, ctx.supply);
    }

    /// @dev Same branch logic as v4's Pool.modifyLiquidity, so the result matches what the pool charges.
    function _amountsForLiquidity(
        uint128 liquidity,
        int24 tick,
        uint160 sqrtPriceX96,
        int24 lower,
        int24 upper,
        bool roundUp
    ) internal pure returns (uint256 amount0, uint256 amount1) {
        if (liquidity == 0) return (0, 0);
        uint160 sqrtLower = TickMath.getSqrtPriceAtTick(lower);
        uint160 sqrtUpper = TickMath.getSqrtPriceAtTick(upper);
        if (tick < lower) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtLower, sqrtUpper, liquidity, roundUp);
        } else if (tick < upper) {
            amount0 = SqrtPriceMath.getAmount0Delta(sqrtPriceX96, sqrtUpper, liquidity, roundUp);
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtPriceX96, liquidity, roundUp);
        } else {
            amount1 = SqrtPriceMath.getAmount1Delta(sqrtLower, sqrtUpper, liquidity, roundUp);
        }
    }

    /// @dev Value of (amount0, amount1) divided by the sqrt price, i.e. in units of token1 / sqrtP. Only ratios and
    ///      differences of it are used; dividing by the sqrt price keeps both terms within 256 bits at any tick.
    function _value(uint256 amount0, uint256 amount1, uint160 sqrtPriceX96) internal pure returns (uint256) {
        return FullMath.mulDiv(amount0, sqrtPriceX96, 1 << 96) + FullMath.mulDiv(amount1, 1 << 96, sqrtPriceX96);
    }

    function _sub1(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : x - 1;
    }
}
