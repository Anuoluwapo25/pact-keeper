// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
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
        assertEq(hook.outOfRangeSince(poolId), 0);
    }

    function test_swapOutOfRange_startsClock_andBackInRange_resets() public {
        vm.warp(1000);
        _pushOutOfRangeDown();
        assertLt(_tick(), INIT_LOWER);
        assertEq(hook.outOfRangeSince(poolId), 1000);

        // A further out-of-range swap doesn't restart the clock.
        vm.warp(2000);
        _swap(true, 1e18, -660);
        assertEq(hook.outOfRangeSince(poolId), 1000);

        // Back in range resets it.
        _swap(false, 1e30, 0);
        assertEq(hook.outOfRangeSince(poolId), 0);
    }

    function test_upperBoundIsExclusive() public {
        // tick == tickUpper is out of range (v4 rule: active iff lower <= tick < upper).
        _swap(false, 1e30, INIT_UPPER);
        assertGe(_tick(), INIT_UPPER);
        assertGt(hook.outOfRangeSince(poolId), 0);
    }

    function test_rebalance_resetsClock() public {
        _pushOutOfRangeDown();
        assertGt(hook.outOfRangeSince(poolId), 0);
        vm.roll(block.number + 1);
        vm.prank(curator);
        vault.rebalance(-900, -300);
        assertEq(hook.outOfRangeSince(poolId), 0);
    }

    function test_slash_revertsBeforeDuration_succeedsAfter() public {
        vm.prank(reporter);
        vm.expectRevert(PactVault.NotNegligent.selector);
        vault.slashForNegligence(); // never out of range

        _pushOutOfRangeDown();
        vm.warp(block.timestamp + MAX_OOR); // exactly the limit: not yet "more than"
        vm.prank(reporter);
        vm.expectRevert(PactVault.NotNegligent.selector);
        vault.slashForNegligence();

        vm.warp(block.timestamp + 1);
        vm.prank(reporter);
        vault.slashForNegligence();
        assertTrue(vault.curatorSuspended());
    }

    function test_curatorCanAvoidSlashByRebalancingInTime() public {
        _pushOutOfRangeDown();
        vm.warp(block.timestamp + MAX_OOR - 1);
        vm.roll(block.number + 1);
        vm.prank(curator);
        vault.rebalance(-900, -300);
        vm.warp(block.timestamp + 2);
        vm.expectRevert(PactVault.NotNegligent.selector);
        vault.slashForNegligence();
    }
}
