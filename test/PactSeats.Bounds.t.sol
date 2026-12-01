// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @notice Seat market bounds: a seat price can't be set so high that the tax formula stops working, and a new seat
///         is not free while its named curator is still posting their first bond.
contract SeatBoundsTest is PactBase {
    PactVault sv;
    PactManager sm;
    uint16 constant TAX = 100; // 1% of the seat price per day
    uint256 constant BOND = 50e18;
    uint256 constant MAX_PRICE = type(uint128).max;
    uint256 constant GRACE = 1 days;

    function setUp() public override {
        super.setUp();
        (sv, sm) = _newSeat(curator, TAX);
        _postBond(sm, curator, BOND);
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
    }

    function _newSeat(address who, uint16 tax) internal returns (PactVault v, PactManager m) {
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = tax;
        (v, m) = _createVault(key, cfg, _one(who));
    }

    function _buy(PactManager m, address who, uint256 maxPrice, uint256 newPrice, uint256 bond) internal {
        vm.prank(who);
        m.buySeat(maxPrice, newPrice, bond);
    }

    /// @dev The holder tries to price the seat at the largest possible value, whether or not that is accepted.
    function _tryHugePrice(address holder) internal {
        vm.prank(holder);
        try sm.setSeatPrice(type(uint256).max) {} catch {}
    }

    // ---------------------------------------------------------------- price bound

    function test_seatPrice_aboveMax_rejected() public {
        vm.prank(curator);
        vm.expectRevert(PactManager.SeatPriceAboveMax.selector);
        sm.setSeatPrice(type(uint256).max);

        vm.prank(curator);
        vm.expectRevert(PactManager.SeatPriceAboveMax.selector);
        sm.setSeatPrice(MAX_PRICE + 1);

        // maxPrice is unlimited, so the revert comes from the buyer's new price.
        vm.prank(curator2);
        vm.expectRevert(PactManager.SeatPriceAboveMax.selector);
        sm.buySeat(type(uint256).max, MAX_PRICE + 1, MIN_BOND);
    }

    function test_hugePriceAttempt_taxAndRepricingStillWork() public {
        _tryHugePrice(curator);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        sm.seatTaxOwed();
        sm.currentSeatPrice();
        sm.settleSeatTax();
        _postBond(sm, curator, 1e18);
        vm.prank(curator);
        sm.setSeatPrice(1e18);
        assertEq(sm.seatPrice(), 1e18);
    }

    function test_hugePriceAttempt_holderStillSlashable() public {
        _tryHugePrice(curator);
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        sm.slash(curator);
        assertTrue(sm.curatorInfo(curator).suspended);
    }

    function test_hugePriceAttempt_seatStillBuyable() public {
        _tryHugePrice(curator);
        _buy(sm, curator2, type(uint256).max, 100e18, MIN_BOND);
        assertEq(sm.seatHolder(), curator2);
    }

    function test_hugePriceAttempt_depositsStillOpen() public {
        _tryHugePrice(curator);
        assertTrue(sm.depositsOpen());
        vm.prank(bob);
        sv.deposit(1e18, 1e18);
    }

    function test_hugePriceAttempt_sellerBondStillWithdrawable() public {
        _buy(sm, curator2, type(uint256).max, 100e18, MIN_BOND);
        vm.prank(curator);
        sm.requestBondWithdrawal(BOND);
        _tryHugePrice(curator2);
        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 before = _bal(currency0, curator);
        vm.prank(curator);
        sm.executeBondWithdrawal();
        assertEq(_bal(currency0, curator) - before, BOND);
    }

    function test_hugePriceViaBuySeat_rejected() public {
        vm.prank(curator2);
        try sm.buySeat(type(uint256).max, type(uint256).max, MIN_BOND) {} catch {}
        vm.warp(vm.getBlockTimestamp() + 1 days);
        sm.settleSeatTax();
        assertTrue(sm.depositsOpen());
    }

    function test_seatPrice_atMax_accepted_andForecloses() public {
        assertEq(sm.MAX_SEAT_PRICE(), MAX_PRICE);
        vm.prank(curator);
        sm.setSeatPrice(MAX_PRICE);
        assertEq(sm.currentSeatPrice(), MAX_PRICE);

        // One second of tax at this price is more than the whole bond: the seat is foreclosed.
        vm.warp(vm.getBlockTimestamp() + 1);
        assertEq(sm.seatTaxOwed(), BOND);
        assertEq(sm.currentSeatPrice(), 0);
        sm.settleSeatTax();
        assertEq(sm.curatorInfo(curator).bond, 0);
        assertEq(sm.seatPrice(), 0);
        assertEq(sm.totalTaxPaid(), BOND, "the whole bond went to LPs as tax");

        _buy(sm, curator2, 0, 100e18, MIN_BOND);
        assertEq(sm.seatHolder(), curator2);
    }

    function test_buySeat_atMaxPrice_accepted() public {
        _buy(sm, curator2, type(uint256).max, MAX_PRICE, MIN_BOND);
        assertEq(sm.seatHolder(), curator2);
        assertEq(sm.seatPrice(), MAX_PRICE);
    }

    function test_maxPrice_maxTaxRate_farFuture_noOverflow() public {
        (PactVault v, PactManager m) = _newSeat(curator3, uint16(sm.MAX_SEAT_TAX_BPS_PER_DAY()));
        _postBond(m, curator3, BOND);
        vm.prank(alice);
        v.deposit(1e18, 1e18);
        vm.prank(curator3);
        m.setSeatPrice(MAX_PRICE);

        vm.warp(type(uint64).max);
        assertEq(m.seatTaxOwed(), BOND);
        m.settleSeatTax();
        assertEq(m.curatorInfo(curator3).bond, 0);
        assertEq(m.currentSeatPrice(), 0);
    }

    // ---------------------------------------------------------------- new seat before the first bond

    function test_newSeat_unbondedCurator_seatNotFree() public {
        (, PactManager m) = _newSeat(curator3, TAX);
        uint256 price = m.seatPrice();
        assertEq(m.currentSeatPrice(), price, "the named curator's price stands before they bond");

        vm.prank(curator2);
        vm.expectRevert(PactManager.SeatPriceAboveMax.selector);
        m.buySeat(0, 1e18, MIN_BOND);
        assertEq(m.seatHolder(), curator3);
    }

    function test_newSeat_buyerPaysUnbondedCurator() public {
        (, PactManager m) = _newSeat(curator3, TAX);
        uint256 price = m.seatPrice();
        uint256 sellerBefore = _bal(currency0, curator3);

        _buy(m, curator2, price, 100e18, MIN_BOND);
        assertEq(m.seatHolder(), curator2);
        assertEq(_bal(currency0, curator3) - sellerBefore, price, "the named curator is paid their price");
    }

    function test_newSeat_curatorBondsInGrace_keepsSeat() public {
        (PactVault v, PactManager m) = _newSeat(curator3, TAX);
        uint256 price = m.seatPrice();
        vm.warp(vm.getBlockTimestamp() + GRACE - 1);
        _postBond(m, curator3, BOND);
        assertEq(m.totalTaxPaid(), 0, "no tax for the time before the first bond");
        assertEq(m.seatTaxOwed(), 0);
        vm.prank(alice);
        v.deposit(1e18, 1e18);

        vm.warp(vm.getBlockTimestamp() + 1 days);
        assertEq(m.currentSeatPrice(), price, "a bonded holder keeps their price after the grace period");
        assertEq(m.seatTaxOwed(), price * TAX / 10_000);
    }

    function test_newSeat_neverBonded_freeAfterGrace() public {
        assertEq(sm.SEAT_BOND_GRACE(), GRACE);
        uint256 start = vm.getBlockTimestamp();
        (, PactManager m) = _newSeat(curator3, TAX);
        uint256 price = m.seatPrice();

        vm.warp(start + GRACE - 1);
        assertEq(m.currentSeatPrice(), price);
        vm.warp(start + GRACE);
        assertEq(m.currentSeatPrice(), 0, "an unbonded holder is foreclosed once the grace period ends");

        _buy(m, curator2, 0, 100e18, MIN_BOND);
        assertEq(m.seatHolder(), curator2);
        assertFalse(m.curatorInfo(curator3).active);
    }

    function test_foreclosedHolder_repricing_staysFree() public {
        vm.prank(curator);
        sm.setSeatPrice(BOND * 10); // 10% of bond per day in tax: bond lasts 10 days
        vm.warp(vm.getBlockTimestamp() + 11 days);
        sm.settleSeatTax();
        assertEq(sm.curatorInfo(curator).bond, 0);

        vm.prank(curator);
        sm.setSeatPrice(1000e18);
        assertEq(sm.currentSeatPrice(), 0, "repricing does not lift a foreclosure");
        _buy(sm, curator2, 0, 100e18, MIN_BOND);
        assertEq(sm.seatHolder(), curator2);
    }

    function test_boughtSeat_bondEmptiedInFirstDay_isFree() public {
        _buy(sm, curator2, type(uint256).max, MAX_PRICE, MIN_BOND);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(curator2);
        sm.setSeatPrice(MAX_PRICE); // settles first: the tax takes the whole bond
        assertEq(sm.curatorInfo(curator2).bond, 0);
        assertEq(sm.currentSeatPrice(), 0, "only a holder who never bonded keeps their price");

        _buy(sm, curator3, 0, 100e18, MIN_BOND);
        assertEq(sm.seatHolder(), curator3);
    }

    function test_namedHolder_bondEmptiedInFirstDay_isFree() public {
        vm.prank(curator);
        sm.setSeatPrice(MAX_PRICE);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(curator);
        sm.setSeatPrice(MAX_PRICE);
        assertEq(sm.curatorInfo(curator).bond, 0);
        assertEq(sm.currentSeatPrice(), 0);
    }

    function test_holderWithdrawsWholeBond_seatIsFree() public {
        (, PactManager m) = _newSeat(curator3, TAX); // no LPs, so the whole bond can leave
        _postBond(m, curator3, BOND);
        vm.startPrank(curator3);
        m.setSeatPrice(1e18); // low enough that the tax never forecloses the seat here
        m.requestBondWithdrawal(BOND); // paid out capped at what is left after tax
        vm.warp(vm.getBlockTimestamp() + m.BOND_WITHDRAWAL_DELAY());
        m.executeBondWithdrawal();
        vm.stopPrank();
        assertEq(m.curatorInfo(curator3).bond, 0);
        assertEq(m.seatPrice(), 1e18, "emptied by the withdrawal, not by tax");

        assertEq(m.currentSeatPrice(), 0);
        _buy(m, curator2, 0, 100e18, MIN_BOND);
        assertEq(m.seatHolder(), curator2);
    }
}
