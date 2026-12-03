// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactFactory} from "../src/PactFactory.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactVault} from "../src/PactVault.sol";

/// @notice Regression tests for the independent review of the rebalance funding rules. Each attack was proven
///         against the earlier code; these tests pin the fixed behaviour.
contract ReviewFindingsTest is PactBase {
    function _addOutsideLiquidity(uint256 liquidity) internal {
        modifyLiquidityRouter.modifyLiquidity(
            key, ModifyLiquidityParams(-6000, 6000, int256(liquidity), bytes32(0)), ZERO_BYTES
        );
    }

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
        address[3] memory users = [curator2, alice, bob];
        for (uint256 i; i < users.length; ++i) {
            vm.startPrank(users[i]);
            MockERC20(Currency.unwrap(currency0)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency1)).approve(va, type(uint256).max);
            MockERC20(Currency.unwrap(currency0)).approve(ma, type(uint256).max);
            vm.stopPrank();
        }
        _postBond(m, curator2, MIN_BOND);
    }

    function _exitDown() internal {
        _swap(true, 1e30, -600);
        vm.roll(vm.getBlockNumber() + 1);
        vm.warp(vm.getBlockTimestamp() + INTERVAL);
    }

    /// @notice F1. An outsider deposits 20 wei into an empty vault with an 80% deployment minimum. Rounding on that
    ///         much dust makes the minimum unreachable, so before the fix every rebalance reverted and the outsider
    ///         slashed the honest curator for the bounty. Now each valid attempt counts as the curator's action.
    function test_F1_dustDeposit_cantGetHonestCuratorSlashed() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 8000, 10_000);
        vm.prank(bob);
        v.deposit(20, 20);
        assertTrue(v.hasLPs());
        _exitDown();

        for (uint256 i; i < 4; ++i) {
            vm.warp(vm.getBlockTimestamp() + MAX_OOR - 1 hours);
            vm.roll(vm.getBlockNumber() + 1);
            // The honest curator keeps trying a sound range; the dust makes it unfundable.
            vm.expectEmit(true, false, false, true, address(m));
            emit PactManager.RebalanceUnfunded(curator2, -780, -180);
            vm.prank(curator2);
            m.rebalance(-780, -180);
            assertEq(v.rebalanceCount(), 0);
            assertFalse(m.isSlashable(curator2), "honest curator is never slashable");
        }
        vm.prank(bob);
        vm.expectRevert(PactManager.NotNegligent.selector);
        m.slash(curator2);
    }

    /// @notice F2. A minimum equal to the cap can never be met (fees, price impact, rounding), so it could trap
    ///         curators. The mandate now requires the minimum to leave 5% of the cap free.
    function test_F2_minimumMustLeaveRoomUnderCap() public {
        PactFactory.CreateParams memory p = _params(key, _config(PactManager.Mode.Autonomous, 0), _one(curator2));
        (p.maxSwapSlippageBps, p.minDeployedBps, p.maxExposureBps) = (200, 10_000, 10_000);
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);

        (p.minDeployedBps, p.maxExposureBps) = (5000, 5000);
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);

        (p.minDeployedBps, p.maxExposureBps) = (9501, 10_000);
        vm.expectRevert(PactVault.InvalidMandate.selector);
        factory.createVault(p);

        (p.minDeployedBps, p.maxExposureBps) = (9500, 10_000); // exactly 95% of the cap is allowed
        factory.createVault(p);
    }

    /// @notice F3. With a swap window (0.5%) narrower than the in-block limit (1%), an attacker can use up the
    ///         window by pushing the price earlier in the same block, so the rebalance can't be funded. Before the
    ///         fix the attempt reverted and didn't count; now it counts, so the griefing can't lead to a slash.
    function test_F3_inBlockFrontRun_attemptStillCounts() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(50, 8000, 10_000);
        vm.prank(alice);
        v.deposit(100e18, 100e18);
        _exitDown();

        _swap(true, 1e30, -660); // the attacker sells token0 earlier in the block, about 0.6% down
        assertLe(v.priceDeviationBps(), MAX_DEV_BPS, "the in-block check still passes");
        vm.prank(curator2);
        m.rebalance(-900, -300);
        assertEq(v.rebalanceCount(), 0, "the move couldn't be funded");
        assertEq(m.curatorInfo(curator2).lastActionAt, vm.getBlockTimestamp(), "but the attempt counts");
    }

    /// @notice Control: with a real deposit and deep liquidity the same vault recovers for real.
    function test_control_realDepositRecovers() public {
        _addOutsideLiquidity(100_000e18);
        (PactVault v, PactManager m) = _vaultWith(200, 8000, 10_000);
        vm.prank(bob);
        v.deposit(1e18, 1e18);
        _exitDown();
        vm.prank(curator2);
        m.rebalance(-900, -300);
        assertEq(v.rebalanceCount(), 1);
        assertEq(hook.outOfRangeSince(address(v)), 0);
    }
}
