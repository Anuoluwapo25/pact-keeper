// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {SqrtPriceMath} from "@uniswap/v4-core/src/libraries/SqrtPriceMath.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {SafeCast} from "@uniswap/v4-core/src/libraries/SafeCast.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";

/// @notice Deposit pricing at the uint128 liquidity limit, deposit slippage, and the mandate rule that the
///         rebalance cooldown ends before the out-of-range limit.
contract VaultHardeningTest is PactBase {
    using StateLibrary for IPoolManager;

    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
    }

    // ---------------------------------------------------------------- deposit liquidity limit

    /// @dev token0 budget whose pro-rata share count needs about `liquidityWanted` of new position liquidity.
    ///      token0 binds when the token1 budget is unlimited.
    function _budget0For(uint256 liquidityWanted) internal view returns (uint256) {
        uint128 liquidity = vault.positionLiquidity();
        (uint160 sqrtPriceX96,,,) = manager.getSlot0(poolId);
        uint256 total0 = SqrtPriceMath.getAmount0Delta(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(vault.tickUpper()), liquidity, true
        ) + vault.idle0();
        return FullMath.mulDivRoundingUp(liquidityWanted, total0, liquidity);
    }

    /// @notice A budget whose share count needs more than 2^128 liquidity reverts instead of being priced at the
    ///         wrapped (tiny) liquidity amount.
    function test_deposit_liquidityPast2pow128_reverts() public {
        _deposit(alice, 100e18, 100e18);
        uint256 max0 = _budget0For(uint256(1) << 128);

        vm.prank(bob);
        vm.expectRevert(SafeCast.SafeCastOverflow.selector);
        vault.deposit(max0, type(uint128).max);
    }

    /// @notice Budgets at and just past the limit never let a deposit-withdraw round trip take other holders' tokens.
    function testFuzz_deposit_pastLiquidityLimit_neverProfits(uint256 extra) public {
        _deposit(alice, 100e18, 100e18);
        extra = bound(extra, 0, 1e24);
        uint256 max0 = _budget0For((uint256(1) << 128) + extra);
        uint256 b0 = _bal(currency0, bob);
        uint256 b1 = _bal(currency1, bob);

        vm.prank(bob);
        try vault.deposit(max0, type(uint128).max) returns (uint256 shares, uint256, uint256) {
            vm.prank(bob);
            vault.withdraw(shares);
        } catch {
            return;
        }
        assertLe(_bal(currency0, bob), b0, "token0 gained");
        assertLe(_bal(currency1, bob), b1, "token1 gained");
    }

    /// @notice A deposit 10,000 times the vault's size still prices and mints normally.
    function test_deposit_largeBudget_stillProRata() public {
        uint256 sA = _deposit(alice, 100e18, 100e18);
        uint256 b0 = _bal(currency0, bob);
        uint256 b1 = _bal(currency1, bob);

        uint256 sB = _deposit(bob, USER_FUNDS, USER_FUNDS);
        assertApproxEqRel(sB, sA * (USER_FUNDS / 100e18), 1e12);

        vm.prank(bob);
        vault.withdraw(sB);
        assertLe(_bal(currency0, bob), b0);
        assertLe(_bal(currency1, bob), b1);
    }

    // ---------------------------------------------------------------- deposit minimum shares

    /// @notice Bob expects about Alice's share count for the same budget. A searcher pushes the price to the top of
    ///         the range first, so the same budget now buys far fewer shares: the minimum makes the deposit revert.
    function test_deposit_minShares_revertsAfterPricePush() public {
        uint256 expected = _deposit(alice, 100e18, 100e18);
        _swap(false, 1e30, 299);

        vm.prank(bob);
        vm.expectRevert(PactVault.Slippage.selector);
        vault.deposit(100e18, 100e18, expected * 99 / 100);
    }

    /// @notice The minimum is inclusive: exactly the shares the deposit mints passes, one more reverts.
    function test_deposit_minShares_boundary() public {
        _deposit(alice, 100e18, 100e18);
        uint256 snap = vm.snapshotState();
        uint256 shares = _deposit(bob, 50e18, 50e18);
        vm.revertToState(snap);

        vm.prank(bob);
        vm.expectRevert(PactVault.Slippage.selector);
        vault.deposit(50e18, 50e18, shares + 1);

        vm.prank(bob);
        (uint256 got,,) = vault.deposit(50e18, 50e18, shares);
        assertEq(got, shares);
        assertEq(vault.balanceOf(bob), shares);
    }

    /// @notice The minimum applies to the depositor's shares on the first deposit, after the dead shares.
    function test_deposit_minShares_firstDeposit() public {
        uint256 snap = vm.snapshotState();
        uint256 shares = _deposit(alice, 100e18, 100e18);
        vm.revertToState(snap);

        vm.prank(alice);
        vm.expectRevert(PactVault.Slippage.selector);
        vault.deposit(100e18, 100e18, shares + 1);

        vm.prank(alice);
        (uint256 got,,) = vault.deposit(100e18, 100e18, shares);
        assertEq(got, shares);
    }

    /// @notice Without a minimum, a deposit made right after a price push loses value once the price returns.
    ///         The two-argument deposit keeps that behaviour; it is what the minimum protects against.
    function test_deposit_withoutMinimum_pricePushCostsDepositor() public {
        _deposit(alice, 100e18, 100e18);
        _swap(false, 1e30, 299);

        vm.prank(bob);
        (uint256 shares, uint256 paid0, uint256 paid1) = vault.deposit(100e18, 100e18);
        _swap(true, 1e30, 0);
        vm.prank(bob);
        (uint256 out0, uint256 out1) = vault.withdraw(shares);

        // Valued at the 1:1 price the pool returned to.
        assertLt(out0 + out1, (paid0 + paid1) * 9950 / 10_000, "lost under 0.5%");
    }

    // ---------------------------------------------------------------- rebalance cooldown vs out-of-range limit

    function _paramsWith(uint32 interval, uint32 maxOor) internal view returns (PactFactory.CreateParams memory p) {
        p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        p.minRebalanceInterval = interval;
        p.maxOutOfRangeDuration = maxOor;
    }

    /// @notice A cooldown as long as the out-of-range limit, or longer, would let an Autonomous curator be slashed
    ///         while every rebalance reverts with RebalanceTooSoon. Such a mandate is rejected.
    function test_createVault_cooldownNotShorterThanLimit_reverts() public {
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(_paramsWith(MAX_OOR, MAX_OOR));

        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(_paramsWith(2 * MAX_OOR, MAX_OOR));
    }

    function test_createVault_zeroOutOfRangeLimit_reverts() public {
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(_paramsWith(0, 0));
    }

    function test_createVault_priceDeviationAbove100Percent_reverts() public {
        PactFactory.CreateParams memory p = _paramsWith(INTERVAL, MAX_OOR);
        p.maxPriceDeviationBps = 10_001;
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);

        p.maxPriceDeviationBps = 10_000;
        factory.createVault(p);
    }

    /// @notice At the tightest accepted cooldown (one second under the limit), a curator who rebalanced and saw the
    ///         price leave the new range in the same second can still rebalance before becoming slashable.
    function test_tightestCooldown_curatorCanStillAct() public {
        (address va, address ma) = factory.createVault(_paramsWith(MAX_OOR - 1, MAX_OOR));
        PactVault v = PactVault(va);
        PactManager m = PactManager(ma);
        vm.startPrank(curator2);
        MockERC20(Currency.unwrap(currency0)).approve(ma, type(uint256).max);
        m.postBond(MIN_BOND);
        vm.stopPrank();
        vm.startPrank(alice);
        MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
        v.deposit(100e18, 100e18);
        vm.stopPrank();

        vm.warp(10_000);
        vm.prank(curator2);
        m.rebalance(-240, 240);
        _swap(true, 1e30, -600);
        assertEq(hook.outOfRangeSince(va), 10_000);
        vm.roll(vm.getBlockNumber() + 1);

        vm.warp(10_000 + MAX_OOR - 2);
        vm.prank(curator2);
        vm.expectRevert(PactVault.RebalanceTooSoon.selector);
        m.rebalance(-1200, -120);

        vm.warp(10_000 + MAX_OOR - 1);
        assertFalse(m.isSlashable(curator2));
        vm.prank(curator2);
        m.rebalance(-1200, -120);

        vm.warp(10_000 + MAX_OOR + 1);
        vm.prank(reporter);
        vm.expectRevert(PactManager.NotNegligent.selector);
        m.slash(curator2);
    }
}
