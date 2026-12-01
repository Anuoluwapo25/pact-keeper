// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice Step 4: out-of-range tracking in the hook.
contract OutOfRangeTest is PactBase {
    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
        _deposit(alice, 100e18, 100e18);
    }

    function test_inRangeSwap_doesNotStartClock() public {
        _swap(true, 1e18, -299);
        assertEq(_oor(), 0);
    }

    function test_swapOutOfRange_startsClock_andBackInRange_resets() public {
        vm.warp(1000);
        _pushOutOfRangeDown();
        assertLt(_tick(), INIT_LOWER);
        assertEq(_oor(), 1000);

        // A further out-of-range swap doesn't restart the clock.
        vm.warp(2000);
        _swap(true, 1e18, -660);
        assertEq(_oor(), 1000);

        // Back in range resets it.
        _swap(false, 1e30, 0);
        assertEq(_oor(), 0);
    }

    function test_upperBoundIsExclusive() public {
        // tick == tickUpper is out of range (v4 rule: active iff lower <= tick < upper).
        _swap(false, 1e30, INIT_UPPER);
        assertGe(_tick(), INIT_UPPER);
        assertGt(_oor(), 0);
    }

    function test_rebalance_resetsClock() public {
        _pushOutOfRangeDown();
        assertGt(_oor(), 0);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        pact.rebalance(-900, -300);
        assertEq(_oor(), 0);
    }

    function test_slash_revertsBeforeDuration_succeedsAfter() public {
        vm.prank(reporter);
        vm.expectRevert(PactManager.NotNegligent.selector);
        pact.slash(curator); // never out of range

        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR); // exactly the limit: not yet "more than"
        vm.prank(reporter);
        vm.expectRevert(PactManager.NotNegligent.selector);
        pact.slash(curator);

        vm.warp(vm.getBlockTimestamp() + 1);
        vm.prank(reporter);
        pact.slash(curator);
        assertTrue(_suspended());
    }

    function test_curatorCanAvoidSlashByRebalancingInTime() public {
        _pushOutOfRangeDown();
        vm.warp(vm.getBlockTimestamp() + MAX_OOR - 1);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator);
        pact.rebalance(-900, -300);
        vm.warp(vm.getBlockTimestamp() + 2);
        vm.expectRevert(PactManager.NotNegligent.selector);
        pact.slash(curator);
    }
}
