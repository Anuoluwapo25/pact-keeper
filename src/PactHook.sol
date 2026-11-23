// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/src/base/BaseHook.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {SwapParams, ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

import {IPactVault} from "./interfaces/IPactVault.sol";
import {IPactHook} from "./interfaces/IPactHook.sol";

/// @title PactHook
/// @notice Uniswap v4 hook for PactLiquidity. It (1) lets only the registered vault change liquidity in a
///         pool, (2) records the pool price at the start of each block, and (3) tracks how long the vault's
///         position has been out of range so negligence can be slashed.
/// @dev Every IHooks entry point is restricted to the PoolManager by BaseHook's `onlyPoolManager`.
contract PactHook is BaseHook, IPactHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice The only address allowed to register a vault for a pool. Set at deployment.
    address public immutable registrar;

    /// @notice Authorized vault per pool. Set once, never changed.
    mapping(PoolId => address) public vaultOf;
    /// @notice Block number in which `startOfBlockPrice` was last recorded.
    mapping(PoolId => uint256) public lastObservedBlock;
    /// @inheritdoc IPactHook
    mapping(PoolId => uint256) public outOfRangeSince;
    /// @dev Raw recorded price; read it through `getStartOfBlockPrice`.
    mapping(PoolId => uint160) internal startOfBlockPrice;

    error NotRegistrar();
    error NotVault();
    error ZeroAddress();
    error WrongHook();
    error VaultAlreadyRegistered();
    error VaultPoolMismatch();
    error RangeNotActive();
    error InvalidRange();

    event VaultRegistered(PoolId indexed poolId, address indexed vault);
    event StartOfBlockPriceRecorded(PoolId indexed poolId, uint256 indexed blockNumber, uint160 sqrtPriceX96);
    event OutOfRangeStarted(PoolId indexed poolId, uint256 timestamp, int24 tick);
    event OutOfRangeEnded(PoolId indexed poolId, uint256 timestamp, int24 tick);

    constructor(IPoolManager _poolManager, address _registrar) BaseHook(_poolManager) {
        if (_registrar == address(0)) revert ZeroAddress();
        registrar = _registrar;
    }

    /// @inheritdoc BaseHook
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: true,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: false,
            afterSwapReturnDelta: false,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    // ------------------------------------------------------------------
    // Registry
    // ------------------------------------------------------------------

    /// @notice Authorizes `vault` as the only liquidity provider for `key`. Can be called once per pool.
    /// @dev Restricted to `registrar` so nobody can front-run registration with a fake vault.
    /// @param key The pool, which must use this hook.
    /// @param vault The PactVault for this pool. Its `poolId()` must match `key`.
    function registerVault(PoolKey calldata key, address vault) external {
        if (msg.sender != registrar) revert NotRegistrar();
        if (vault == address(0)) revert ZeroAddress();
        if (address(key.hooks) != address(this)) revert WrongHook();
        PoolId id = key.toId();
        if (vaultOf[id] != address(0)) revert VaultAlreadyRegistered();
        if (PoolId.unwrap(IPactVault(vault).poolId()) != PoolId.unwrap(id)) revert VaultPoolMismatch();
        vaultOf[id] = vault;
        emit VaultRegistered(id, vault);
    }

    // ------------------------------------------------------------------
    // Vault-only tracking updates
    // ------------------------------------------------------------------

    /// @inheritdoc IPactHook
    function onRangeChanged(PoolId poolId) external {
        if (msg.sender != vaultOf[poolId] || msg.sender == address(0)) revert NotVault();
        // New range: any previous episode is over; re-evaluate from scratch.
        outOfRangeSince[poolId] = 0;
        _updateRangeStatus(poolId, msg.sender);
    }

    /// @inheritdoc IPactHook
    function clearOutOfRange(PoolId poolId) external {
        if (msg.sender != vaultOf[poolId] || msg.sender == address(0)) revert NotVault();
        if (outOfRangeSince[poolId] != 0) {
            outOfRangeSince[poolId] = 0;
            (, int24 tick,,) = poolManager.getSlot0(poolId);
            emit OutOfRangeEnded(poolId, block.timestamp, tick);
        }
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @inheritdoc IPactHook
    /// @dev If no swap happened yet this block, the current price cannot have been moved within this block,
    ///      so the current price is returned.
    function getStartOfBlockPrice(PoolId poolId) external view returns (uint160 sqrtPriceX96) {
        if (lastObservedBlock[poolId] == block.number) return startOfBlockPrice[poolId];
        (sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
    }

    // ------------------------------------------------------------------
    // Hook callbacks
    // ------------------------------------------------------------------

    function _beforeAddLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata params, bytes calldata)
        internal
        view
        override
        returns (bytes4)
    {
        address vault = _requireVault(sender, key.toId());
        // Defense in depth: the vault may only add to its own active, mandate-compliant range.
        (int24 lower, int24 upper) = IPactVault(vault).activeRange();
        if (params.tickLower != lower || params.tickUpper != upper) revert RangeNotActive();
        (int24 minWidth, int24 maxWidth) = IPactVault(vault).widthLimits();
        int24 width = upper - lower;
        if (width < minWidth || width > maxWidth || lower % key.tickSpacing != 0 || upper % key.tickSpacing != 0) {
            revert InvalidRange();
        }
        return this.beforeAddLiquidity.selector;
    }

    /// @dev Also receives the vault's zero-delta "pokes" (v4 routes liquidityDelta <= 0 here).
    function _beforeRemoveLiquidity(address sender, PoolKey calldata key, ModifyLiquidityParams calldata, bytes calldata)
        internal
        view
        override
        returns (bytes4)
    {
        _requireVault(sender, key.toId());
        return this.beforeRemoveLiquidity.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        if (lastObservedBlock[id] != block.number) {
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
            startOfBlockPrice[id] = sqrtPriceX96;
            lastObservedBlock[id] = block.number;
            emit StartOfBlockPriceRecorded(id, block.number, sqrtPriceX96);
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    function _afterSwap(address, PoolKey calldata key, SwapParams calldata, BalanceDelta, bytes calldata)
        internal
        override
        returns (bytes4, int128)
    {
        PoolId id = key.toId();
        address vault = vaultOf[id];
        if (vault != address(0)) _updateRangeStatus(id, vault);
        return (this.afterSwap.selector, 0);
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _requireVault(address sender, PoolId id) internal view returns (address vault) {
        vault = vaultOf[id];
        if (vault == address(0) || sender != vault) revert NotVault();
    }

    /// @dev A position is active when tickLower <= tick < tickUpper (same rule as the v4 pool).
    function _updateRangeStatus(PoolId id, address vault) internal {
        (int24 lower, int24 upper) = IPactVault(vault).activeRange();
        (, int24 tick,,) = poolManager.getSlot0(id);
        bool inRange = tick >= lower && tick < upper;
        uint256 since = outOfRangeSince[id];
        if (!inRange && since == 0) {
            outOfRangeSince[id] = block.timestamp;
            emit OutOfRangeStarted(id, block.timestamp, tick);
        } else if (inRange && since != 0) {
            outOfRangeSince[id] = 0;
            emit OutOfRangeEnded(id, block.timestamp, tick);
        }
    }
}
