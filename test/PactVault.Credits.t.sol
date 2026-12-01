// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice Slashed bonds and seat tax belong to the LPs who were in the vault while they were earned. A depositor
///         can't buy in just before a credit lands and leave with part of it, and no seat tax is paid into a vault
///         that has no LPs to receive it.
contract CreditsTest is PactBase {
    uint256 constant BOND = 100e18;
    uint256 constant SEAT_BOND = 50e18;
    uint16 constant TAX = 100; // 1% of the seat price per day
    uint256 constant BIG = 10_000e18; // the late depositor brings about 50x Alice's capital
    uint256 constant DUST = 10;

    uint256 aliceShares;

    function setUp() public override {
        super.setUp();
        _postBond(BOND);
        aliceShares = _deposit(alice, 100e18, 100e18);
    }

    /// @dev A seat-market vault in the same pool, its holder (`curator`) bonded with SEAT_BOND, and no LPs yet.
    function _seatVault() internal returns (PactVault sv, PactManager sm) {
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = TAX;
        (sv, sm) = _createVault(key, cfg, _one(curator));
        _postBond(sm, curator, SEAT_BOND);
    }

    function _makeNegligent() internal {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
    }

    function _gain(uint256 out, uint256 paid) internal pure returns (uint256) {
        return out > paid ? out - paid : 0;
    }

    /// @dev Bob deposits BIG, then slashes `target` (or settles the seat tax when `target` is address(0)), then
    ///      withdraws everything, all at one timestamp. Returns what he got back above what he paid, not counting
    ///      the reporter bounty. A refused deposit takes nothing, and the only accepted refusal is DepositsClosed.
    function _jit(PactVault v, PactManager m, address target) internal returns (uint256 taken) {
        vm.prank(bob);
        try v.deposit(BIG, BIG) returns (uint256 shares, uint256 paid0, uint256 paid1) {
            vm.startPrank(bob);
            if (target == address(0)) m.settleSeatTax();
            else m.slash(target);
            (uint256 out0, uint256 out1) = v.withdraw(shares);
            vm.stopPrank();
            taken = _gain(out0, paid0) + _gain(out1, paid1);
        } catch (bytes memory reason) {
            assertEq(bytes4(reason), PactVault.DepositsClosed.selector, "unexpected deposit revert");
        }
    }

    /// @dev Token0 value of `shares` in `v`, idle balances included.
    function _value0(PactVault v, uint256 shares) internal view returns (uint256) {
        (uint256 t0,) = v.totalAmounts();
        return t0 * shares / v.totalSupply();
    }

    // ---------------------------------------------------------------- slashed bonds

    function test_slash_lateDepositorTakesNoCredit() public {
        _makeNegligent();
        assertTrue(pact.isSlashable(curator));
        uint256 credit = BOND * SLASH_BPS / 10_000 * (10_000 - BOUNTY_BPS) / 10_000; // 45e18
        vault.collectFees();
        uint256 aliceBefore = _value0(vault, aliceShares);

        uint256 taken = _jit(vault, pact, curator);
        if (!_suspended()) pact.slash(curator);

        assertLe(taken, DUST, "late depositor's cut of the slashed bond");
        assertApproxEqAbs(
            _value0(vault, aliceShares) - aliceBefore,
            credit * aliceShares / (aliceShares + vault.MIN_SHARES()),
            1e6,
            "the LP present during the neglect gets the credit"
        );
    }

    /// @notice A seat holder who sells mid-episode stays slashable after leaving the curator set. Their slash is a
    ///         credit too, so it also keeps deposits closed until someone reports it.
    function test_slash_soldSeat_lateDepositorTakesNoCredit() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 10);
        vm.prank(curator2);
        sm.buySeat(type(uint256).max, 100e18, MIN_BOND);
        assertTrue(sm.isSlashable(curator), "the seller is still liable");

        uint256 taken = _jit(sv, sm, curator);
        assertLe(taken, DUST, "late depositor's cut of the seller's slashed bond");

        if (!sm.curatorInfo(curator).suspended) sm.slash(curator);
        assertTrue(sm.depositsOpen(), "reopen once the seller is slashed: the new holder is bonded");
    }

    /// @notice A later holder who sells without liability does not replace the liable seller in keeping deposits
    ///         closed.
    function test_depositsOpen_liableSellerStillBlocksAfterALaterSale() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 10);
        vm.prank(curator2);
        sm.buySeat(type(uint256).max, 100e18, MIN_BOND); // curator sells while liable
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.prank(curator3);
        sm.buySeat(type(uint256).max, 100e18, MIN_BOND); // curator2 sells an hour later, not liable

        assertFalse(sm.isSlashable(curator2));
        assertTrue(sm.isSlashable(curator));
        assertFalse(sm.depositsOpen(), "the first seller's slash is still to come");

        sm.slash(curator);
        assertTrue(sm.depositsOpen());
    }

    function test_depositsOpen_closeTheSecondACuratorIsSlashable() public {
        vm.warp(10_000);
        _pushOutOfRangeDown();
        vm.warp(10_000 + MAX_OOR); // last second of the window
        assertFalse(pact.isSlashable(curator));
        assertTrue(pact.depositsOpen());
        _deposit(bob, 1e18, 1e18);

        vm.warp(10_000 + MAX_OOR + 1);
        assertTrue(pact.isSlashable(curator));
        assertFalse(pact.depositsOpen());
        vm.prank(bob);
        vm.expectRevert(PactVault.DepositsClosed.selector);
        vault.deposit(1e18, 1e18);
    }

    function test_depositsOpen_reopenWhenTheCuratorActs() public {
        _makeNegligent();
        assertFalse(pact.depositsOpen());

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        pact.rebalance(-900, -300);
        assertFalse(pact.isSlashable(curator));
        assertTrue(pact.depositsOpen());
        _deposit(bob, 1e18, 1e18);
    }

    function test_depositsOpen_slashedFormerCuratorDoesNotBlock() public {
        _makeNegligent();
        pact.slash(curator); // suspended: not slashable again
        pact.removeSuspendedCurator(curator);
        uint256 ch = pact.scheduleCuratorChange(curator2, true);
        vm.warp(vm.getBlockTimestamp() + CHANGE_DELAY);
        pact.executeCuratorChange(ch);
        _postBond(pact, curator2, MIN_BOND);
        assertTrue(pact.depositsOpen());
        _deposit(bob, 1e18, 1e18);
    }

    // ---------------------------------------------------------------- seat tax

    function test_seatTax_lateDepositorTakesNoAccruedTax() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.prank(alice);
        (uint256 aShares,,) = sv.deposit(100e18, 100e18);
        vm.warp(vm.getBlockTimestamp() + 20 days);
        uint256 owed = sm.seatTaxOwed();
        assertEq(owed, 40e18);
        assertTrue(sm.depositsOpen(), "bond net of tax is exactly the minimum");
        uint256 aliceBefore = _value0(sv, aShares);

        uint256 taken = _jit(sv, sm, address(0));

        assertLe(taken, DUST, "late depositor's cut of the accrued tax");
        assertApproxEqAbs(
            _value0(sv, aShares) - aliceBefore,
            owed * aShares / (aShares + sv.MIN_SHARES()),
            1e6,
            "the LP present while it accrued gets the tax"
        );
    }

    function test_seatTax_depositSettlesFirst() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 owed = sm.seatTaxOwed();
        uint256 idleBefore = sv.idle0();

        vm.prank(bob);
        (, uint256 paid0,) = sv.deposit(10e18, 10e18);

        assertEq(sm.totalTaxPaid(), owed);
        assertEq(sm.seatTaxOwed(), 0);
        assertEq(sm.curatorInfo(curator).bond, SEAT_BOND - owed);
        assertGt(sv.idle0(), idleBefore + owed, "tax credited, then bob paid his pro-rata share of it");
        assertLe(paid0, 10e18);
    }

    // ---------------------------------------------------------------- seat tax without LPs

    function test_seatTax_emptyVault_firstDepositorGetsNoWindfall() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.warp(vm.getBlockTimestamp() + 10 days); // nobody has deposited yet
        sm.settleSeatTax();

        vm.prank(bob);
        (uint256 shares, uint256 paid0, uint256 paid1) = sv.deposit(100e18, 100e18);
        vm.prank(bob);
        (uint256 out0, uint256 out1) = sv.withdraw(shares);

        assertLe(_gain(out0, paid0) + _gain(out1, paid1), DUST, "first depositor's windfall");
        assertEq(sm.curatorInfo(curator).bond, SEAT_BOND, "no tax while nobody is there to receive it");
    }

    function test_seatTax_afterLastLPLeaves_nothingStrandedWithDeadShares() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.prank(alice);
        (uint256 aShares,,) = sv.deposit(100e18, 100e18);
        vm.prank(alice);
        sv.withdraw(aShares);
        assertFalse(sv.hasLPs());
        uint256 idleBefore = sv.idle0();

        vm.warp(vm.getBlockTimestamp() + 10 days);
        sm.settleSeatTax();

        assertEq(sv.idle0(), idleBefore, "nothing credited to the dead shares");
        assertEq(sm.curatorInfo(curator).bond, SEAT_BOND);
    }

    function test_seatTax_startsWithTheFirstLP() public {
        (PactVault sv, PactManager sm) = _seatVault();
        vm.warp(vm.getBlockTimestamp() + 10 days);
        assertEq(sm.seatTaxOwed(), 0);
        assertTrue(sm.depositsOpen());

        vm.prank(bob);
        (uint256 shares, uint256 paid0,) = sv.deposit(100e18, 100e18);
        assertEq(sm.taxPaidUntil(), vm.getBlockTimestamp(), "the empty period is never charged");

        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 dayTax = sm.seatPrice() * TAX / 10_000;
        assertEq(sm.seatTaxOwed(), dayTax);
        sm.settleSeatTax();
        assertEq(sm.curatorInfo(curator).bond, SEAT_BOND - dayTax);

        vm.prank(bob);
        (uint256 out0,) = sv.withdraw(shares);
        assertGt(out0, paid0 + dayTax * 99 / 100, "the LP who was there gets the tax");
    }
}
