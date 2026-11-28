// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {PactVault} from "../src/PactVault.sol";
import {PactFactory} from "../src/PactFactory.sol";

/// @notice Trading activity for demos (DEMO ONLY), on the pool of the factory's first vault:
///   swaps(factory, router, rounds)  trades back and forth around the current price so vaults earn fees
///   moveTo(factory, router, tick)   moves the price to a tick (e.g. out of the vaults' range)
///
///   forge script script/DemoActivity.s.sol --sig "swaps(address,address,uint256)" <FACTORY> <ROUTER> 5 \
///     --rpc-url <RPC> --broadcast --private-key <KEY>
contract DemoActivity is Script {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    function swaps(PactFactory factory, PoolSwapTest router, uint256 rounds) external {
        PoolKey memory key = PactVault(factory.vaultAt(0).vault).poolKey();
        IPoolManager pm = factory.poolManager();
        int24 start = _tick(pm, key);
        vm.startBroadcast();
        _approve(key, router);
        for (uint256 i; i < rounds; ++i) {
            _swapTo(pm, router, key, start - 30);
            _swapTo(pm, router, key, start + 30);
        }
        _swapTo(pm, router, key, start);
        vm.stopBroadcast();
        console.log("tick", vm.toString(_tick(pm, key)));
    }

    function moveTo(PactFactory factory, PoolSwapTest router, int24 target) external {
        PoolKey memory key = PactVault(factory.vaultAt(0).vault).poolKey();
        IPoolManager pm = factory.poolManager();
        vm.startBroadcast();
        _approve(key, router);
        _swapTo(pm, router, key, target);
        vm.stopBroadcast();
        console.log("tick", vm.toString(_tick(pm, key)));
    }

    function _tick(IPoolManager pm, PoolKey memory key) internal view returns (int24 tick) {
        (, tick,,) = pm.getSlot0(key.toId());
    }

    function _approve(PoolKey memory key, PoolSwapTest router) internal {
        IERC20(Currency.unwrap(key.currency0)).approve(address(router), type(uint256).max);
        IERC20(Currency.unwrap(key.currency1)).approve(address(router), type(uint256).max);
    }

    /// @dev Sells up to half of the input token's balance; the price limit stops the swap at `target`.
    function _swapTo(IPoolManager pm, PoolSwapTest router, PoolKey memory key, int24 target) internal {
        int24 current = _tick(pm, key);
        if (target == current) return;
        bool zeroForOne = target < current;
        (, address me,) = vm.readCallers();
        uint256 budget = IERC20(Currency.unwrap(zeroForOne ? key.currency0 : key.currency1)).balanceOf(me) / 2;
        if (budget == 0) return;
        router.swap(
            key,
            SwapParams(zeroForOne, -int256(budget), TickMath.getSqrtPriceAtTick(target)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }
}
