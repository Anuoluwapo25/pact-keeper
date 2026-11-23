// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {IPactVault} from "../../src/interfaces/IPactVault.sol";

/// @dev Minimal IPactVault for testing the hook in isolation.
contract MockVault is IPactVault {
    PoolId public poolId;
    int24 public lower;
    int24 public upper;

    constructor(PoolId _poolId, int24 _lower, int24 _upper) {
        poolId = _poolId;
        lower = _lower;
        upper = _upper;
    }

    function activeRange() external view returns (int24, int24) {
        return (lower, upper);
    }

    function widthLimits() external pure returns (int24, int24) {
        return (120, 1200);
    }
}
