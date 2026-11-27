// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";

/// @notice Price helpers for the USDC (6 decimals) / WETH (18 decimals) demo pools.
library DemoMarket {
    /// @notice The tick, rounded down to `spacing`, at which 1 WETH = `usdPerEth` USDC.
    /// @param usdcIsToken0 Whether USDC sorts before WETH (pool prices are token1 per token0, in base units).
    function tickForEthPrice(bool usdcIsToken0, uint256 usdPerEth, int24 spacing) internal pure returns (int24) {
        uint256 usdcUnits = usdPerEth * 1e6;
        uint256 wethUnits = 1e18;
        (uint256 amount0, uint256 amount1) = usdcIsToken0 ? (usdcUnits, wethUnits) : (wethUnits, usdcUnits);
        uint160 sqrtPriceX96 = uint160(Math.sqrt(FullMath.mulDiv(amount1, 1 << 192, amount0)));
        int24 tick = TickMath.getTickAtSqrtPrice(sqrtPriceX96);
        int24 rem = tick % spacing;
        return rem < 0 ? tick - rem - spacing : tick - rem;
    }

    /// @notice WETH (in wei) worth `usdcUnits` of USDC at `usdPerEth`.
    function wethFor(uint256 usdcUnits, uint256 usdPerEth) internal pure returns (uint256) {
        return usdcUnits * 1e12 / usdPerEth;
    }
}
