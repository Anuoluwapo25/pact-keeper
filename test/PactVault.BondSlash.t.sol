// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {Mandate} from "../src/interfaces/IPactVault.sol";

/// @notice Step 5: curator bond, withdrawal delay, minBond floor, slashing and suspension.
contract BondSlashTest is PactBase {
    uint256 constant BOND = 100e18;
    uint256 aliceShares;

    function setUp() public override {
        super.setUp();
        _postBond(BOND);
        aliceShares = _deposit(alice, 100e18, 100e18);
    }

    function _makeNegligent() internal {
        _pushOutOfRangeDown();
        vm.warp(block.timestamp + MAX_OOR + 1);
    }

    // ---------------------------------------------------------------- bond

    function test_postBond_onlyCurator() public {
        vm.prank(alice);
        vm.expectRevert(PactVault.NotCurator.selector);
        vault.postBond(1e18);
    }

    function test_bondWithdrawal_delay() public {
        vm.startPrank(curator);
        vault.requestBondWithdrawal(50e18);
        vm.expectRevert(PactVault.WithdrawalLocked.selector);
        vault.executeBondWithdrawal();

        vm.warp(block.timestamp + 7 days - 1);
        vm.expectRevert(PactVault.WithdrawalLocked.selector);
        vault.executeBondWithdrawal();

        vm.warp(block.timestamp + 1);
        uint256 before = _bal(currency0, curator);
        vault.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(_bal(currency0, curator) - before, 50e18);
        assertEq(vault.bond(), BOND - 50e18);
    }

    function test_bondWithdrawal_cannotGoBelowMinBond_whileLPsIn() public {
        vm.startPrank(curator);
        vault.requestBondWithdrawal(BOND - MIN_BOND + 1);
        vm.warp(block.timestamp + 7 days);
        vm.expectRevert(PactVault.BondBelowMinimum.selector);
        vault.executeBondWithdrawal();
        vm.stopPrank();

        // Once LPs have left (only dead shares remain), the full bond can be withdrawn.
        vm.prank(alice);
        vault.withdraw(aliceShares);
        vm.startPrank(curator);
        vault.requestBondWithdrawal(BOND);
        vm.warp(block.timestamp + 7 days);
        vault.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(vault.bond(), 0);
    }

    function test_bondWithdrawal_requestAboveBond_andNoRequest_revert() public {
        vm.startPrank(curator);
        vm.expectRevert(PactVault.InsufficientBond.selector);
        vault.requestBondWithdrawal(BOND + 1);
        vm.expectRevert(PactVault.NoPendingWithdrawal.selector);
        vault.executeBondWithdrawal();
        vm.stopPrank();
    }

    function test_pendingWithdrawal_cannotEscapeSlash() public {
        vm.prank(curator);
        vault.requestBondWithdrawal(BOND - MIN_BOND);
        _makeNegligent(); // takes MAX_OOR (1 day) < 7 days delay
        vm.prank(reporter);
        vault.slashForNegligence();
        assertEq(vault.bond(), BOND / 2);
    }

    // ---------------------------------------------------------------- slash

    function test_slash_effects() public {
        _makeNegligent();
        uint256 idleBefore = vault.idle0();
        uint256 repBefore = _bal(currency0, reporter);

        vm.prank(reporter);
        vault.slashForNegligence();

        uint256 slash = BOND * SLASH_BPS / 10_000; // 50e18
        uint256 bounty = slash * BOUNTY_BPS / 10_000; // 5e18
        assertEq(_bal(currency0, reporter) - repBefore, bounty);
        assertEq(vault.idle0() - idleBefore, slash - bounty);
        assertEq(vault.bond(), BOND - slash);
        assertTrue(vault.curatorSuspended());
        assertEq(hook.outOfRangeSince(poolId), 0);
    }

    function test_afterSlash_curatorBlocked_LPsWithdrawWithBonus() public {
        _makeNegligent();
        (uint256 v0Before,) = vault.totalAmounts();
        vm.prank(reporter);
        vault.slashForNegligence();
        (uint256 v0After,) = vault.totalAmounts();
        uint256 toVault = BOND * SLASH_BPS / 10_000 * (10_000 - BOUNTY_BPS) / 10_000; // 45e18
        assertEq(v0After - v0Before, toVault, "share value up by slash - bounty");

        vm.roll(block.number + 1);
        vm.prank(curator);
        vm.expectRevert(PactVault.CuratorIsSuspended.selector);
        vault.rebalance(-900, -300);

        vm.prank(bob);
        vm.expectRevert(PactVault.CuratorIsSuspended.selector);
        vault.deposit(1e18, 1e18);

        // Alice (the only real LP) gets her pro-rata share of the slashed bond.
        uint256 b0 = _bal(currency0, alice);
        vm.prank(alice);
        (uint256 out0,) = vault.withdraw(aliceShares);
        assertEq(_bal(currency0, alice) - b0, out0);
        uint256 expectedBonus = toVault * aliceShares / (aliceShares + vault.MIN_SHARES());
        assertGe(out0, expectedBonus);
        assertGt(out0, 100e18 + 40e18); // her ~100e18 deposit (now all token0) + ~45e18 bonus
    }

    function test_slash_cannotHappenTwice() public {
        _makeNegligent();
        vm.prank(reporter);
        vault.slashForNegligence();

        // Same episode: still out of range, another swap restarts the clock, time passes...
        _swap(true, 1e18, -660);
        vm.warp(block.timestamp + MAX_OOR + 1);
        vm.prank(reporter);
        vm.expectRevert(PactVault.CuratorIsSuspended.selector);
        vault.slashForNegligence();
    }

    function test_withdraw_worksWhenBondIsZero() public {
        // Separate pool + vault whose mandate slashes 100% of the bond.
        PoolKey memory k2 = PoolKey(currency0, currency1, 500, SPACING, IHooks(address(hook)));
        manager.initialize(k2, SQRT_PRICE_1_1);
        Mandate memory m = _mandate();
        m.poolKey = k2;
        m.slashBps = 10_000;
        PactVault v2 = new PactVault(manager, m, currency0, INIT_LOWER, INIT_UPPER, "x", "x");
        hook.registerVault(k2, address(v2));

        vm.startPrank(curator);
        _approveAll(address(v2));
        v2.postBond(MIN_BOND);
        vm.stopPrank();
        vm.startPrank(alice);
        _approveAll(address(v2));
        (uint256 shares,,) = v2.deposit(100e18, 100e18);
        vm.stopPrank();

        key = k2;
        _pushOutOfRangeDown();
        vm.warp(block.timestamp + MAX_OOR + 1);
        v2.slashForNegligence();
        assertEq(v2.bond(), 0);
        assertTrue(v2.curatorSuspended());

        vm.prank(alice);
        v2.withdraw(shares);
        assertEq(v2.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- invariant: no curator drain

    /// @notice Every curator-callable function either moves only the curator's own bond, or moves no tokens.
    function test_curatorCannotMoveLPFunds() public {
        (uint256 t0, uint256 t1) = vault.totalAmounts();
        uint256 c0 = _bal(currency0, curator);
        uint256 c1 = _bal(currency1, curator);

        vm.startPrank(curator);
        vault.rebalance(-240, 240);
        vault.postBond(1e18);
        vault.requestBondWithdrawal(1e18);
        vm.warp(block.timestamp + 7 days);
        vault.executeBondWithdrawal();
        vm.stopPrank();

        (uint256 n0, uint256 n1) = vault.totalAmounts();
        assertGe(n0 + n1 + 10, t0 + t1, "LP assets unchanged");
        assertEq(_bal(currency0, curator), c0, "curator only got its own bond back");
        assertEq(_bal(currency1, curator), c1);
    }

    function _approveAll(address spender) internal {
        _approve(currency0, spender);
        _approve(currency1, spender);
    }

    function _approve(Currency c, address spender) internal {
        MockERC20(Currency.unwrap(c)).approve(spender, type(uint256).max);
    }
}
