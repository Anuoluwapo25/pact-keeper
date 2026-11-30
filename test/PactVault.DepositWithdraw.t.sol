// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {PactBase} from "./utils/PactBase.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice Step 2: deposit / withdraw and share accounting.
contract DepositWithdrawTest is PactBase {
    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
    }

    function test_deposit_revertsWithoutBond() public {
        (PactVault fresh,) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        vm.prank(alice);
        vm.expectRevert(PactVault.DepositsClosed.selector);
        fresh.deposit(1e18, 1e18);
    }

    function test_firstDeposit_mintsDeadShares_andAddsLiquidity() public {
        uint256 a0 = _bal(currency0, alice);
        uint256 a1 = _bal(currency1, alice);
        vm.prank(alice);
        (uint256 shares, uint256 paid0, uint256 paid1) = vault.deposit(100e18, 100e18);

        assertEq(vault.balanceOf(address(0xdEaD)), vault.MIN_SHARES());
        assertEq(vault.balanceOf(alice), shares);
        assertEq(shares + vault.MIN_SHARES(), vault.positionLiquidity());
        assertLe(paid0, 100e18);
        assertLe(paid1, 100e18);
        assertEq(a0 - _bal(currency0, alice), paid0);
        assertEq(a1 - _bal(currency1, alice), paid1);
    }

    function test_secondDeposit_isProRata() public {
        uint256 sA = _deposit(alice, 100e18, 100e18);
        uint256 sB = _deposit(bob, 50e18, 50e18);
        // Same composition, half the budget -> about half the shares.
        assertApproxEqRel(sB * 2, sA, 1e12);
    }

    function test_deposit_neverSpendsMoreThanMax() public {
        _deposit(alice, 100e18, 100e18);
        vm.prank(bob);
        (, uint256 p0, uint256 p1) = vault.deposit(7e18, 3e18);
        assertLe(p0, 7e18);
        assertLe(p1, 3e18);
    }

    function test_withdraw_returnsTokens() public {
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        uint256 shares = _deposit(alice, 100e18, 100e18);
        vm.prank(alice);
        vault.withdraw(shares);
        assertEq(vault.balanceOf(alice), 0);
        // Rounding favours the vault: Alice gets back at most what she paid, minus dust and dead shares.
        assertLe(_bal(currency0, alice), b0);
        assertLe(_bal(currency1, alice), b1);
        assertApproxEqAbs(_bal(currency0, alice), b0, 1e6);
        assertApproxEqAbs(_bal(currency1, alice), b1, 1e6);
    }

    function test_withdraw_includesFees() public {
        uint256 shares = _deposit(alice, 100e18, 100e18);
        uint256 b0 = _bal(currency0, alice);
        uint256 b1 = _bal(currency1, alice);
        // Round-trip swaps generate 0.3% fees for the only LP.
        for (uint256 i; i < 5; ++i) {
            _swap(true, 10e18, -299);
            _swap(false, 10e18, 299);
        }
        vm.prank(alice);
        (uint256 o0, uint256 o1) = vault.withdraw(shares);
        assertEq(_bal(currency0, alice) - b0, o0);
        assertEq(_bal(currency1, alice) - b1, o1);
        // Value at roughly 1:1 must exceed the ~200e18 deposited thanks to fees.
        assertGt(o0 + o1, 200e18);
    }

    function test_withdraw_moreThanBalance_reverts() public {
        uint256 shares = _deposit(alice, 100e18, 100e18);
        vm.prank(bob);
        vm.expectRevert();
        vault.withdraw(shares);
    }

    function test_withdraw_minAmounts() public {
        uint256 shares = _deposit(alice, 100e18, 100e18);
        vm.prank(alice);
        vm.expectRevert(PactVault.Slippage.selector);
        vault.withdraw(shares, 1000e18, 0);
    }

    /// @notice Round trip never profits the caller, and never hurts another holder.
    function testFuzz_depositWithdraw_roundingFavoursVault(uint256 a0, uint256 a1, uint256 b0, uint256 b1) public {
        a0 = bound(a0, 1e9, 1e24);
        a1 = bound(a1, 1e9, 1e24);
        b0 = bound(b0, 1e6, 1e24);
        b1 = bound(b1, 1e6, 1e24);
        _deposit(alice, a0, a1);
        (uint256 before0, uint256 before1) = vault.totalAmounts();
        uint256 supplyBefore = vault.totalSupply();

        uint256 bob0 = _bal(currency0, bob);
        uint256 bob1 = _bal(currency1, bob);
        vm.prank(bob);
        try vault.deposit(b0, b1) returns (uint256 shares, uint256, uint256) {
            vm.prank(bob);
            vault.withdraw(shares);
        } catch {
            return; // too small for the current composition
        }
        // Bob never ends up with more of either token.
        assertLe(_bal(currency0, bob), bob0);
        assertLe(_bal(currency1, bob), bob1);
        // Existing holders' assets per share never decrease.
        (uint256 after0, uint256 after1) = vault.totalAmounts();
        assertEq(vault.totalSupply(), supplyBefore);
        assertGe(after0, before0);
        assertGe(after1, before1);
    }
}
