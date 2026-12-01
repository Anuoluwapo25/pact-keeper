// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PactBase} from "./utils/PactBase.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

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
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
    }

    // ---------------------------------------------------------------- bond

    function test_postBond_onlyCurator() public {
        vm.prank(alice);
        vm.expectRevert(PactManager.NotCurator.selector);
        pact.postBond(1e18);
    }

    function test_bondWithdrawal_delay() public {
        vm.startPrank(curator);
        pact.requestBondWithdrawal(50e18);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        pact.executeBondWithdrawal();

        vm.warp(vm.getBlockTimestamp() + 7 days - 1);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        pact.executeBondWithdrawal();

        vm.warp(vm.getBlockTimestamp() + 1);
        uint256 before = _bal(currency0, curator);
        pact.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(_bal(currency0, curator) - before, 50e18);
        assertEq(_bond(), BOND - 50e18);
    }

    function test_bondWithdrawal_cannotGoBelowMinBond_whileLPsIn() public {
        vm.startPrank(curator);
        pact.requestBondWithdrawal(BOND - MIN_BOND + 1);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.expectRevert(PactManager.BondBelowMinimum.selector);
        pact.executeBondWithdrawal();
        vm.stopPrank();

        // Once LPs have left (only dead shares remain), the full bond can be withdrawn.
        vm.prank(alice);
        vault.withdraw(aliceShares);
        vm.startPrank(curator);
        pact.requestBondWithdrawal(BOND);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        pact.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(_bond(), 0);
    }

    function test_bondWithdrawal_requestAboveBond_andNoRequest_revert() public {
        vm.startPrank(curator);
        vm.expectRevert(PactManager.InsufficientBond.selector);
        pact.requestBondWithdrawal(BOND + 1);
        vm.expectRevert(PactManager.NoPendingWithdrawal.selector);
        pact.executeBondWithdrawal();
        vm.stopPrank();
    }

    function test_pendingWithdrawal_cannotEscapeSlash() public {
        vm.prank(curator);
        pact.requestBondWithdrawal(BOND - MIN_BOND);
        _makeNegligent(); // takes MAX_OOR (1 day) < 7 days delay
        vm.prank(reporter);
        pact.slash(curator);
        assertEq(_bond(), BOND / 2);
    }

    function test_slash_vaultWithoutLPs_takesOnlyTheBounty() public {
        (PactVault v, PactManager m) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        _postBond(m, curator2, BOND);
        _makeNegligent();
        uint256 repBefore = _bal(currency0, reporter);

        vm.prank(reporter);
        m.slash(curator2);

        uint256 bounty = BOND * SLASH_BPS / 10_000 * BOUNTY_BPS / 10_000;
        assertEq(_bal(currency0, reporter) - repBefore, bounty);
        assertEq(m.curatorInfo(curator2).bond, BOND - bounty);
        assertEq(v.idle0(), 0, "nothing is credited to a vault with nobody in it");
        assertTrue(m.curatorInfo(curator2).suspended);
    }

    function test_maturedWithdrawal_cannotExecuteWhileSlashable() public {
        vm.prank(curator);
        pact.requestBondWithdrawal(BOND - MIN_BOND);
        vm.warp(vm.getBlockTimestamp() + 30 days); // matured, left pending
        _makeNegligent();

        vm.prank(curator);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        pact.executeBondWithdrawal();

        vm.prank(reporter);
        pact.slash(curator);
        assertEq(_bond(), BOND / 2, "slashed on the whole bond");
        vm.prank(curator);
        pact.executeBondWithdrawal(); // what is left can leave once the slash has landed
        assertEq(_bond(), 0);
    }

    // ---------------------------------------------------------------- slash

    function test_slash_effects() public {
        _makeNegligent();
        uint256 idleBefore = vault.idle0();
        uint256 repBefore = _bal(currency0, reporter);

        vm.prank(reporter);
        pact.slash(curator);

        uint256 slash = BOND * SLASH_BPS / 10_000; // 50e18
        uint256 bounty = slash * BOUNTY_BPS / 10_000; // 5e18
        assertEq(_bal(currency0, reporter) - repBefore, bounty);
        assertEq(vault.idle0() - idleBefore, slash - bounty);
        assertEq(_bond(), BOND - slash);
        assertTrue(_suspended());
        assertGt(_oor(), 0, "clock keeps running: other curators may still be slashable");
    }

    function test_afterSlash_curatorBlocked_LPsWithdrawWithBonus() public {
        _makeNegligent();
        (uint256 v0Before,) = vault.totalAmounts();
        vm.prank(reporter);
        pact.slash(curator);
        (uint256 v0After,) = vault.totalAmounts();
        uint256 toVault = BOND * SLASH_BPS / 10_000 * (10_000 - BOUNTY_BPS) / 10_000; // 45e18
        assertEq(v0After - v0Before, toVault, "share value up by slash - bounty");

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        vm.expectRevert(PactManager.CuratorIsSuspended.selector);
        pact.rebalance(-900, -300);

        vm.prank(bob);
        vm.expectRevert(PactVault.DepositsClosed.selector);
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
        pact.slash(curator);

        // Same episode: still out of range, another swap restarts the clock, time passes...
        _swap(true, 1e18, -660);
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        vm.prank(reporter);
        vm.expectRevert(PactManager.NotNegligent.selector);
        pact.slash(curator);
    }

    function test_withdraw_worksWhenBondIsZero() public {
        // Separate pool + vault whose mandate slashes 100% of the bond.
        PoolKey memory k2 = PoolKey(currency0, currency1, 500, SPACING, IHooks(address(hook)));
        manager.initialize(k2, SQRT_PRICE_1_1);
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.slashBps = 10_000;
        (PactVault v2, PactManager m2) = _createVault(k2, cfg, _one(curator));

        _postBond(m2, curator, MIN_BOND);
        vm.prank(alice);
        (uint256 shares,,) = v2.deposit(100e18, 100e18);

        key = k2;
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        m2.slash(curator);
        assertEq(m2.curatorInfo(curator).bond, 0);
        assertTrue(m2.curatorInfo(curator).suspended);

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
        pact.rebalance(-240, 240);
        pact.postBond(1e18);
        pact.requestBondWithdrawal(1e18);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        pact.executeBondWithdrawal();
        vm.stopPrank();

        (uint256 n0, uint256 n1) = vault.totalAmounts();
        assertGe(n0 + n1 + 10, t0 + t1, "LP assets unchanged");
        assertEq(_bal(currency0, curator), c0, "curator only got its own bond back");
        assertEq(_bal(currency1, curator), c1);
    }
}
