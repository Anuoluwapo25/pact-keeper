// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {console} from "forge-std/Test.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactHook} from "../src/PactHook.sol";
import {PactVault} from "../src/PactVault.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";

/// @notice Pruning a vault from its pool: a pruned vault is no longer tracked by the hook, so it takes no new
///         deposits, while withdrawals keep working. Also shows what pruning cannot reclaim: a slot held by a
///         vault that received a deposit.
contract PruneTest is PactBase {
    PactVault z;
    PactManager zm;
    uint256 zCreatedAt;

    function setUp() public override {
        super.setUp();
        // The base vault provides the pool's liquidity and serves as the tracked control.
        _postBond(MIN_BOND);
        _deposit(alice, 100e18, 100e18);

        zCreatedAt = vm.getBlockTimestamp();
        (z, zm) = _createVault(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
    }

    function _prune() internal {
        vm.warp(zCreatedAt + factory.PRUNE_AFTER());
        factory.pruneVault(address(z));
    }

    // ---------------------------------------------------------------- pruned vaults

    /// @notice Once pruned, a vault reports deposits closed and refuses them, even with every curator bonded.
    function test_prunedVault_refusesDeposits() public {
        vm.warp(zCreatedAt + factory.PRUNE_AFTER() - 1);
        vm.expectRevert(PactFactory.CannotPrune.selector);
        factory.pruneVault(address(z));

        _prune();
        _postBond(zm, curator2, MIN_BOND);
        vm.prank(alice);
        vm.expectRevert(PactVault.DepositsClosed.selector);
        z.deposit(10e18, 10e18);
        assertEq(z.totalSupply(), 0);
        assertFalse(zm.depositsOpen(), "pruned vault reports deposits closed");
    }

    /// @notice What a pruned vault loses, which is why it must take no deposits: the hook no longer tracks it, so
    ///         it cannot be rebalanced, its curators cannot be slashed, and it has no uptime record.
    function test_prunedVault_isNoLongerTracked() public {
        _prune();
        _postBond(zm, curator2, MIN_BOND);

        vm.warp(vm.getBlockTimestamp() + 10);
        _pushOutOfRangeDown(); // both vaults hold [-300, 300); the price is now at tick -600
        uint256 since = vm.getBlockTimestamp();
        assertEq(hook.outOfRangeSince(address(vault)), since, "tracked vault: clock started");
        assertEq(hook.outOfRangeSince(address(z)), 0, "pruned vault: no clock");

        vm.warp(since + MAX_OOR + 1);
        assertTrue(pact.isSlashable(curator));
        assertFalse(zm.isSlashable(curator2));
        vm.expectRevert(PactManager.NotNegligent.selector);
        zm.slash(curator2);

        (, uint256 total) = hook.uptime(address(vault));
        assertGt(total, 0);
        (uint256 zIn, uint256 zTotal) = hook.uptime(address(z));
        assertEq(zIn, 0);
        assertEq(zTotal, 0);

        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(curator2);
        vm.expectRevert(PactHook.NotVault.selector);
        zm.rebalance(-900, -300);
        vm.prank(curator);
        pact.rebalance(-900, -300);
        assertEq(vault.tickLower(), -900);
    }

    /// @notice A vault old enough to prune but not pruned still takes deposits, and its first deposit keeps it.
    function test_unprunedOldVault_stillTakesDeposits() public {
        vm.warp(zCreatedAt + 2 days);
        _postBond(zm, curator2, MIN_BOND);
        assertTrue(zm.depositsOpen());
        vm.prank(alice);
        (uint256 shares,,) = z.deposit(10e18, 10e18);
        assertGt(shares, 0);

        vm.expectRevert(PactFactory.CannotPrune.selector);
        factory.pruneVault(address(z));
    }

    /// @notice If the hook stops tracking a vault that holds LPs, deposits close but LPs can still withdraw all.
    function test_untrackedVault_withdrawStillWorks() public {
        uint256 shares = vault.balanceOf(alice);
        vm.mockCall(
            address(hook), abi.encodeWithSelector(hook.poolOfVault.selector, address(vault)), abi.encode(bytes32(0))
        );
        assertFalse(pact.depositsOpen());
        vm.prank(bob);
        vm.expectRevert(PactVault.DepositsClosed.selector);
        vault.deposit(10e18, 10e18);

        uint256 before0 = _bal(currency0, alice);
        uint256 before1 = _bal(currency1, alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = vault.withdraw(shares);
        assertGt(out0, 0);
        assertGt(out1, 0);
        assertEq(_bal(currency0, alice) - before0, out0);
        assertEq(_bal(currency1, alice) - before1, out1);
        assertEq(vault.balanceOf(alice), 0);
        vm.clearMockedCalls();
    }

    // ---------------------------------------------------------------- slots held by dust

    /// @notice How cheaply a pool's vault slots can be held for good. One registered curator creates a vault per
    ///         free slot with the smallest bond (1 wei), deposits the smallest amount the vault accepts, and
    ///         withdraws all but one share. `MIN_SHARES` stay with DEAD, so `totalSupply` never returns to 0 and
    ///         the position never empties: pruning is refused on both counts. Keeping one share also keeps
    ///         `hasLPs()` true. Every later vault for the pool is refused.
    function test_dustDeposits_holdPoolSlotsForGood() public {
        address squatter = makeAddr("squatter");
        uint256 g = gasleft();
        vm.prank(squatter);
        registry.register("Squatter", "");
        uint256 gasRegister = g - gasleft();
        MockERC20(Currency.unwrap(currency0)).transfer(squatter, 1e6);
        MockERC20(Currency.unwrap(currency1)).transfer(squatter, 1e6);

        PactManager.Config memory cfg = _config(PactManager.Mode.Autonomous, 0);
        cfg.minBond = 0;
        PactFactory.CreateParams memory p = _params(key, cfg, _one(squatter));
        vm.prank(squatter);
        vm.expectRevert(PactManager.InvalidConfig.selector);
        factory.createVault(p);
        p.management.minBond = 1; // the smallest bond accepted

        uint256 free = hook.MAX_VAULTS_PER_POOL() - hook.vaultsOf(poolId).length;
        address[] memory held = new address[](free);
        uint256[4] memory cost; // gas to create, gas to fund, token0 left, token1 left
        for (uint256 i; i < free; ++i) {
            held[i] = _holdSlot(squatter, p, cost);
            assertEq(PactVault(held[i]).totalSupply(), PactVault(held[i]).MIN_SHARES() + 1);
            assertTrue(PactVault(held[i]).hasLPs());
        }

        console.log("slots taken", free);
        console.log("gas: register", gasRegister);
        console.log("gas: createVault, per vault", cost[0] / free);
        console.log("gas: approve + bond + deposit + withdraw, per vault", cost[1] / free);
        console.log("tokens left in the vaults (wei): token0", cost[2], "token1", cost[3]);
        console.log("bond posted (wei)", free);

        vm.warp(vm.getBlockTimestamp() + 365 days);
        for (uint256 i; i < free; ++i) {
            vm.expectRevert(PactFactory.CannotPrune.selector);
            factory.pruneVault(held[i]);
        }
        vm.prank(address(factory));
        vm.expectRevert(PactHook.VaultNotEmpty.selector);
        hook.unregisterVault(held[0]);

        PactFactory.CreateParams memory honest =
            _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator3));
        vm.prank(bob);
        vm.expectRevert(PactHook.TooManyVaults.selector);
        factory.createVault(honest);
    }

    /// @dev Creates a vault as `who`, bonds 1 wei, deposits the smallest accepted amount for this range (one wei
    ///      less of each token is too small) and withdraws all but one share. Adds gas used and tokens left behind
    ///      to `cost`.
    function _holdSlot(address who, PactFactory.CreateParams memory p, uint256[4] memory cost)
        internal
        returns (address va)
    {
        vm.startPrank(who);
        uint256 g = gasleft();
        address ma;
        (va, ma) = factory.createVault(p);
        cost[0] += g - gasleft();

        g = gasleft();
        MockERC20(Currency.unwrap(currency0)).approve(ma, 1);
        MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
        PactManager(ma).postBond(1);
        cost[1] += g - gasleft();

        vm.expectRevert(PactVault.DepositTooSmall.selector);
        PactVault(va).deposit(15, 15);

        g = gasleft();
        (uint256 shares, uint256 paid0, uint256 paid1) = PactVault(va).deposit(16, 16);
        (uint256 back0, uint256 back1) = PactVault(va).withdraw(shares - 1);
        cost[1] += g - gasleft();
        vm.stopPrank();

        cost[2] += paid0 - back0;
        cost[3] += paid1 - back1;
    }
}
