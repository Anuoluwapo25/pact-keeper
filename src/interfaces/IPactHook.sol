// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice The PactHook functions PactVault and PactManager call.
interface IPactHook {
    /// @notice The pool price before the first swap of the current block (or the current price if no swap yet).
    function getStartOfBlockPrice(PoolId poolId) external view returns (uint160 sqrtPriceX96);

    /// @notice When `vault`'s position went out of range (0 if in range).
    function outOfRangeSince(address vault) external view returns (uint256);

    /// @notice The pool `vault` is registered for; zero if it is not registered (never was, or was pruned).
    function poolOfVault(address vault) external view returns (PoolId);

    /// @notice Records the vault's new range and re-evaluates its out-of-range clock. Called by the vault itself.
    function onRangeChanged(int24 tickLower, int24 tickUpper) external;
}
