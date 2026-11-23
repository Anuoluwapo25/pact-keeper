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
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {PactHook} from "../src/PactHook.sol";
import {MockVault} from "./mocks/MockVault.sol";

/// @notice Step 1: hook permissions, mined deployment, registry, access control, start-of-block price.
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
        assertEq(hook.vaultOf(id), address(v));

        MockVault v2 = new MockVault(id, -600, 600);
        vm.prank(registrar);
        vm.expectRevert(PactHook.VaultAlreadyRegistered.selector);
        hook.registerVault(key, address(v2));
    }

    function test_registerVault_rejectsMismatchedPool() public {
        MockVault v = new MockVault(PoolId.wrap(bytes32(uint256(1))), -600, 600);
        vm.prank(registrar);
        vm.expectRevert(PactHook.VaultPoolMismatch.selector);
        hook.registerVault(key, address(v));
    }

    function test_nonVaultAddLiquidity_reverts() public {
        MockVault v = new MockVault(id, -600, 600);
        vm.prank(registrar);
        hook.registerVault(key, address(v));
        vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, PactHook.NotVault.selector));
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-600, 600, 1e18, 0), ZERO_BYTES);
    }

    function test_addLiquidity_revertsWhenNoVaultRegistered() public {
        vm.expectRevert(_wrapped(IHooks.beforeAddLiquidity.selector, PactHook.NotVault.selector));
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-600, 600, 1e18, 0), ZERO_BYTES);
    }

    function test_nonVaultRemoveLiquidity_reverts() public {
        vm.expectRevert(_wrapped(IHooks.beforeRemoveLiquidity.selector, PactHook.NotVault.selector));
        modifyLiquidityRouter.modifyLiquidity(key, ModifyLiquidityParams(-600, 600, -1e18, 0), ZERO_BYTES);
    }

    function test_callbacks_onlyPoolManager() public {
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeSwap(address(this), key, SwapParams(true, -1, MIN_PRICE_LIMIT), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.afterSwap(address(this), key, SwapParams(true, -1, MIN_PRICE_LIMIT), BalanceDeltaLibrary.ZERO_DELTA, ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeAddLiquidity(address(this), key, ModifyLiquidityParams(-600, 600, 1, 0), ZERO_BYTES);
        vm.expectRevert(BaseHook.NotPoolManager.selector);
        hook.beforeRemoveLiquidity(address(this), key, ModifyLiquidityParams(-600, 600, -1, 0), ZERO_BYTES);
    }

    function test_vaultOnlyTrackingFunctions() public {
        vm.expectRevert(PactHook.NotVault.selector);
        hook.onRangeChanged(id);
        vm.expectRevert(PactHook.NotVault.selector);
        hook.clearOutOfRange(id);
    }

    function test_startOfBlockPrice_isCurrentWhenNoSwapThisBlock() public view {
        (uint160 p,,,) = manager.getSlot0(id);
        assertEq(hook.getStartOfBlockPrice(id), p);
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
