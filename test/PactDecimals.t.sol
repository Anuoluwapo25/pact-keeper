// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {DemoMarket} from "../script/lib/DemoMarket.sol";

/// @notice The same flows on a USDC (6 decimals) / WETH (18 decimals) pool at 1 WETH = 3000 USDC, with the small
///         amounts a testnet user gets from faucets: deposit a few USDC, WETH bond, rebalance, slash, withdraw.
contract DecimalsTest is PactBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    MockERC20 usdc;
    MockERC20 weth;
    PoolKey k;
    bool usdcIs0;
    int24 centre;
    PactVault v;
    PactManager m;
    uint256 constant BOND = 0.005 ether;

    function setUp() public override {
        super.setUp();
        usdc = new MockERC20("USD Coin", "USDC", 6);
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdcIs0 = address(usdc) < address(weth);
        (address t0, address t1) = usdcIs0 ? (address(usdc), address(weth)) : (address(weth), address(usdc));
        k = PoolKey(Currency.wrap(t0), Currency.wrap(t1), 3000, SPACING, IHooks(address(hook)));
        centre = DemoMarket.tickForEthPrice(usdcIs0, 3000, SPACING);
        factory.initializePool(k, TickMath.getSqrtPriceAtTick(centre));

        PactFactory.CreateParams memory p = _params(k, _config(PactManager.Mode.Autonomous, 0), _one(curator));
        p.initialTickLower = centre - 300;
        p.initialTickUpper = centre + 300;
        p.management.minBond = BOND;
        p.management.bondIsCurrency0 = !usdcIs0; // bond in WETH
        (address va, address ma) = factory.createVault(p);
        (v, m) = (PactVault(va), PactManager(ma));

        address[3] memory users = [curator, alice, reporter];
        for (uint256 i; i < users.length; ++i) {
            usdc.mint(users[i], 1_000e6);
            weth.mint(users[i], 1 ether);
            vm.startPrank(users[i]);
            usdc.approve(va, type(uint256).max);
            weth.approve(va, type(uint256).max);
            weth.approve(ma, type(uint256).max);
            vm.stopPrank();
        }
        usdc.mint(address(this), 1_000_000e6);
        weth.mint(address(this), 1_000 ether);
        usdc.approve(address(swapRouter), type(uint256).max);
        weth.approve(address(swapRouter), type(uint256).max);

        vm.prank(curator);
        m.postBond(BOND);
    }

    function _depositUsdc(address who, uint256 usdcAmount)
        internal
        returns (uint256 shares, uint256 paidUsdc, uint256 paidWeth)
    {
        uint256 wethMax = 2 * DemoMarket.wethFor(usdcAmount, 3000);
        (uint256 a0, uint256 a1) = usdcIs0 ? (usdcAmount, wethMax) : (wethMax, usdcAmount);
        uint256 p0;
        uint256 p1;
        vm.prank(who);
        (shares, p0, p1) = v.deposit(a0, a1);
        (paidUsdc, paidWeth) = usdcIs0 ? (p0, p1) : (p1, p0);
    }

    function test_centreTickPricesEthAt3000() public view {
        (uint160 sqrtP,,,) = manager.getSlot0(k.toId());
        // price = token1 per token0 in base units; convert to USDC per WETH.
        uint256 p = uint256(sqrtP) * uint256(sqrtP) >> 96; // token1/token0 * 2^96
        uint256 usdPerEth = usdcIs0 ? (1e18 << 96) / p / 1e6 : p * 1e18 / 1e6 >> 96;
        assertApproxEqRel(usdPerEth, 3000, 0.01e18, "within 1% of 3000 (tick rounding)");
    }

    function test_smallFaucetSizedDeposit_andWithdraw() public {
        (uint256 shares, uint256 paidUsdc, uint256 paidWeth) = _depositUsdc(alice, 2e6); // 2 USDC
        assertGt(shares, 0);
        assertApproxEqAbs(paidUsdc, 2e6, 1, "spends the USDC budget");
        // Centred range: roughly equal value in each token, so ~2 USDC worth of WETH (~0.00067 WETH).
        assertApproxEqRel(paidWeth, DemoMarket.wethFor(2e6, 3000), 0.05e18);

        uint256 u0 = usdc.balanceOf(alice);
        uint256 w0 = weth.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(shares);
        assertApproxEqAbs(usdc.balanceOf(alice) - u0, paidUsdc, 2, "USDC back, minus rounding dust");
        assertApproxEqRel(weth.balanceOf(alice) - w0, paidWeth, 0.0001e18);
    }

    function test_rebalance_andSlash_withWethBond() public {
        _depositUsdc(alice, 5e6);
        uint256 out = 1_000_000e6;
        // Push the price below the vault's range: sell token0 down to centre - 600.
        swapRouter.swap(
            k,
            SwapParams(true, -int256(usdcIs0 ? out : 100 ether), TickMath.getSqrtPriceAtTick(centre - 600)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        assertGt(hook.outOfRangeSince(address(v)), 0);

        // The curator can still fix it in time...
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        m.rebalance(centre - 900, centre - 300);
        assertEq(hook.outOfRangeSince(address(v)), 0);

        // ...and a later neglected episode is slashed in WETH, credited to LPs.
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
        swapRouter.swap(
            k,
            SwapParams(true, -int256(usdcIs0 ? out : 100 ether), TickMath.getSqrtPriceAtTick(centre - 1500)),
            PoolSwapTest.TestSettings(false, false),
            ""
        );
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        uint256 idleBefore = usdcIs0 ? v.idle1() : v.idle0();
        uint256 repBefore = weth.balanceOf(reporter);
        vm.prank(reporter);
        m.slash(curator);
        uint256 slashed = BOND * SLASH_BPS / 10_000;
        uint256 bounty = slashed * BOUNTY_BPS / 10_000;
        assertEq(weth.balanceOf(reporter) - repBefore, bounty);
        assertEq((usdcIs0 ? v.idle1() : v.idle0()) - idleBefore, slashed - bounty);
    }

    function test_tinyDeposit_rejected() public {
        vm.prank(alice);
        vm.expectRevert(PactVault.DepositTooSmall.selector);
        v.deposit(1, 1);
    }
}
