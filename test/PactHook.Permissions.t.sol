// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";

import {PactBase} from "./utils/PactBase.sol";
import {PactHook} from "../src/PactHook.sol";
import {PactManager} from "../src/PactManager.sol";
import {PactFactory} from "../src/PactFactory.sol";

/// @notice The hook's footprint: the exact permission set (no removal callback), a one-slot start-of-block price
///         record, and Pact pools limited to static LP fees.
contract PactHookPermissionsTest is PactBase {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    /// @dev The only callbacks the hook needs, written out independently of the fixture that mines the address.
    uint160 constant EXPECTED_FLAGS =
        uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG);

    function setUp() public override {
        super.setUp();
        _postBond(MIN_BOND);
        _deposit(alice, 100e18, 100e18);
    }

    // ---------------------------------------------------------------- permissions

    function test_permissions_exactSet() public view {
        Hooks.Permissions memory p = hook.getHookPermissions();
        assertTrue(p.beforeAddLiquidity, "beforeAddLiquidity");
        assertTrue(p.beforeSwap, "beforeSwap");
        assertTrue(p.afterSwap, "afterSwap");

        assertFalse(p.beforeInitialize, "beforeInitialize");
        assertFalse(p.afterInitialize, "afterInitialize");
        assertFalse(p.afterAddLiquidity, "afterAddLiquidity");
        assertFalse(p.beforeRemoveLiquidity, "beforeRemoveLiquidity");
        assertFalse(p.afterRemoveLiquidity, "afterRemoveLiquidity");
        assertFalse(p.beforeDonate, "beforeDonate");
        assertFalse(p.afterDonate, "afterDonate");
        assertFalse(p.beforeSwapReturnDelta, "beforeSwapReturnDelta");
        assertFalse(p.afterSwapReturnDelta, "afterSwapReturnDelta");
        assertFalse(p.afterAddLiquidityReturnDelta, "afterAddLiquidityReturnDelta");
        assertFalse(p.afterRemoveLiquidityReturnDelta, "afterRemoveLiquidityReturnDelta");
    }

    function test_hookAddress_encodesExactlyThePermissionSet() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, EXPECTED_FLAGS);
    }

    /// @notice Removals and zero-delta fee pokes never reach the hook.
    function test_removalsAndFeePokes_doNotCallHook() public {
        _swap(true, 1e18, -120); // fees for the next deposit to poke
        vm.expectCall(address(hook), abi.encodeWithSelector(IHooks.beforeRemoveLiquidity.selector), 0);
        _deposit(bob, 50e18, 50e18); // pokes the vault's position with a zero liquidity delta
        uint256 shares = vault.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(shares);
    }

    function test_beforeRemoveLiquidity_notImplemented_evenForPoolManager() public {
        vm.prank(address(manager));
        vm.expectRevert(BaseHook.HookNotImplemented.selector);
        hook.beforeRemoveLiquidity(address(vault), key, ModifyLiquidityParams(-300, 300, -1, 0), ZERO_BYTES);
    }

    /// @notice The add check stays on the vault's path, and every LP can still remove what it added.
    function test_addsStillChecked_removalsStillWork() public {
        vm.expectCall(address(hook), abi.encodeWithSelector(IHooks.beforeAddLiquidity.selector));
        uint256 shares = _deposit(bob, 50e18, 50e18);
        uint256 b0 = _bal(currency0, bob);
        vm.prank(bob);
        vault.withdraw(shares);
        assertEq(vault.balanceOf(bob), 0);
        assertGt(_bal(currency0, bob), b0);

        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-1200, 1200, 1e18, 0), ZERO_BYTES);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-1200, 1200, -1e18, 0), ZERO_BYTES);
        (uint128 liq,,) = manager.getPositionInfo(poolId, address(modifyLiquidityRouter), -1200, 1200, bytes32(0));
        assertEq(liq, 0);
    }

    // ---------------------------------------------------------------- start-of-block price record

    function test_firstSwapOfBlock_writesOneHookSlot() public {
        _swap(true, 1e18, -120);
        vm.roll(vm.getBlockNumber() + 1);
        vm.record();
        _swap(false, 1e18, 120);
        (, bytes32[] memory writes) = vm.accesses(address(hook));
        assertEq(_distinct(writes), 1);
    }

    function test_laterSwapsInBlock_writeNothing_andKeepStartPrice() public {
        vm.roll(vm.getBlockNumber() + 1);
        (uint160 start,,,) = manager.getSlot0(poolId);
        _swap(true, 1e18, -120);
        vm.record();
        _swap(true, 1e18, -240);
        (, bytes32[] memory writes) = vm.accesses(address(hook));
        assertEq(writes.length, 0);

        (uint160 current,,,) = manager.getSlot0(poolId);
        assertTrue(current != start);
        assertEq(hook.getStartOfBlockPrice(poolId), start);
        assertEq(hook.lastObservedBlock(poolId), vm.getBlockNumber());
    }

    function test_startOfBlockPrice_isCurrentInNextBlockUntilSwap() public {
        _swap(true, 1e18, -120);
        uint256 swapBlock = vm.getBlockNumber();
        vm.roll(vm.getBlockNumber() + 1);
        (uint160 current,,,) = manager.getSlot0(poolId);
        assertEq(hook.getStartOfBlockPrice(poolId), current);
        assertEq(hook.lastObservedBlock(poolId), swapBlock);
    }

    function test_startOfBlockRecord_atLargestBlockNumber() public {
        vm.roll(type(uint96).max);
        (uint160 start,,,) = manager.getSlot0(poolId);
        _swap(true, 1e18, -120);
        assertEq(hook.lastObservedBlock(poolId), type(uint96).max);
        assertEq(hook.getStartOfBlockPrice(poolId), start);
    }

    // ---------------------------------------------------------------- LP fee type

    function test_initializePool_rejectsDynamicFee() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(address(hook)));
        vm.expectRevert(PactFactory.DynamicFeeNotSupported.selector);
        factory.initializePool(k, SQRT_PRICE_1_1);
    }

    /// @notice A dynamic-fee pool with the hook can still be created on the PoolManager directly. Its LP fee stays 0
    ///         because the hook never sets one, so the factory refuses to put a vault there.
    function test_createVault_rejectsDynamicFeePool() public {
        PoolKey memory k = PoolKey(currency0, currency1, LPFeeLibrary.DYNAMIC_FEE_FLAG, SPACING, IHooks(address(hook)));
        manager.initialize(k, SQRT_PRICE_1_1);
        (,,, uint24 lpFee) = manager.getSlot0(k.toId());
        assertEq(lpFee, 0);

        vm.expectRevert(PactFactory.DynamicFeeNotSupported.selector);
        factory.createVault(_params(k, _config(PactManager.Mode.Autonomous, 0), _one(curator)));
    }

    function test_staticFeePools_stillAccepted_upToMaxFee() public {
        uint24[2] memory fees = [uint24(500), LPFeeLibrary.MAX_LP_FEE];
        for (uint256 i; i < fees.length; ++i) {
            PoolKey memory k = PoolKey(currency0, currency1, fees[i], SPACING, IHooks(address(hook)));
            assertTrue(factory.initializePool(k, SQRT_PRICE_1_1));
            (address v,) = factory.createVault(_params(k, _config(PactManager.Mode.Autonomous, 0), _one(curator)));
            (bool registered,,,,,) = hook.vaultState(v);
            assertTrue(registered);
        }
    }

    // ---------------------------------------------------------------- helpers

    function _distinct(bytes32[] memory slots) internal pure returns (uint256 n) {
        for (uint256 i; i < slots.length; ++i) {
            bool seen;
            for (uint256 j; j < i; ++j) {
                if (slots[j] == slots[i]) seen = true;
            }
            if (!seen) ++n;
        }
    }
}
