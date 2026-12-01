// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice Step 3: rebalance within the mandate; every mandate breach reverts.
contract RebalanceTest is PactBase {
    uint256 aliceShares;

    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
        aliceShares = _deposit(alice, 100e18, 100e18);
    }

    function _rebalance(int24 lo, int24 hi) internal {
        vm.prank(curator);
        pact.rebalance(lo, hi);
    }

    function test_rebalance_happyPath() public {
        _swap(true, 5e18, -200); // move price down a bit, still in range
        vm.roll(vm.getBlockNumber() + 1); // new block: no in-block deviation
        (uint256 v0, uint256 v1) = vault.totalAmounts();

        _rebalance(-480, 120);

        assertEq(vault.tickLower(), -480);
        assertEq(vault.tickUpper(), 120);
        assertGt(vault.positionLiquidity(), 0);
        assertEq(vault.lastRebalance(), vm.getBlockTimestamp());
        // No swap inside rebalance: value only moves. The increase is the 0.3% swap fee collected on removal
        // (totalAmounts excludes uncollected fees), up to rounding dust.
        (uint256 n0, uint256 n1) = vault.totalAmounts();
        assertApproxEqAbs(n0 + n1, v0 + v1 + 5e18 * 3000 / 1e6, 10);
        // LP can still withdraw everything afterwards.
        vm.prank(alice);
        vault.withdraw(aliceShares);
    }

    function test_rebalance_onlyCurator() public {
        vm.prank(alice);
        vm.expectRevert(PactManager.NotCurator.selector);
        pact.rebalance(-240, 240);
    }

    function test_vaultRebalance_onlyManager() public {
        vm.prank(curator); // even the curator can't bypass the manager
        vm.expectRevert(PactVault.NotManager.selector);
        vault.rebalance(-240, 240);
    }

    function test_rebalance_tooNarrow_reverts() public {
        vm.prank(curator);
        vm.expectRevert(PactVault.InvalidRange.selector);
        pact.rebalance(0, 60); // width 60 < 120 minimum
    }

    function test_rebalance_tooWide_reverts() public {
        vm.prank(curator);
        vm.expectRevert(PactVault.InvalidRange.selector);
        pact.rebalance(-1200, 1200); // width 2400 > 1200
    }

    function test_rebalance_misaligned_reverts() public {
        vm.prank(curator);
        vm.expectRevert(PactVault.InvalidRange.selector);
        pact.rebalance(-310, 290);
    }

    function test_rebalance_tooSoon_reverts() public {
        _rebalance(-240, 240);
        vm.prank(curator);
        vm.expectRevert(PactVault.RebalanceTooSoon.selector);
        pact.rebalance(-300, 300);

        vm.warp(vm.getBlockTimestamp() + INTERVAL);
        _rebalance(-300, 300);
    }

    function test_rebalance_priceMovedTooFarThisBlock_reverts() public {
        // A large swap in the same block moves the price ~2.5% (tick 0 -> -250), above the 1% limit.
        _swap(true, 1e30, -250);
        vm.prank(curator);
        vm.expectPartialRevert(PactVault.PriceDeviationTooHigh.selector);
        pact.rebalance(-480, 120);

        // Next block, no swaps yet: the start-of-block price is the current price, so it passes.
        vm.roll(vm.getBlockNumber() + 1);
        _rebalance(-480, 120);
    }

    function test_rebalance_mustContainCurrentPrice() public {
        vm.prank(curator);
        vm.expectRevert(PactVault.RangeNotContainingPrice.selector);
        pact.rebalance(600, 1200);
    }
}
