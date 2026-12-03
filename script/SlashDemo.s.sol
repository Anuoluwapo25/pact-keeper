// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console} from "forge-std/Script.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {DemoMarket} from "./lib/DemoMarket.sol";

/// @notice Live slash demo (v2). Creates, through an existing PactFactory, a vault whose mandate allows only
///         2 minutes out of range, so the whole story fits in a demo:
///
///   1. setup(factory, router, usdc, weth)      USDC/WETH 0.05% pool + vault, WETH bond, 2 USDC deposit, then a swap
///                                              pushes the price out (needs ~3 USDC and ~0.01 WETH)
///   2. status(vault)                           the out-of-range clock and each curator's slash status (read-only)
///   3. slash(vault)                            after 2 minutes, anyone slashes: bounty to reporter, rest to LPs
///   4. withdraw(vault)                         the LP exits with their share of the slashed bond
///
/// Sepolia: always pass --gas-estimate-multiplier 1000 when broadcasting.
contract SlashDemo is Script {
    using StateLibrary for IPoolManager;

    uint24 constant DEMO_FEE = 500; // a second pool on the same hook
    int24 constant SPACING = 60;
    uint32 constant DEMO_MAX_OUT_OF_RANGE = 2 minutes;

    function setup(PactFactory factory, PoolSwapTest router, MockERC20 usdc, MockERC20 weth) external {
        bool usdcIs0 = address(usdc) < address(weth);
        PoolKey memory key = PoolKey(
            Currency.wrap(usdcIs0 ? address(usdc) : address(weth)),
            Currency.wrap(usdcIs0 ? address(weth) : address(usdc)),
            DEMO_FEE,
            SPACING,
            IHooks(address(factory.hook()))
        );
        int24 centre = DemoMarket.tickForEthPrice(usdcIs0, 3000, SPACING);
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        factory.initializePool(key, TickMath.getSqrtPriceAtTick(centre));
        (address v, address m) = _createVault(factory, key, centre, !usdcIs0, me);
        uint256 shares = _bondAndDeposit(v, m, usdc, weth, usdcIs0);
        _pushOut(router, key, centre, me);
        vm.stopBroadcast();

        console.log("Demo vault ", v);
        console.log("LP shares  ", shares);
        console.log("Price pushed out of range. Slash possible after", DEMO_MAX_OUT_OF_RANGE, "seconds.");
        _status(PactVault(v));
    }

    function _createVault(PactFactory factory, PoolKey memory key, int24 centre, bool wethIs0, address me)
        internal
        returns (address v, address m)
    {
        address[] memory curators = new address[](1);
        curators[0] = me;
        (v, m) = factory.createVault(
            PactFactory.CreateParams({
                key: key,
                minWidthTicks: 120,
                maxWidthTicks: 1200,
                minRebalanceInterval: 1 minutes,
                maxPriceDeviationBps: 100,
                maxOutOfRangeDuration: DEMO_MAX_OUT_OF_RANGE,
                maxSwapSlippageBps: 200, // a rebalance may swap, moving the price at most 2%
                minDeployedBps: 8000, // and must put at least 80% of the vault's value to work
                maxExposureBps: 10_000,
                initialTickLower: centre - 300,
                initialTickUpper: centre + 300,
                management: PactManager.Config({
                    mode: PactManager.Mode.Autonomous,
                    threshold: 0,
                    proposalTtl: 0,
                    changeDelay: 0,
                    minBond: 0.005 ether,
                    slashBps: 5000,
                    reporterBountyBps: 1000,
                    bondIsCurrency0: wethIs0, // bond in WETH
                    seatTaxBpsPerDay: 0,
                    priceFeed: address(0), // no price guard: this demo only pushes the price out and slashes
                    feedPricesToken1: false,
                    maxOracleDeviationBps: 0,
                    performanceFeeBps: 0
                }),
                curators: curators,
                name: "Pact Slash Demo",
                symbol: "pDEMO"
            })
        );
    }

    function _bondAndDeposit(address v, address m, MockERC20 usdc, MockERC20 weth, bool usdcIs0)
        internal
        returns (uint256 shares)
    {
        weth.approve(m, type(uint256).max);
        PactManager(m).postBond(0.005 ether);
        usdc.approve(v, type(uint256).max);
        weth.approve(v, type(uint256).max);
        uint256 usdcIn = 2e6;
        uint256 wethMax = 2 * DemoMarket.wethFor(usdcIn, 3000);
        (uint256 a0, uint256 a1) = usdcIs0 ? (usdcIn, wethMax) : (wethMax, usdcIn);
        (shares,,) = PactVault(v).deposit(a0, a1);
    }

    /// @dev A trader sells token0 until the price reaches centre - 600, below the vault's range. The swap stops
    ///      at that limit and uses only what it needs.
    function _pushOut(PoolSwapTest router, PoolKey memory key, int24 centre, address me) internal {
        MockERC20 token0 = MockERC20(Currency.unwrap(key.currency0));
        token0.approve(address(router), type(uint256).max);
        router.swap(
            key,
            SwapParams(true, -int256(token0.balanceOf(me)), TickMath.getSqrtPriceAtTick(centre - 600)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
    }

    function status(address vault) external view {
        _status(PactVault(vault));
    }

    function slash(address vault) external {
        PactManager m = PactManager(PactVault(vault).manager());
        address[] memory list = m.curatorList();
        vm.startBroadcast();
        for (uint256 i; i < list.length; ++i) {
            if (m.isSlashable(list[i])) {
                m.slash(list[i]);
                console.log("Slashed", list[i]);
            }
        }
        vm.stopBroadcast();
        _status(PactVault(vault));
    }

    function withdraw(address vault) external {
        PactVault v = PactVault(vault);
        vm.startBroadcast();
        (, address me,) = vm.readCallers();
        uint256 shares = v.balanceOf(me);
        (uint256 out0, uint256 out1) = v.withdraw(shares);
        vm.stopBroadcast();
        console.log("Withdrew shares", shares);
        console.log("  token0 out   ", out0);
        console.log("  token1 out   ", out1);
        _status(v);
    }

    function _status(PactVault vault) internal view {
        PactManager m = PactManager(vault.manager());
        (, int24 tick,,) = IPoolManager(address(vault.poolManager())).getSlot0(vault.poolId());
        (int24 lo, int24 hi) = vault.activeRange();
        uint256 since = m.hook().outOfRangeSince(address(vault));
        console.log("---- status ----");
        console.log("tick", vm.toString(tick), "range", string.concat(vm.toString(lo), " .. ", vm.toString(hi)));
        if (since == 0) console.log("in range");
        else console.log("out of range for (s)", block.timestamp - since, "limit (s)", vault.maxOutOfRangeDuration());
        address[] memory list = m.curatorList();
        for (uint256 i; i < list.length; ++i) {
            PactManager.Curator memory c = m.curatorInfo(list[i]);
            console.log("curator", list[i]);
            console.log("  bond", c.bond, c.suspended ? "SUSPENDED" : (m.isSlashable(list[i]) ? "SLASHABLE NOW" : "ok"));
        }
        (uint256 t0, uint256 t1) = vault.totalAmounts();
        console.log("LP assets 0 / 1  ", t0, t1);
    }
}
