// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice The immutable rules a curator must follow. Set once in the vault constructor.
struct Mandate {
    PoolKey poolKey;
    address curator;
    int24 minWidthTicks;
    int24 maxWidthTicks;
    uint32 minRebalanceInterval; // seconds
    uint16 maxPriceDeviationBps; // current price vs start-of-block price
    uint32 maxOutOfRangeDuration; // seconds
    uint256 minBond; // in the bond currency (one of the pool's two currencies)
    uint16 slashBps; // share of the bond slashed per offense
    uint16 reporterBountyBps; // share of the slash paid to the reporter
}

/// @notice The vault views PactHook relies on.
interface IPactVault {
    /// @notice The pool this vault provides liquidity to.
    function poolId() external view returns (PoolId);

    /// @notice The vault's current position range [tickLower, tickUpper).
    function activeRange() external view returns (int24 tickLower, int24 tickUpper);

    /// @notice The mandate's allowed range width, in ticks.
    function widthLimits() external view returns (int24 minWidthTicks, int24 maxWidthTicks);
}
