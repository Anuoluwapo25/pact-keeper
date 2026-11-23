// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";

/// @title IPriceOracle
/// @notice Interface stub for an external price reference. Not used by the MVP.
/// @dev A future version could compare the pool price against this oracle in
///      `rebalance` to also catch price manipulation that spans multiple blocks,
///      which the start-of-block check in PactHook cannot detect.
interface IPriceOracle {
    /// @notice Reference sqrt price (Q64.96, token1 per token0) for the pool's pair.
    /// @return sqrtPriceX96 The reference price.
    /// @return updatedAt Timestamp of the last update, used to reject stale prices.
    function getSqrtPriceX96(PoolKey calldata key) external view returns (uint160 sqrtPriceX96, uint256 updatedAt);
}
