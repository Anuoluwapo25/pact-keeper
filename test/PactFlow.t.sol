// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";

/// @notice End-to-end happy path: bond -> deposit -> swaps -> rebalance -> swaps -> withdraw.
contract PactFlowTest is PactBase {
    function test_happyPath() public {
        _postBond(MIN_BOND);
        uint256 a0 = _bal(currency0, alice);
        uint256 a1 = _bal(currency1, alice);
        uint256 b0 = _bal(currency0, bob);
        uint256 b1 = _bal(currency1, bob);

        uint256 sA = _deposit(alice, 100e18, 100e18);
        uint256 sB = _deposit(bob, 50e18, 50e18);

        for (uint256 i; i < 5; ++i) {
            _swap(true, 10e18, -280);
            _swap(false, 10e18, 120);
        }

        vm.warp(block.timestamp + 2 hours);
        vm.roll(block.number + 1);
        vm.prank(curator);
        vault.rebalance(-240, 360);
        assertEq(hook.outOfRangeSince(poolId), 0);

        for (uint256 i; i < 5; ++i) {
            _swap(true, 10e18, -230);
            _swap(false, 10e18, 350);
        }

        vm.prank(alice);
        vault.withdraw(sA);
        vm.prank(bob);
        vault.withdraw(sB);

        // Both LPs end with more total tokens than they started with (fees), measured at ~1:1.
        assertGt(_bal(currency0, alice) + _bal(currency1, alice), a0 + a1);
        assertGt(_bal(currency0, bob) + _bal(currency1, bob), b0 + b1);
        // Only dead shares remain.
        assertEq(vault.totalSupply(), vault.MIN_SHARES());
    }
}
