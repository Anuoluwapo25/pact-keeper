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
/// @notice Uniswap v4 hook for PactLiquidity. Pact pools are open to every LP; the hook adds curation on top for
///         the Pact vaults in them. It (1) keeps each vault's liquidity in its active, mandate-compliant range,
///         (2) records the pool price at the start of each block, (3) runs a per-vault out-of-range clock so negligent
///         curators can be slashed, and (4) measures each vault's uptime (time in range), an objective performance
///         record no curator can fake.
/// @dev Several vaults can share a pool (each holds its own v4 position, keyed by the vault's address), up to
///      MAX_VAULTS_PER_POOL so the work done in afterSwap stays bounded. Each vault's range and clock are kept here
///      in one storage slot, so afterSwap makes no external calls. Every IHooks entry point is restricted to the
///      PoolManager by BaseHook's `onlyPoolManager`.
contract PactHook is BaseHook, IPactHook {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice Upper bound on vaults per pool. Bounds the gas afterSwap adds to every swap.
    uint256 public constant MAX_VAULTS_PER_POOL = 8;

    /// @notice The only address allowed to register and unregister vaults (the PactFactory). Set at deployment.
    address public immutable registrar;

    /// @notice A vault's tracked state, packed in one slot.
    struct VaultState {
        bool registered;
        int24 tickLower;
        int24 tickUpper;
        int24 minWidthTicks;
        int24 maxWidthTicks;
        uint64 outOfRangeSince; // 0 while in range
    }

    /// @notice Performance record per vault, measured by the hook. Written only when a vault enters or leaves its
    ///         range (not on every swap), so it adds no storage writes to swaps that don't change a vault's status.
    struct VaultStats {
        uint64 registeredAt;
        uint64 inRangeSeconds; // closed in-range periods
        uint64 inRangeSince; // start of the current in-range period (meaningful while outOfRangeSince == 0)
    }

    /// @notice A pool's price at the start of a block and that block's number, packed in one slot.
    struct BlockPrice {
        uint160 sqrtPriceX96;
        uint96 blockNumber;
    }

    /// @notice Tracked state per registered vault.
    mapping(address => VaultState) public vaultState;
    /// @notice Hook-measured performance per vault. Read it through `uptime`.
    mapping(address => VaultStats) public vaultStats;
    /// @notice The pool each registered vault belongs to.
    mapping(address => PoolId) public poolOfVault;
    /// @dev Registered vaults per pool.
    mapping(PoolId => address[]) internal _vaults;
    /// @dev Last recorded start-of-block price per pool; read it through `getStartOfBlockPrice` and
    ///      `lastObservedBlock`.
    mapping(PoolId => BlockPrice) internal _blockPrice;

    error NotRegistrar();
    error NotVault();
    error ZeroAddress();
    error WrongHook();
    error PoolNotInitialized();
    error VaultAlreadyRegistered();
    error VaultNotRegistered();
    error VaultPoolMismatch();
    error TooManyVaults();
    error VaultNotEmpty();
    error RangeNotActive();
    error InvalidRange();

    event VaultRegistered(PoolId indexed poolId, address indexed vault);
    event VaultUnregistered(PoolId indexed poolId, address indexed vault);
    event StartOfBlockPriceRecorded(PoolId indexed poolId, uint256 indexed blockNumber, uint160 sqrtPriceX96);
    event RangeChanged(address indexed vault, int24 tickLower, int24 tickUpper);
    event OutOfRangeStarted(PoolId indexed poolId, address indexed vault, uint256 timestamp, int24 tick);
    event OutOfRangeEnded(PoolId indexed poolId, address indexed vault, uint256 timestamp, int24 tick);

    constructor(IPoolManager _poolManager, address _registrar) BaseHook(_poolManager) {
        if (_registrar == address(0)) revert ZeroAddress();
        registrar = _registrar;
    }

    /// @inheritdoc BaseHook
    /// @dev Removals need no callback: v4 positions are keyed by their owner, so nobody can touch a vault's position
    ///      except the vault itself.
    function getHookPermissions() public pure override returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: false,
            afterInitialize: false,
            beforeAddLiquidity: true,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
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
    // Registry (registrar only)
    // ------------------------------------------------------------------

    /// @notice Authorizes `vault` to provide liquidity to `key`. A vault is registered once and for one pool.
    /// @dev Restricted to `registrar` so nobody can register a fake vault. The vault's range and width limits are
    ///      copied here so the swap path never calls out to vaults.
    function registerVault(PoolKey calldata key, address vault) external {
        if (msg.sender != registrar) revert NotRegistrar();
        if (vault == address(0)) revert ZeroAddress();
        if (address(key.hooks) != address(this)) revert WrongHook();
        PoolId id = key.toId();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
        if (sqrtPriceX96 == 0) revert PoolNotInitialized();
        if (vaultState[vault].registered) revert VaultAlreadyRegistered();
        if (PoolId.unwrap(IPactVault(vault).poolId()) != PoolId.unwrap(id)) revert VaultPoolMismatch();
        if (_vaults[id].length >= MAX_VAULTS_PER_POOL) revert TooManyVaults();

        (int24 lower, int24 upper) = IPactVault(vault).activeRange();
        (int24 minWidth, int24 maxWidth) = IPactVault(vault).widthLimits();
        vaultState[vault] = VaultState(true, lower, upper, minWidth, maxWidth, 0);
        vaultStats[vault] = VaultStats(uint64(block.timestamp), 0, uint64(block.timestamp));
        poolOfVault[vault] = id;
        _vaults[id].push(vault);
        emit VaultRegistered(id, vault);
        _updateRangeStatus(id, vault, _currentTick(id));
    }

    /// @notice Frees the pool slot of a vault that never held liquidity. Registrar only.
    function unregisterVault(address vault) external {
        if (msg.sender != registrar) revert NotRegistrar();
        if (!vaultState[vault].registered) revert VaultNotRegistered();
        PoolId id = poolOfVault[vault];
        VaultState memory v = vaultState[vault];
        (uint128 liquidity,,) = poolManager.getPositionInfo(id, vault, v.tickLower, v.tickUpper, bytes32(0));
        if (liquidity != 0) revert VaultNotEmpty();

        address[] storage list = _vaults[id];
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == vault) {
                list[i] = list[list.length - 1];
                list.pop();
                break;
            }
        }
        delete vaultState[vault];
        delete vaultStats[vault];
        poolOfVault[vault] = PoolId.wrap(bytes32(0));
        emit VaultUnregistered(id, vault);
    }

    // ------------------------------------------------------------------
    // Vault-only tracking updates
    // ------------------------------------------------------------------

    /// @inheritdoc IPactHook
    function onRangeChanged(int24 tickLower, int24 tickUpper) external {
        VaultState storage v = vaultState[msg.sender];
        if (!v.registered) revert NotVault();
        v.tickLower = tickLower;
        v.tickUpper = tickUpper;
        emit RangeChanged(msg.sender, tickLower, tickUpper);
        // New range: any previous episode is over; re-evaluate from scratch.
        PoolId id = poolOfVault[msg.sender];
        int24 tick = _currentTick(id);
        if (v.outOfRangeSince != 0) {
            v.outOfRangeSince = 0;
            vaultStats[msg.sender].inRangeSince = uint64(block.timestamp);
            emit OutOfRangeEnded(id, msg.sender, block.timestamp, tick);
        }
        _updateRangeStatus(id, msg.sender, tick);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    /// @inheritdoc IPactHook
    /// @dev If no swap happened yet this block, the current price cannot have been moved within this block,
    ///      so the current price is returned.
    function getStartOfBlockPrice(PoolId poolId) external view returns (uint160 sqrtPriceX96) {
        BlockPrice memory p = _blockPrice[poolId];
        if (p.blockNumber == block.number) return p.sqrtPriceX96;
        (sqrtPriceX96,,,) = poolManager.getSlot0(poolId);
    }

    /// @notice Block number in which the pool's start-of-block price was last recorded.
    function lastObservedBlock(PoolId poolId) external view returns (uint256) {
        return _blockPrice[poolId].blockNumber;
    }

    /// @inheritdoc IPactHook
    function outOfRangeSince(address vault) external view returns (uint256) {
        return vaultState[vault].outOfRangeSince;
    }

    /// @notice Seconds `vault` has spent in range, and seconds since it was registered. Their ratio is the vault's
    ///         uptime: an objective, hook-measured record of how well its curators kept the position active.
    function uptime(address vault) external view returns (uint256 inRangeSeconds, uint256 totalSeconds) {
        VaultStats memory st = vaultStats[vault];
        if (st.registeredAt == 0) return (0, 0);
        inRangeSeconds = st.inRangeSeconds;
        if (vaultState[vault].outOfRangeSince == 0) inRangeSeconds += block.timestamp - st.inRangeSince;
        totalSeconds = block.timestamp - st.registeredAt;
    }

    /// @notice All vaults registered for a pool.
    function vaultsOf(PoolId poolId) external view returns (address[] memory) {
        return _vaults[poolId];
    }

    // ------------------------------------------------------------------
    // Hook callbacks
    // ------------------------------------------------------------------

    function _beforeAddLiquidity(
        address sender,
        PoolKey calldata key,
        ModifyLiquidityParams calldata params,
        bytes calldata
    ) internal view override returns (bytes4) {
        VaultState memory v = vaultState[sender];
        // Pact pools are open: anyone can provide liquidity. Pact vaults are additionally bound by their mandate:
        // a vault may only add to its own active, mandate-compliant range.
        if (!v.registered || PoolId.unwrap(poolOfVault[sender]) != PoolId.unwrap(key.toId())) {
            return this.beforeAddLiquidity.selector;
        }
        if (params.tickLower != v.tickLower || params.tickUpper != v.tickUpper) revert RangeNotActive();
        int24 width = v.tickUpper - v.tickLower;
        if (
            width < v.minWidthTicks || width > v.maxWidthTicks || v.tickLower % key.tickSpacing != 0
                || v.tickUpper % key.tickSpacing != 0
        ) revert InvalidRange();
        return this.beforeAddLiquidity.selector;
    }

    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        if (_blockPrice[id].blockNumber != block.number) {
            (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(id);
            _blockPrice[id] = BlockPrice(sqrtPriceX96, uint96(block.number));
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
        address[] storage list = _vaults[id];
        uint256 n = list.length;
        if (n != 0) {
            int24 tick = _currentTick(id);
            for (uint256 i; i < n; ++i) {
                _updateRangeStatus(id, list[i], tick);
            }
        }
        return (this.afterSwap.selector, 0);
    }

    // ------------------------------------------------------------------
    // Internal
    // ------------------------------------------------------------------

    function _currentTick(PoolId id) internal view returns (int24 tick) {
        (, tick,,) = poolManager.getSlot0(id);
    }

    /// @dev A position is active when tickLower <= tick < tickUpper (same rule as the v4 pool).
    function _updateRangeStatus(PoolId id, address vault, int24 tick) internal {
        VaultState storage v = vaultState[vault];
        bool inRange = tick >= v.tickLower && tick < v.tickUpper;
        uint64 since = v.outOfRangeSince;
        if (!inRange && since == 0) {
            v.outOfRangeSince = uint64(block.timestamp);
            VaultStats storage st = vaultStats[vault];
            st.inRangeSeconds += uint64(block.timestamp) - st.inRangeSince;
            emit OutOfRangeStarted(id, vault, block.timestamp, tick);
        } else if (inRange && since != 0) {
            v.outOfRangeSince = 0;
            vaultStats[vault].inRangeSince = uint64(block.timestamp);
            emit OutOfRangeEnded(id, vault, block.timestamp, tick);
        }
    }
}
