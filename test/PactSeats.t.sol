// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";

/// @notice Harberger seat market: self-assessed seat price, daily tax to LPs, buyouts, foreclosure, free seats after a
///         slash; plus the vault's on-chain fee record.
contract SeatsTest is PactBase {
    PactVault sv;
    PactManager sm;
    uint16 constant TAX = 100; // 1% of the seat price per day
    uint256 constant BOND = 50e18;

    function setUp() public override {
        super.setUp();
        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = TAX;
        (sv, sm) = _createVault(key, cfg, _one(curator));
        _postBond(sm, curator, BOND);
        vm.prank(alice);
        sv.deposit(100e18, 100e18);
    }

    function _buy(address who, uint256 maxPrice, uint256 newPrice, uint256 bond) internal {
        vm.prank(who);
        sm.buySeat(maxPrice, newPrice, bond);
    }

    // ---------------------------------------------------------------- basics

    function test_initialSeat() public view {
        assertEq(sm.seatHolder(), curator);
        assertEq(sm.seatPrice(), MIN_BOND * sm.INITIAL_SEAT_PRICE_MULTIPLE());
        assertEq(sm.currentSeatPrice(), sm.seatPrice());
    }

    function test_buySeat_paysHolder_swapsCurator() public {
        uint256 price = sm.currentSeatPrice();
        uint256 sellerBefore = _bal(currency0, curator);
        uint256 buyerBefore = _bal(currency0, curator2);

        _buy(curator2, price, 300e18, MIN_BOND);

        assertEq(sm.seatHolder(), curator2);
        assertEq(sm.seatPrice(), 300e18);
        assertEq(sm.seatSales(), 1);
        assertEq(_bal(currency0, curator) - sellerBefore, price, "seller receives the price");
        assertEq(buyerBefore - _bal(currency0, curator2), price + MIN_BOND, "buyer pays price + bond");
        assertFalse(sm.curatorInfo(curator).active);
        assertEq(sm.curatorInfo(curator).bond, BOND, "seller keeps their bond (behind the withdrawal delay)");
        assertTrue(sm.depositsOpen());

        // The new holder manages the vault; the old one can't.
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        vm.expectRevert(PactManager.NotCurator.selector);
        sm.rebalance(-240, 240);
        vm.prank(curator2);
        sm.rebalance(-240, 240);
        assertEq(registry.stats(curator2).rebalances, 1);
    }

    function test_buySeat_maxPriceProtectsBuyer() public {
        uint256 seen = sm.currentSeatPrice();
        vm.prank(curator);
        sm.setSeatPrice(seen * 2); // front-runs the buyer
        vm.prank(curator2);
        vm.expectRevert(PactManager.SeatPriceAboveMax.selector);
        sm.buySeat(seen, 1e18, MIN_BOND);
    }

    function test_buySeat_rules() public {
        vm.prank(bob); // not a registered curator
        vm.expectRevert(PactManager.CuratorNotRegistered.selector);
        sm.buySeat(type(uint256).max, 1e18, MIN_BOND);

        vm.prank(curator);
        vm.expectRevert(PactManager.AlreadySeatHolder.selector);
        sm.buySeat(type(uint256).max, 1e18, 0);

        vm.prank(curator2);
        vm.expectRevert(PactManager.InsufficientBond.selector);
        sm.buySeat(type(uint256).max, 1e18, MIN_BOND - 1);

        vm.prank(curator2);
        vm.expectRevert(PactManager.NotSeatHolder.selector);
        sm.setSeatPrice(1);

        vm.prank(curator2); // the base vault has no seat market
        vm.expectRevert(PactManager.NoSeatMarket.selector);
        pact.buySeat(type(uint256).max, 1e18, MIN_BOND);
    }

    function test_seatConfig_validation() public {
        PactManager.Config memory cfg = _config(PactManager.Mode.Approval, 0);
        cfg.seatTaxBpsPerDay = TAX;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator))); // seats are for single-curator vaults

        cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.seatTaxBpsPerDay = 1001;
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(_params(key, cfg, _one(curator)));
    }

    // ---------------------------------------------------------------- tax

    function test_tax_accruesDaily_toLPs() public {
        uint256 price = sm.seatPrice();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 owed = price * TAX / 10_000;
        assertEq(sm.seatTaxOwed(), owed);

        uint256 idleBefore = sv.idle0();
        sm.settleSeatTax(); // anyone can trigger it
        assertEq(sm.curatorInfo(curator).bond, BOND - owed);
        assertEq(sv.idle0() - idleBefore, owed, "tax becomes LP assets");
        assertEq(sm.totalTaxPaid(), owed);
        assertEq(sm.seatTaxOwed(), 0);
    }

    function test_tax_settledBeforeRepricing() public {
        uint256 price = sm.seatPrice();
        vm.warp(vm.getBlockTimestamp() + 2 days);
        vm.prank(curator);
        sm.setSeatPrice(1e18);
        assertEq(sm.totalTaxPaid(), 2 * price * TAX / 10_000, "old price taxed for the time it applied");
    }

    function test_foreclosure_whenBondRunsOut_seatBecomesFree() public {
        vm.prank(curator);
        sm.setSeatPrice(BOND * 10); // 10% of bond per day in tax: bond lasts 10 days
        vm.warp(vm.getBlockTimestamp() + 11 days);
        assertEq(sm.currentSeatPrice(), 0, "foreclosed");
        assertFalse(sm.depositsOpen(), "holder no longer meets the minimum bond");

        _buy(curator2, 0, 100e18, MIN_BOND);
        assertEq(sm.seatHolder(), curator2);
        assertEq(sm.curatorInfo(curator).bond, 0);
        assertEq(sm.totalTaxPaid(), BOND, "the whole bond went to LPs as tax");
    }

    // ---------------------------------------------------------------- slashing

    function test_slashedHolder_seatIsFree_andBuyerRestoresVault() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR + 1);
        sm.slash(curator);
        assertEq(sm.currentSeatPrice(), 0);
        assertFalse(sm.depositsOpen());

        _buy(curator2, 0, 200e18, MIN_BOND);
        assertTrue(sm.depositsOpen(), "a fresh bonded holder reopens deposits");
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator2);
        sm.rebalance(-900, -300);
        assertEq(hook.outOfRangeSince(address(sv)), 0);
    }

    function test_sellerStaysLiableForTheirTenure() public {
        vm.warp(10_000);
        _pushOutOfRangeDown(); // episode starts while `curator` holds the seat
        vm.warp(10_000 + MAX_OOR + 10);
        _buy(curator2, type(uint256).max, 100e18, MIN_BOND); // sells after neglecting the vault
        assertTrue(sm.isSlashable(curator), "can't escape a slash by selling the seat");
        assertFalse(sm.isSlashable(curator2), "the buyer just arrived");
    }

    // ---------------------------------------------------------------- fee record

    function test_feeRecord_tracksEveryFee() public {
        assertEq(sv.feesEarned0() + sv.feesEarned1(), 0);
        for (uint256 i; i < 3; ++i) {
            _swap(true, 10e18, -280);
            _swap(false, 10e18, 280);
        }
        sv.collectFees(); // anyone can bring the record up to date
        uint256 f0 = sv.feesEarned0();
        uint256 f1 = sv.feesEarned1();
        assertGt(f0, 0);
        assertGt(f1, 0);

        // Rebalancing collects fees separately from principal.
        _swap(true, 10e18, -280);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        sm.rebalance(-480, 120);
        assertGt(sv.feesEarned0(), f0, "fees from the old range recorded at rebalance");
        assertEq(sv.feesEarned1(), f1);
    }
}
