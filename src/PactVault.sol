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
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {IPactVault, Mandate} from "./interfaces/IPactVault.sol";
import {IPactHook} from "./interfaces/IPactHook.sol";

/// @title PactVault
/// @notice A single-pool LP vault managed by a bonded curator under an immutable mandate.
///         LPs hold ERC20 shares: a pro-rata claim on the vault's position liquidity plus its idle tokens.
///         The curator can only move the position within the mandate. If the position stays out of range
///         for too long, anyone can slash the curator's bond into the vault and suspend the curator.
///         Withdrawals never depend on the curator's status or bond.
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
    /// @notice Delay between requesting and executing a bond withdrawal.
    uint256 public constant BOND_WITHDRAWAL_DELAY = 7 days;

    enum Action {
        Deposit,
        Withdraw,
        Rebalance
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

    address public immutable curator;
    int24 public immutable minWidthTicks;
    int24 public immutable maxWidthTicks;
    uint32 public immutable minRebalanceInterval;
    uint16 public immutable maxPriceDeviationBps;
    uint32 public immutable maxOutOfRangeDuration;
    uint256 public immutable minBond;
    uint16 public immutable slashBps;
    uint16 public immutable reporterBountyBps;
    /// @notice True if the bond is paid in currency0, false if in currency1.
    bool public immutable bondIsCurrency0;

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

    /// @notice The curator's bond, held by this contract and kept separate from LP assets.
    uint256 public bond;
    uint256 public pendingBondWithdrawal;
    uint256 public bondWithdrawalUnlockAt;
    bool public curatorSuspended;
    uint256 public lastRebalance;

    // ------------------------------------------------------------------
    // Errors
    // ------------------------------------------------------------------

    error NotPoolManager();
    error NotCurator();
    error CuratorIsSuspended();
    error InsufficientBond();
    error InvalidMandate();
    error InvalidBondCurrency();
    error InvalidRange();
    error RangeNotContainingPrice();
    error RebalanceTooSoon();
    error PriceDeviationTooHigh(uint256 deviationBps);
    error ZeroAmount();
    error DepositTooSmall();
    error EmptyVault();
    error Slippage();
    error NoPendingWithdrawal();
    error WithdrawalLocked();
    error BondBelowMinimum();
    error NotNegligent();

    // ------------------------------------------------------------------
    // Events
    // ------------------------------------------------------------------

    event Deposit(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdraw(address indexed owner, uint256 shares, uint256 amount0, uint256 amount1);
    event Rebalance(int24 oldTickLower, int24 oldTickUpper, int24 newTickLower, int24 newTickUpper, uint128 liquidity);
    event FeesCollected(uint256 fees0, uint256 fees1);
    event BondPosted(address indexed curator, uint256 amount, uint256 totalBond);
    event BondWithdrawalRequested(uint256 amount, uint256 unlockAt);
    event BondWithdrawn(uint256 amount, uint256 remainingBond);
    event Slashed(address indexed reporter, uint256 slashAmount, uint256 bounty, uint256 toVault);
    event CuratorSuspended(address indexed curator);

    modifier onlyCurator() {
        if (msg.sender != curator) revert NotCurator();
        _;
    }

    /// @param m The mandate. Immutable after deployment.
    /// @param bondCurrency_ The bond token. Must be one of the pool's two currencies, so slashed funds become LP assets.
    /// @param initialTickLower Starting lower tick, validated against the mandate.
    /// @param initialTickUpper Starting upper tick, validated against the mandate.
    constructor(
        IPoolManager _poolManager,
        Mandate memory m,
        Currency bondCurrency_,
        int24 initialTickLower,
        int24 initialTickUpper,
        string memory name_,
        string memory symbol_
    ) ERC20(name_, symbol_) {
        if (
            m.curator == address(0) || m.minWidthTicks <= 0 || m.minWidthTicks > m.maxWidthTicks
                || m.slashBps > BPS || m.reporterBountyBps > BPS || m.maxPriceDeviationBps > BPS
                || m.poolKey.currency0.isAddressZero() // MVP: ERC20 pools only
        ) revert InvalidMandate();
        if (bondCurrency_ == m.poolKey.currency0) bondIsCurrency0 = true;
        else if (!(bondCurrency_ == m.poolKey.currency1)) revert InvalidBondCurrency();

        poolManager = _poolManager;
        currency0 = m.poolKey.currency0;
        currency1 = m.poolKey.currency1;
        fee = m.poolKey.fee;
        tickSpacing = m.poolKey.tickSpacing;
        hooks = m.poolKey.hooks;
        _poolId = m.poolKey.toId();

        curator = m.curator;
        minWidthTicks = m.minWidthTicks;
        maxWidthTicks = m.maxWidthTicks;
        minRebalanceInterval = m.minRebalanceInterval;
        maxPriceDeviationBps = m.maxPriceDeviationBps;
        maxOutOfRangeDuration = m.maxOutOfRangeDuration;
        minBond = m.minBond;
        slashBps = m.slashBps;
        reporterBountyBps = m.reporterBountyBps;

        _checkRangeShape(initialTickLower, initialTickUpper, m.poolKey.tickSpacing, m.minWidthTicks, m.maxWidthTicks);
        tickLower = initialTickLower;
        tickUpper = initialTickUpper;
    }

    // ------------------------------------------------------------------
    // LP functions
    // ------------------------------------------------------------------

    /// @notice Deposits up to `amount0Max`/`amount1Max` and mints shares. The vault takes the largest pro-rata slice
    ///         of its current composition (position liquidity + idle tokens) those amounts can pay for.
    /// @dev Reverts if the curator's bond is below `minBond` or the curator is suspended.
    /// @return shares Shares minted to the caller.
    /// @return amount0 Token0 actually paid.
    /// @return amount1 Token1 actually paid.
    function deposit(uint256 amount0Max, uint256 amount1Max)
        external
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        if (curatorSuspended) revert CuratorIsSuspended();
        if (bond < minBond) revert InsufficientBond();
        if (amount0Max == 0 && amount1Max == 0) revert ZeroAmount();
        bytes memory res =
            poolManager.unlock(abi.encode(Action.Deposit, abi.encode(msg.sender, amount0Max, amount1Max)));
        (shares, amount0, amount1) = abi.decode(res, (uint256, uint256, uint256));
        emit Deposit(msg.sender, shares, amount0, amount1);
    }

    /// @notice Burns `shares` and returns the caller's pro-rata liquidity and idle tokens (including collected fees).
    /// @dev Deliberately independent of curator status, suspension and bond.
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
    // Curator functions
    // ------------------------------------------------------------------

    /// @notice Moves the whole position to [newTickLower, newTickUpper). No swap happens: tokens that don't fit
    ///         the new range stay idle and still count toward share value.
    /// @dev Mandate checks: width and tick alignment, minimum interval, in-block price deviation, and the
    ///      new range must contain the current tick.
    function rebalance(int24 newTickLower, int24 newTickUpper) external nonReentrant onlyCurator {
        if (curatorSuspended) revert CuratorIsSuspended();
        _checkRangeShape(newTickLower, newTickUpper, tickSpacing, minWidthTicks, maxWidthTicks);
        if (lastRebalance != 0 && block.timestamp < lastRebalance + minRebalanceInterval) revert RebalanceTooSoon();
        (, int24 tick,,) = poolManager.getSlot0(_poolId);
        if (tick < newTickLower || tick >= newTickUpper) revert RangeNotContainingPrice();
        uint256 deviation = priceDeviationBps();
        if (deviation > maxPriceDeviationBps) revert PriceDeviationTooHigh(deviation);

        int24 oldLower = tickLower;
        int24 oldUpper = tickUpper;
        bytes memory res = poolManager.unlock(abi.encode(Action.Rebalance, abi.encode(newTickLower, newTickUpper)));
        uint128 newLiquidity = abi.decode(res, (uint128));

        lastRebalance = block.timestamp;
        IPactHook(address(hooks)).onRangeChanged(_poolId);
        emit Rebalance(oldLower, oldUpper, newTickLower, newTickUpper, newLiquidity);
    }

    /// @notice Adds `amount` of the bond currency to the curator's bond.
    function postBond(uint256 amount) external nonReentrant onlyCurator {
        if (amount == 0) revert ZeroAmount();
        _bondToken().safeTransferFrom(msg.sender, address(this), amount);
        bond += amount;
        emit BondPosted(msg.sender, amount, bond);
    }

    /// @notice Starts the withdrawal delay for `amount` of bond. Replaces any earlier request.
    /// @dev The amount stays in `bond` (and stays slashable) until executed.
    function requestBondWithdrawal(uint256 amount) external onlyCurator {
        if (amount == 0) revert ZeroAmount();
        if (amount > bond) revert InsufficientBond();
        pendingBondWithdrawal = amount;
        bondWithdrawalUnlockAt = block.timestamp + BOND_WITHDRAWAL_DELAY;
        emit BondWithdrawalRequested(amount, bondWithdrawalUnlockAt);
    }

    /// @notice Pays out a requested bond withdrawal after the delay. Only ever pays the curator.
    /// @dev While LPs (beyond the dead shares) are in the vault, the bond can't go below `minBond`.
    ///      If the bond was slashed meanwhile, at most the remaining bond is paid.
    function executeBondWithdrawal() external nonReentrant onlyCurator {
        uint256 amount = pendingBondWithdrawal;
        if (amount == 0) revert NoPendingWithdrawal();
        if (block.timestamp < bondWithdrawalUnlockAt) revert WithdrawalLocked();
        if (amount > bond) amount = bond;
        uint256 remaining = bond - amount;
        if (totalSupply() > MIN_SHARES && remaining < minBond) revert BondBelowMinimum();

        pendingBondWithdrawal = 0;
        bondWithdrawalUnlockAt = 0;
        bond = remaining;
        _bondToken().safeTransfer(curator, amount);
        emit BondWithdrawn(amount, remaining);
    }

    // ------------------------------------------------------------------
    // Slashing
    // ------------------------------------------------------------------

    /// @notice Slashes the curator if the position has been out of range longer than the mandate allows.
    ///         Callable by anyone. The reporter gets `reporterBountyBps` of the slash, and the rest goes to LPs.
    /// @dev One slash per curator: the curator is suspended and can't fix the range afterwards, so a later
    ///      out-of-range period would be the same negligence episode.
    function slashForNegligence() external nonReentrant {
        if (curatorSuspended) revert CuratorIsSuspended();
        uint256 since = IPactHook(address(hooks)).outOfRangeSince(_poolId);
        if (since == 0 || block.timestamp - since <= maxOutOfRangeDuration) revert NotNegligent();

        uint256 slashAmount = bond * slashBps / BPS;
        uint256 bounty = slashAmount * reporterBountyBps / BPS;
        uint256 toVault = slashAmount - bounty;

        bond -= slashAmount;
        if (bondIsCurrency0) idle0 += toVault;
        else idle1 += toVault;
        curatorSuspended = true;
        IPactHook(address(hooks)).clearOutOfRange(_poolId);

        if (bounty > 0) _bondToken().safeTransfer(msg.sender, bounty);
        emit Slashed(msg.sender, slashAmount, bounty, toVault);
        emit CuratorSuspended(curator);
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
        int256 net0;
        int256 net1;

        // 1. Remove everything from the old range. The delta includes accrued fees.
        uint128 liquidity = _positionLiquidity();
        if (liquidity > 0) {
            BalanceDelta d = _modify(tickLower, tickUpper, -int256(uint256(liquidity)));
            net0 += d.amount0();
            net1 += d.amount1();
            idle0 += uint256(uint128(d.amount0()));
            idle1 += uint256(uint128(d.amount1()));
        }

        // 2. Switch range before adding: the hook checks adds against the vault's active range.
        tickLower = newLower;
        tickUpper = newUpper;

        // 3. Add as much liquidity as the idle balances allow; leftovers stay idle.
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(_poolId);
        uint128 newLiquidity = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(newLower),
            TickMath.getSqrtPriceAtTick(newUpper),
            _sub1(idle0),
            _sub1(idle1)
        );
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
            curator: curator,
            minWidthTicks: minWidthTicks,
            maxWidthTicks: maxWidthTicks,
            minRebalanceInterval: minRebalanceInterval,
            maxPriceDeviationBps: maxPriceDeviationBps,
            maxOutOfRangeDuration: maxOutOfRangeDuration,
            minBond: minBond,
            slashBps: slashBps,
            reporterBountyBps: reporterBountyBps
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

    /// @notice The bond currency.
    function bondCurrency() public view returns (Currency) {
        return bondIsCurrency0 ? currency0 : currency1;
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
        addLiquidity = uint128(FullMath.mulDivRoundingUp(liquidity, shares, supply));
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
    function _sharesForBudget(uint256 max0, uint256 max1, DepositCtx memory ctx) internal view returns (uint256 shares) {
        (uint256 total0, uint256 total1) =
            _amountsForLiquidity(ctx.liquidity, ctx.tick, ctx.sqrtPriceX96, tickLower, tickUpper, true);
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
        uint128 addLiquidity = uint128(FullMath.mulDivRoundingUp(ctx.liquidity, shares, ctx.supply));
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

    function _bondToken() internal view returns (IERC20) {
        return IERC20(Currency.unwrap(bondIsCurrency0 ? currency0 : currency1));
    }

    function _sub1(uint256 x) internal pure returns (uint256) {
        return x == 0 ? 0 : x - 1;
    }
}
