// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";

/// @notice The PactHook functions PactVault calls.
interface IPactHook {
    /// @notice The pool price before the first swap of the current block (or the current price if no swap yet).
    function getStartOfBlockPrice(PoolId poolId) external view returns (uint160 sqrtPriceX96);

    /// @notice When the vault's position went out of range (0 if in range).
    function outOfRangeSince(PoolId poolId) external view returns (uint256);

    /// @notice Re-evaluates out-of-range tracking after the vault moved its range. Vault only.
    function onRangeChanged(PoolId poolId) external;

    /// @notice Clears the out-of-range clock after a slash. Vault only.
    function clearOutOfRange(PoolId poolId) external;
}
