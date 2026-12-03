// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice The rebalance funding rules: a bounded swap inside the rebalance (`maxSwapSlippageBps`), a minimum share
///         of the vault's value put to work (`minDeployedBps`) and a cap on it (`maxExposureBps`).
contract RebalanceSwapTest is PactBase {
    using StateLibrary for IPoolManager;

    uint256 constant BPS = 10_000;

    /// @dev Deep outside liquidity, so a rebalance's swap has something to trade against.
    function _addOutsideLiquidity(uint256 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-6000, 6000, int256(liquidity), bytes32(0)), ZERO_BYTES
        );
    }

    /// @dev A second Autonomous vault in the same pool with the given funding rules; `curator2` is its curator.
    function _vaultWith(uint16 slippage, uint16 minDeployed, uint16 exposure)
        internal
        returns (PactVault v, PactManager m)
    {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        p.maxSwapSlippageBps = slippage;
        p.minDeployedBps = minDeployed;
        p.maxExposureBps = exposure;
        (address va, address ma) = factory.createVault(p);
        (v, m) = (PactVault(va), PactManager(ma));
        address[2] memory users = [curator2, alice];
        for (uint256 i; i < users.length; ++i) {
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency0)).approve(ma, type(uint256).max);
            vm.stopPrank();
        }
        _postBond(m, curator2, MIN_BOND);
    }

    function _depositInto(PactVault v, uint256 a0, uint256 a1) internal {
        vm.prank(alice);
        v.deposit(a0, a1);
    }

    function _rebalance(PactManager m, int24 lo, int24 hi) internal {
        vm.prank(curator2);
        m.rebalance(lo, hi);
    }

    /// @dev Value of (a0, a1) in token1 at the current pool price.
    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 sqrtP,,,) = manager.getSlot0(poolId);
        uint256 priceX96 = uint256(sqrtP) * uint256(sqrtP) >> 96;
        return a0 * priceX96 / (1 << 96) + a1;
    }

    /// @dev Share of the vault's value that sits in its position, in bps.
    function _deployedBps(PactVault v) internal view returns (uint256) {
        (uint256 t0, uint256 t1) = v.totalAmounts();
        uint256 total = _value(t0, t1);
        uint256 idle = _value(v.idle0(), v.idle1());
        return (total - idle) * BPS / total;
    }

    /// @dev Pushes the price below every vault range, to tick -600, then moves to a new block.
    function _exitDown() internal {
        _swap(true, 1e30, -600);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
    }

    // ---------------------------------------------------------------- recovery after a full exit

    /// @notice The weakness this closes: after the price fully leaves the range the vault holds one token, so a
    ///         two-sided range around the new price can only be funded by swapping. With swaps allowed the vault
    ///         swaps, deploys at least the mandate's minimum, and the hook's clock stops for a real position.
    function test_recoveryAfterFullExit_swapsAndDeploys() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 8000, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        assertEq(v.idle1(), 0);
        assertGt(hook.outOfRangeSince(address(v)), 0);

        _rebalance(m, -900, -300);

        assertGe(_deployedBps(v), 8000, "at least the minimum is deployed");
        assertGt(v.positionLiquidity(), 0);
        assertEq(hook.outOfRangeSince(address(v)), 0, "clock stopped");
    }

    /// @notice In a deep pool the swap sizes the trade so that nearly all of the vault ends up in the position: the
    ///         pool fee is grossed up, so it doesn't leave the new range short of the token it bought.
    function test_deepPool_deploysNearlyEverything() public {
        _addOutsideLiquidity(10_000_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 0, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        _rebalance(m, -900, -300);

        assertGe(_deployedBps(v), 9990);
    }

    /// @notice Under a cap the target is reachable, so the swap buys exactly what the capped position needs, fee
    ///         included, and deployment lands on the cap.
    function test_deepPool_cappedRecovery_hitsTheCap() public {
        _addOutsideLiquidity(10_000_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 0, 5000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        _rebalance(m, -900, -300);

        uint256 deployed = _deployedBps(v);
        assertGe(deployed, 4998);
        assertLe(deployed, 5000);
    }

    /// @notice Without swaps the same recovery deploys almost nothing, so the minimum rejects it and the clock keeps
    ///         running: the curator can't look active while the vault's money sits idle.
    function test_recoveryAfterFullExit_withoutSwaps_isRefusedButCounts() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(0, 8000, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        uint256 since = hook.outOfRangeSince(address(v));

        vm.expectEmit(true, false, false, true, address(m));
        emit PactManager.RebalanceUnfunded(curator2, -900, -300);
        vm.prank(curator2);
        m.rebalance(-900, -300);
        assertEq(v.rebalanceCount(), 0, "position not moved");
        assertEq(hook.outOfRangeSince(address(v)), since, "clock still running");
        assertEq(m.curatorInfo(curator2).lastActionAt, vm.getBlockTimestamp(), "the attempt counts");
    }

    /// @notice Without a minimum and without swaps, the old behaviour is unchanged: the hollow recovery goes
    ///         through. This is the gap the two new rules close.
    function test_recoveryAfterFullExit_noRules_isHollow() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(0, 0, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        _rebalance(m, -900, -300);

        assertLt(_deployedBps(v), 100, "under 1% deployed");
        assertEq(hook.outOfRangeSince(address(v)), 0, "yet the clock stopped");
    }

    /// @notice A recovery costs the LPs at most the pool fee plus the slippage limit on the swapped amount.
    function test_recoveryAfterFullExit_lpValueKept() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 8000, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        (uint256 b0, uint256 b1) = v.totalAmounts();
        uint256 before = _value(b0, b1);

        _rebalance(m, -900, -300);

        (uint256 a0, uint256 a1) = v.totalAmounts();
        // Selling about half the vault: worst case 0.3% fee + 2% price move on that half, plus rounding.
        assertGe(_value(a0, a1), before * (BPS - 120) / BPS);
    }

    // ---------------------------------------------------------------- the slippage limit

    /// @notice In a thin pool the swap stops at the slippage limit instead of moving the price further.
    function test_swap_stopsAtSlippageLimit() public {
        _addOutsideLiquidity(50e18); // thin
        (PactVault v, PactManager m) = _vaultWith(100, 0, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        (uint160 sqrtBefore,,,) = manager.getSlot0(poolId);

        _rebalance(m, -900, -300);

        (uint160 sqrtAfter,,,) = manager.getSlot0(poolId);
        uint256 priceRatioBps = uint256(sqrtAfter) * uint256(sqrtAfter) / uint256(sqrtBefore) * BPS / sqrtBefore;
        assertLe(BPS - priceRatioBps, 100, "price moved at most 1%");
        assertLt(sqrtAfter, sqrtBefore, "the swap did run");
        assertGt(v.positionLiquidity(), 0);
    }

    /// @notice A sandwich can't stack the two price limits. An attacker who moves the price within the in-block
    ///         deviation limit before the rebalance doesn't widen the swap's window: the swap's limit is measured
    ///         from the start-of-block price, so the price ends at most `maxSwapSlippageBps` from where the block began.
    function test_swapLimit_isMeasuredFromStartOfBlock() public {
        _addOutsideLiquidity(50e18); // thin, so the vault's swap runs into its limit
        (PactVault v, PactManager m) = _vaultWith(200, 0, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        (uint160 startOfBlock,,,) = manager.getSlot0(poolId);

        // Same block: push the price down about 0.9% (within the 1% in-block limit), then rebalance.
        _swap(true, 1e30, -690);
        assertLe(v.priceDeviationBps(), MAX_DEV_BPS);
        _rebalance(m, -1200, -600);

        (uint160 sqrtAfter,,,) = manager.getSlot0(poolId);
        uint256 ratioBps = uint256(sqrtAfter) * uint256(sqrtAfter) / uint256(startOfBlock) * BPS / startOfBlock;
        assertGe(ratioBps, BPS - 200, "price ended more than 2% from the start of the block");
    }

    /// @notice If the bounded swap can't fund enough, the minimum makes the whole rebalance revert.
    function test_thinPool_belowMinimum_isRefusedButCounts() public {
        _addOutsideLiquidity(50e18);
        (PactVault v, PactManager m) = _vaultWith(100, 8000, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        vm.prank(curator2);
        m.rebalance(-900, -300);
        assertEq(v.rebalanceCount(), 0, "position not moved");
        assertGt(hook.outOfRangeSince(address(v)), 0, "clock still running");
        assertEq(m.curatorInfo(curator2).lastActionAt, vm.getBlockTimestamp(), "the attempt counts");
    }

    /// @notice The vault itself still refuses an unfundable range: only the manager turns it into a counted
    ///         attempt, so nothing can make the vault look active while its money sits idle.
    function test_thinPool_vaultItselfStillReverts() public {
        _addOutsideLiquidity(50e18);
        (PactVault v, PactManager m) = _vaultWith(100, 8000, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        vm.prank(address(m));
        vm.expectPartialRevert(PactVault.DeploymentTooLow.selector);
        v.rebalance(-900, -300);
    }

    /// @notice The swap never pushes the price out of the new range, even with a loose slippage limit.
    function test_swap_keepsPriceInsideNewRange() public {
        _addOutsideLiquidity(50e18);
        (PactVault v, PactManager m) = _vaultWith(5000, 0, 10_000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        _rebalance(m, -660, -60); // price at -600, near the lower edge; selling token0 pushes it down

        int24 tick = _tick();
        assertGe(tick, -660);
        assertLt(tick, -60);
        assertEq(hook.outOfRangeSince(address(v)), 0);
    }

    // ---------------------------------------------------------------- the exposure cap

    /// @notice With a 50% cap, a rebalance deploys at most half the vault's value and keeps the rest idle.
    function test_exposureCap_keepsReserveIdle() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 0, 5000);
        _depositInto(v, 100e18, 100e18);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + INTERVAL);

        _rebalance(m, -240, 240);

        uint256 deployed = _deployedBps(v);
        assertLe(deployed, 5000);
        assertGe(deployed, 4900);
    }

    /// @notice The cap and the minimum together: deployment lands between them.
    function test_exposureCapAndMinimum_together() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 6000, 7000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();

        _rebalance(m, -900, -300);

        uint256 deployed = _deployedBps(v);
        assertLe(deployed, 7000);
        assertGe(deployed, 6000);
    }

    /// @notice An LP can still withdraw everything after a capped, swapped rebalance.
    function test_withdrawAfterSwapRebalance() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 6000, 7000);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        _rebalance(m, -900, -300);

        uint256 shares = v.balanceOf(alice);
        vm.prank(alice);
        v.withdraw(shares);
        assertEq(v.balanceOf(alice), 0);
    }

    // ---------------------------------------------------------------- exemptions and validation

    /// @notice A vault with no LPs holds nothing worth deploying, so the minimum doesn't block its rebalances.
    function test_noLPs_minimumDoesNotApply() public {
        (PactVault v, PactManager m) = _vaultWith(200, 8000, 10_000);
        _exitDown();
        _rebalance(m, -900, -300);
        assertEq(v.tickLower(), -900);
    }

    function test_mandate_minimumAboveCap_reverts() public {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        p.minDeployedBps = 8000;
        p.maxExposureBps = 7000;
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);
    }

    function test_mandate_zeroExposure_reverts() public {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        p.maxExposureBps = 0;
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);
    }

    function test_mandate_limitsAbove100Percent_revert() public {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        p.maxExposureBps = 10_001;
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);

        p.maxExposureBps = 10_000;
        p.maxSwapSlippageBps = 10_001;
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);
    }

    function test_mandate_readsBack() public {
        (PactVault v,) = _vaultWith(150, 6000, 9000);
        assertEq(v.maxSwapSlippageBps(), 150);
        assertEq(v.minDeployedBps(), 6000);
        assertEq(v.maxExposureBps(), 9000);
        assertEq(v.mandate().maxExposureBps, 9000);
    }

    /// @notice Fuzzed: any recovery range around the price either deploys at least the minimum or reverts, and a
    ///         successful one never deploys more than the cap or leaves the price outside the range.
    function testFuzz_recovery_respectsBounds(int24 offset, uint16 minDeployed, uint16 exposure) public {
        exposure = uint16(bound(exposure, 1000, BPS));
        minDeployed = uint16(bound(minDeployed, 0, uint256(exposure) * 19 / 20));
        offset = int24(bound(offset, 1, 9)) * 60; // lower edge 60..540 ticks under the price
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, minDeployed, exposure);
        _depositInto(v, 100e18, 100e18);
        _exitDown();
        int24 lo = -600 - offset;
        int24 hi = lo + 600;

        vm.prank(curator2);
        m.rebalance(lo, hi); // never reverts for a valid range: an unfundable one is a counted attempt
        if (v.rebalanceCount() == 1) {
            uint256 deployed = _deployedBps(v);
            assertGe(deployed + 1, minDeployed);
            assertLe(deployed, uint256(exposure) + 1);
            int24 tick = _tick();
            assertTrue(tick >= lo && tick < hi);
        } else {
            assertGt(hook.outOfRangeSince(address(v)), 0, "an unfunded attempt doesn't stop the clock");
        }
    }
}
