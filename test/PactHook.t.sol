// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDeltaLibrary} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PactHook} from "../src/PactHook.sol";
import {MockVault} from "./mocks/MockVault.sol";

/// @notice Hook permissions, mined deployment, multi-vault registry, access control, per-vault out-of-range clocks,
///         start-of-block price.
contract PactHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    PactHook hook;
    PoolId id;
    address registrar = makeAddr("registrar");

    uint160 constant FLAGS = uint160(
        Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_REMOVE_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG
            | Hooks.AFTER_SWAP_FLAG
    );

    function setUp() public {
        deployFreshManagerAndRouters();
        (currency0, currency1) = deployMintAndApprove2Currencies();
        bytes memory args = abi.encode(manager, registrar);
        (address expected, bytes32 salt) = HookMiner.find(address(this), FLAGS, type(PactHook).creationCode, args);
        hook = new PactHook{salt: salt}(manager, registrar);
        assertEq(address(hook), expected);
        (key, id) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
    }

    function test_addressHasExactlyThePermissionBits() public view {
        assertEq(uint160(address(hook)) & Hooks.ALL_HOOK_MASK, FLAGS);
    }

    function test_registerVault_onlyRegistrar_once() public {
        MockVault v = new MockVault(id, -600, 600);
        vm.expectRevert(PactHook.NotRegistrar.selector);
        hook.registerVault(key, address(v));

        vm.prank(registrar);
        hook.registerVault(key, address(v));
        assertEq(hook.vaultsOf(id).length, 1);
        assertEq(hook.vaultsOf(id)[0], address(v));
        (bool registered, int24 lo, int24 hi,,,) = hook.vaultState(address(v));
        assertTrue(registered);
        assertEq(lo, -600);
        assertEq(hi, 600);

        vm.prank(registrar);
        vm.expectRevert(PactHook.VaultAlreadyRegistered.selector);
        hook.registerVault(key, address(v));
    }

    function test_severalVaultsPerPool_upToCap() public {
        uint256 cap = hook.MAX_VAULTS_PER_POOL();
        for (uint256 i; i < cap; ++i) {
            MockVault v = new MockVault(id, -600, 600);
            vm.prank(registrar);
            hook.registerVault(key, address(v));
        }
        assertEq(hook.vaultsOf(id).length, cap);
        MockVault extra = new MockVault(id, -600, 600);
        vm.prank(registrar);
        vm.expectRevert(PactHook.TooManyVaults.selector);
        hook.registerVault(key, address(extra));
    }

    function test_registerVault_rejectsUninitializedPool() public {
        PoolKey memory k2 = PoolKey(currency0, currency1, 500, 60, IHooks(address(hook)));
        MockVault v = new MockVault(k2.toId(), -600, 600);
        vm.prank(registrar);
        vm.expectRevert(PactHook.PoolNotInitialized.selector);
        hook.registerVault(k2, address(v));
    }

    function test_outOfRangeClock_isPerVault() public {
        MockVault narrow = new MockVault(id, -120, 120);
        MockVault wide = new MockVault(id, -1200, 1200);
        vm.startPrank(registrar);
        hook.registerVault(key, address(narrow));
        hook.registerVault(key, address(wide));
        vm.stopPrank();

        vm.warp(5000);
        _moveTo(-600); // outside the narrow vault, inside the wide one
        assertEq(hook.outOfRangeSince(address(narrow)), 5000);
        assertEq(hook.outOfRangeSince(address(wide)), 0);

        vm.warp(6000);
        _moveTo(-1500); // now outside both; the narrow vault's clock keeps its start
        assertEq(hook.outOfRangeSince(address(narrow)), 5000);
        assertEq(hook.outOfRangeSince(address(wide)), 6000);

        _moveTo(0); // back inside both
        assertEq(hook.outOfRangeSince(address(narrow)), 0);
        assertEq(hook.outOfRangeSince(address(wide)), 0);
    }

    function test_onRangeChanged_updatesStoredRange_andClock() public {
        MockVault v = new MockVault(id, -120, 120);
        vm.prank(registrar);
        hook.registerVault(key, address(v));
        _moveTo(-600);
        assertGt(hook.outOfRangeSince(address(v)), 0);

        vm.prank(address(v));
        hook.onRangeChanged(-900, -300);
        (, int24 lo, int24 hi,,,) = hook.vaultState(address(v));
        assertEq(lo, -900);
        assertEq(hi, -300);
        assertEq(hook.outOfRangeSince(address(v)), 0);
    }

    function test_unregisterVault_onlyRegistrar_freesSlot() public {
        MockVault v = new MockVault(id, -600, 600);
        vm.prank(registrar);
        hook.registerVault(key, address(v));

        vm.expectRevert(PactHook.NotRegistrar.selector);
        hook.unregisterVault(address(v));

        vm.prank(registrar);
        hook.unregisterVault(address(v));
        assertEq(hook.vaultsOf(id).length, 0);
        (bool registered,,,,,) = hook.vaultState(address(v));
        assertFalse(registered);
    }

    function test_registerVault_rejectsMismatchedPool() public {
        MockVault v = new MockVault(PoolId.wrap(bytes32(uint256(1))), -600, 600);
        vm.prank(registrar);
        vm.expectRevert(PactHook.VaultPoolMismatch.selector);
        hook.registerVault(key, address(v));
    }

    /// @notice Pact pools are open: any LP can add and remove liquidity, with or without vaults in the pool.
    function test_openPool_anyoneCanProvideLiquidity() public {
        MockVault v = new MockVault(id, -600, 600);
        vm.prank(registrar);
        hook.registerVault(key, address(v));
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-1200, 1200, 1e18, 0), ZERO_BYTES);
        (uint128 liq,,) = manager.getPositionInfo(id, address(modifyLiquidityRouter), -1200, 1200, bytes32(0));
        assertEq(liq, 1e18);
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-1200, 1200, -1e18, 0), ZERO_BYTES);
        (liq,,) = manager.getPositionInfo(id, address(modifyLiquidityRouter), -1200, 1200, bytes32(0));
        assertEq(liq, 0);
    }

    function test_uptime_countsOnlyTimeInRange() public {
        vm.warp(1000);
        MockVault v = new MockVault(id, -120, 120);
        vm.prank(registrar);
        hook.registerVault(key, address(v));

        vm.warp(1600); // 600s in range
        _moveTo(-600);
        vm.warp(2000); // 400s out of range
        _moveTo(0);
        vm.warp(2100); // 100s in range again
        (uint256 inRange, uint256 total) = hook.uptime(address(v));
        assertEq(total, 1100);
        assertEq(inRange, 700);
    }

    function test_uptime_rangeChangeEndsOutOfRangePeriod() public {
        vm.warp(1000);
        MockVault v = new MockVault(id, -120, 120);
        vm.prank(registrar);
        hook.registerVault(key, address(v));
        _moveTo(-600); // out at 1000
        vm.warp(1300);
        vm.prank(address(v));
        hook.onRangeChanged(-900, -300); // back in at 1300
        vm.warp(1500);
        (uint256 inRange, uint256 total) = hook.uptime(address(v));
        assertEq(total, 500);
        assertEq(inRange, 200);
    }

    function test_callbacks_onlyPoolManager() public {
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, SwapParams(true, -1, MIN_PRICE_LIMIT), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(
            address(this), key, SwapParams(true, -1, MIN_PRICE_LIMIT), BalanceDeltaLibrary.ZERO_DELTA, ZERO_BYTES
        );
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeAddLiquidity(address(this), key, ModifyLiquidityParams(-600, 600, 1, 0), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeRemoveLiquidity(address(this), key, ModifyLiquidityParams(-600, 600, -1, 0), ZERO_BYTES);
    }

    function test_vaultOnlyTrackingFunctions() public {
        vm.expectRevert(PactHook.NotVault.selector);
        hook.onRangeChanged(-600, 600);
    }

    function test_startOfBlockPrice_isCurrentWhenNoSwapThisBlock() public view {
        (uint160 p,,,) = manager.getSlot0(id);
        assertEq(hook.getStartOfBlockPrice(id), p);
    }

    /// @dev The pool has no liquidity, so a swap just moves the price to the limit.
    function _moveTo(int24 tick) internal {
        (, int24 current,,) = manager.getSlot0(id);
        bool zeroForOne = tick < current;
        swapRouter.swap(
            key,
            SwapParams(zeroForOne, -1e18, TickMath.getSqrtPriceAtTick(tick)),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ZERO_BYTES
        );
    }

    function _wrapped(bytes4 hookSelector, bytes4 reason) internal view returns (bytes memory) {
        return abi.encodeWithSelector(
            CustomRevert.WrappedError.selector,
            address(hook),
            hookSelector,
            abi.encodeWithSelector(reason),
            abi.encodeWithSelector(Hooks.HookCallFailed.selector)
        );
    }
}
