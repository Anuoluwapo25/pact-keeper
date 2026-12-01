// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @notice Scheduled curator changes: they apply only to the curator state they were scheduled against, a removal
///         restarts a pending bond withdrawal's delay, and in a seat-market vault only the market changes the curator.
contract CuratorChangesTest is PactBase {
    PactVault av;
    PactManager am; // Approval, `curator`
    PactVault cv;
    PactManager cm; // Collaborative 2-of-3
    PactVault sv;
    PactManager sm; // Autonomous seat market, `curator` holds the seat
    uint16 constant TAX = 100; // 1% of the seat price per day
    uint256 constant BOND = 20e18;
    uint256 constant SEAT_BOND = 50e18;

    function setUp() public override {
        super.setUp();
        (av, am) = _createVault(key, _config(PactManager.Mode.Approval, 0), _one(curator));
        _postBond(am, curator, BOND);

        (cv, cm) = _createVault(key, _config(PactManager.Mode.Collaborative, 2), _three(curator, curator2, curator3));
        _postBond(cm, curator, BOND);
        _postBond(cm, curator2, BOND);
        _postBond(cm, curator3, BOND);

        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = TAX;
        (sv, sm) = _createVault(key, cfg, _one(curator));
        _postBond(sm, curator, SEAT_BOND);

        vm.startPrank(alice);
        av.deposit(100e18, 100e18);
        cv.deposit(100e18, 100e18);
        sv.deposit(100e18, 100e18);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------- stale changes

    /// @notice A second removal of a curator who already left does not move their removal time, so it can't make
    ///         them liable for an episode that started after they left.
    function test_staleRemoval_doesNotMoveRemovedAt() public {
        vm.warp(10_000);
        uint256 first = cm.scheduleCuratorChange(curator3, false);
        uint256 dup = cm.scheduleCuratorChange(curator3, false);
        vm.warp(10_000 + CHANGE_DELAY);
        cm.executeCuratorChange(first); // removed while in range
        uint64 removedAt = cm.curatorInfo(curator3).removedAt;

        _pushOutOfRangeDown(); // the episode starts after curator3 left
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(dup);

        assertEq(cm.curatorInfo(curator3).removedAt, removedAt);
        assertFalse(cm.isSlashable(curator3), "not liable for an episode after they left");
        vm.expectRevert(PactManager.NotNegligent.selector);
        cm.slash(curator3);
    }

    function test_staleRemoval_doesNotRecordLeavingTwice() public {
        _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator3)); // curator3's other vault
        assertEq(registry.stats(curator3).activeVaults, 2);

        uint256 first = cm.scheduleCuratorChange(curator3, false);
        uint256 dup = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(first);
        assertEq(registry.stats(curator3).activeVaults, 1);

        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(dup);
        assertEq(registry.stats(curator3).activeVaults, 1, "still active in the other vault");
    }

    /// @notice A removal still pending when the owner removes the curator after a slash no longer applies.
    function test_staleRemoval_afterSuspendedCuratorRemoved() public {
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        cm.slash(curator3);
        cm.removeSuspendedCurator(curator3);
        uint64 removedAt = cm.curatorInfo(curator3).removedAt;

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(ch);
        assertEq(cm.curatorInfo(curator3).removedAt, removedAt);
    }

    /// @notice A removal scheduled during a curator's earlier tenure does not end a later one.
    function test_staleRemoval_doesNotRemoveReaddedCurator() public {
        uint256 first = cm.scheduleCuratorChange(curator3, false);
        uint256 dup = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(first);
        uint256 readd = cm.scheduleCuratorChange(curator3, true);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(readd);

        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(dup);
        assertTrue(cm.curatorInfo(curator3).active);
    }

    /// @notice A curator re-added while the vault is in range starts a new tenure however long the last one was, so a
    ///         removal scheduled during the last one still does not apply.
    function test_staleRemoval_doesNotRemoveCuratorReaddedAfterLongTenure() public {
        vm.warp(100 days);
        uint256 first = cm.scheduleCuratorChange(curator3, false);
        uint256 dup = cm.scheduleCuratorChange(curator3, false);
        vm.warp(100 days + CHANGE_DELAY);
        cm.executeCuratorChange(first);
        uint256 readd = cm.scheduleCuratorChange(curator3, true);
        vm.warp(100 days + 2 * CHANGE_DELAY);
        cm.executeCuratorChange(readd);
        assertEq(cm.curatorInfo(curator3).activatedAt, vm.getBlockTimestamp());

        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(dup);
        assertTrue(cm.curatorInfo(curator3).active);
    }

    /// @notice An addition scheduled before the curator was later removed does not bring them back.
    function test_staleAdd_doesNotReaddRemovedCurator() public {
        uint256 first = am.scheduleCuratorChange(curator2, true);
        uint256 dup = am.scheduleCuratorChange(curator2, true);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(first);
        vm.expectRevert(PactManager.CuratorAlreadyActive.selector);
        am.executeCuratorChange(dup); // a duplicate can't apply while the curator is active

        uint256 removal = am.scheduleCuratorChange(curator2, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(removal);

        vm.expectRevert(PactManager.UnknownChange.selector);
        am.executeCuratorChange(dup);
        assertFalse(am.curatorInfo(curator2).active);
    }

    /// @notice A change scheduled in the same second a tenure starts or ends belongs to the new state.
    function test_changeScheduledAtTheSameTimeAsAJoinOrLeave_applies() public {
        uint256 add = am.scheduleCuratorChange(curator2, true);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(add);
        uint256 removal = am.scheduleCuratorChange(curator2, false);
        assertEq(am.curatorInfo(curator2).activatedAt, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(removal);
        uint256 readd = am.scheduleCuratorChange(curator2, true);
        assertEq(am.curatorInfo(curator2).removedAt, vm.getBlockTimestamp());

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        am.executeCuratorChange(readd);
        assertTrue(am.curatorInfo(curator2).active);
    }

    /// @notice A change whose curator is in the same state as when it was scheduled applies at any time after the
    ///         delay, until the owner cancels it.
    function test_lateChange_appliesWhileCuratorIsUnchanged() public {
        uint256 removal = cm.scheduleCuratorChange(curator3, false);
        uint256 add = am.scheduleCuratorChange(curator2, true);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        cm.executeCuratorChange(removal);
        am.executeCuratorChange(add);
        assertFalse(cm.curatorInfo(curator3).active);
        assertTrue(am.curatorInfo(curator2).active);
    }

    // ---------------------------------------------------------------- seat tax and curator changes

    /// @notice The seat holder can't leave through a scheduled change, so the tax accrued on their seat stays
    ///         collectible from their bond.
    function test_seatHolder_cannotLeaveThroughScheduledChange_taxStaysOwed() public {
        vm.expectRevert(PactManager.WrongMode.selector);
        sm.scheduleCuratorChange(curator, false);

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        uint256 owed = sm.seatPrice() * TAX * CHANGE_DELAY / (10_000 * 1 days);
        assertEq(sm.seatTaxOwed(), owed);
        sm.settleSeatTax();
        assertEq(sm.totalTaxPaid(), owed);
        assertEq(sm.curatorInfo(curator).bond, SEAT_BOND - owed);
    }

    /// @notice An empty seat is filled only through `buySeat`, which starts the new holder's tax at their own price
    ///         from the moment they join.
    function test_emptySeat_cannotBeFilledByScheduledAdd_buyerOwesNoPastTax() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        sm.slash(curator);
        sm.removeSuspendedCurator(curator);

        vm.expectRevert(PactManager.WrongMode.selector);
        sm.scheduleCuratorChange(curator, true);

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        vm.prank(curator2);
        sm.buySeat(0, 100e18, MIN_BOND);
        assertEq(sm.seatPrice(), 100e18);
        assertEq(sm.taxPaidUntil(), vm.getBlockTimestamp());
        assertEq(sm.seatTaxOwed(), 0);
    }

    /// @notice A slash settles the holder's tax before suspending them, and a suspended holder accrues none, so
    ///         removing them forgives nothing.
    function test_removeSuspendedHolder_forgivesNoTax() public {
        vm.warp(vm.getBlockTimestamp() + 3 days); // tax accrues, nobody settles
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        uint256 accrued = sm.seatTaxOwed();
        assertGt(accrued, 0);

        sm.slash(curator);
        assertEq(sm.totalTaxPaid(), accrued, "settled before the slash");

        vm.warp(vm.getBlockTimestamp() + 5 days);
        assertEq(sm.seatTaxOwed(), 0, "a suspended holder accrues no tax");
        sm.removeSuspendedCurator(curator);
        assertEq(sm.totalTaxPaid(), accrued);
    }

    // ---------------------------------------------------------------- bond withdrawal after removal

    /// @notice A withdrawal requested while active and matured since can't pay out in the same block as the removal:
    ///         the removal restarts the delay, so reporters still have it to slash for the curator's tenure.
    function test_removal_restartsPendingWithdrawalDelay() public {
        vm.warp(10_000);
        vm.prank(curator3);
        cm.requestBondWithdrawal(BOND);
        vm.warp(10_000 + 7 days);
        vm.prank(curator3);
        vm.expectRevert(PactManager.BondBelowMinimum.selector);
        cm.executeBondWithdrawal(); // matured, but the floor holds while curator3 is active

        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        _pushOutOfRangeDown(); // curator3 ignores the episode
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY); // longer than MAX_OOR
        assertTrue(cm.isSlashable(curator3));

        cm.executeCuratorChange(ch);
        vm.prank(curator3);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        cm.executeBondWithdrawal();

        assertTrue(cm.isSlashable(curator3), "liable for their tenure while the bond is held");
        vm.prank(reporter);
        cm.slash(curator3);
        assertEq(cm.curatorInfo(curator3).bond, BOND - BOND * SLASH_BPS / 10_000);
    }

    function test_removal_withdrawalOpensSevenDaysAfterRemoval() public {
        vm.prank(curator3);
        cm.requestBondWithdrawal(BOND);
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + 7 days); // the request has matured
        cm.executeCuratorChange(ch);
        uint256 removedAt = vm.getBlockTimestamp();
        assertEq(cm.curatorInfo(curator3).bondUnlockAt, removedAt + 7 days);

        vm.warp(removedAt + 7 days - 1);
        vm.prank(curator3);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        cm.executeBondWithdrawal();

        vm.warp(removedAt + 7 days);
        uint256 before = _bal(currency0, curator3);
        vm.prank(curator3);
        cm.executeBondWithdrawal();
        assertEq(_bal(currency0, curator3) - before, BOND);
    }

    function test_removal_withoutPendingWithdrawal_leavesUnlockUnset() public {
        uint256 ch = cm.scheduleCuratorChange(curator3, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        cm.executeCuratorChange(ch);
        assertEq(cm.curatorInfo(curator3).bondUnlockAt, 0);
    }

    function test_seatSale_restartsSellersPendingWithdrawalDelay() public {
        vm.prank(curator);
        sm.requestBondWithdrawal(SEAT_BOND);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        vm.prank(curator);
        sm.setSeatPrice(0);
        vm.prank(curator2);
        sm.buySeat(0, 100e18, MIN_BOND);

        vm.prank(curator);
        vm.expectRevert(PactManager.WithdrawalLocked.selector);
        sm.executeBondWithdrawal();
        assertEq(sm.curatorInfo(curator).bondUnlockAt, vm.getBlockTimestamp() + 7 days);
    }

    // ---------------------------------------------------------------- seat-market governance

    /// @notice The owner can't evict a buyer to hand the seat back to the seller for free: in a seat-market vault the
    ///         seat changes hands only through `buySeat`, at the holder's own price.
    function test_seatMarket_ownerCannotEvictBuyer() public {
        uint256 price = sm.currentSeatPrice();
        vm.prank(curator2);
        sm.buySeat(price, 300e18, MIN_BOND); // curator2 pays `price` to curator

        vm.expectRevert(PactManager.WrongMode.selector);
        sm.scheduleCuratorChange(curator2, false);

        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        assertEq(sm.seatHolder(), curator2);
        assertEq(sm.currentSeatPrice(), 300e18, "the seller must pay the buyer's price to take it back");
    }

    function test_seatMarket_ownerStillRemovesSuspendedHolder() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        sm.slash(curator);
        sm.removeSuspendedCurator(curator);
        assertEq(sm.seatHolder(), address(0));
        assertEq(sm.currentSeatPrice(), 0);
    }

    function test_noSeatMarket_ownerStillSchedulesChanges() public {
        uint256 ch = pact.scheduleCuratorChange(curator, false);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        pact.executeCuratorChange(ch);
        assertEq(pact.activeCuratorCount(), 0);
    }

    function test_staleRemoval_doesNotRemoveCuratorReaddedDuringEpisode() public {
        vm.warp(10_000);
        _pushOutOfRangeDown();
        vm.warp(10_000 + CHANGE_DELAY);
        uint256 first = cm.scheduleCuratorChange(curator3, false);
        uint256 dup = cm.scheduleCuratorChange(curator3, false);
        vm.warp(10_000 + 2 * CHANGE_DELAY);
        cm.executeCuratorChange(first);
        uint256 readd = cm.scheduleCuratorChange(curator3, true);
        vm.warp(10_000 + 3 * CHANGE_DELAY);
        cm.executeCuratorChange(readd);
        assertLe(cm.curatorInfo(curator3).activatedAt, 10_000 + CHANGE_DELAY, "the window resumed where it stopped");

        vm.expectRevert(PactManager.UnknownChange.selector);
        cm.executeCuratorChange(dup);
        assertTrue(cm.curatorInfo(curator3).active);
    }
}
