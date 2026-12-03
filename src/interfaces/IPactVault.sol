// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice The hard rules every rebalance must satisfy. Set once in the vault constructor and enforced by the
///         vault at execution time, whoever triggers the rebalance (a curator, or a set of approvers).
struct Mandate {
    PoolKey poolKey;
    address manager; // the PactManager allowed to trigger rebalances and credit slashed bonds
    int24 minWidthTicks;
    int24 maxWidthTicks;
    uint32 minRebalanceInterval; // seconds
    uint16 maxPriceDeviationBps; // current price vs start-of-block price
    uint32 maxOutOfRangeDuration; // seconds
    uint16 maxSwapSlippageBps; // how far a rebalance's own swap may move the pool price; 0 = the vault never swaps
    uint16 minDeployedBps; // smallest share of the vault's value a rebalance must put into the new position
    uint16 maxExposureBps; // largest share of the vault's value a rebalance may put into the position
}

/// @notice The vault functions PactHook and PactManager rely on.
interface IPactVault {
    /// @notice The pool this vault provides liquidity to.
    function poolId() external view returns (PoolId);

    /// @notice The pool key this vault is bound to.
    function poolKey() external view returns (PoolKey memory);

    /// @notice The vault's current position range [tickLower, tickUpper).
    function activeRange() external view returns (int24 tickLower, int24 tickUpper);

    /// @notice The mandate's allowed range width, in ticks.
    function widthLimits() external view returns (int24 minWidthTicks, int24 maxWidthTicks);

    /// @notice How long the position may stay out of range before curators become slashable.
    function maxOutOfRangeDuration() external view returns (uint32);

    /// @notice Number of executed rebalances. Proposals are bound to this value so they can't be replayed.
    function rebalanceCount() external view returns (uint64);

    /// @notice True while LPs other than the permanently locked dead shares hold shares.
    function hasLPs() external view returns (bool);

    /// @notice Reverts unless [lower, upper) has a mandate-compliant shape and contains the current price.
    function checkRange(int24 lower, int24 upper) external view;

    /// @notice Moves the position. Manager only. Every mandate rule is checked here.
    function rebalance(int24 newTickLower, int24 newTickUpper) external;

    /// @notice Pulls `amount` of slashed bond from the manager into the LPs' idle balance. Manager only.
    function receiveSlash(uint256 amount, bool inCurrency0) external;

    /// @notice Collects the position's pending trading fees into the vault. Callable by anyone.
    function collectFees() external;

    /// @notice Tokens attributable to shareholders: position principal plus idle balances.
    function totalAmounts() external view returns (uint256 amount0, uint256 amount1);

    /// @notice How far the current price is from the start-of-block price, in bps of price.
    function priceDeviationBps() external view returns (uint256);

    /// @notice The mandate's largest allowed price move within a block, in bps.
    function maxPriceDeviationBps() external view returns (uint16);

    /// @notice Mints performance-fee shares. Only the vault's manager.
    function mintFeeShares(address to, uint256 shares) external;
}
