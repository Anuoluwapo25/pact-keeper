// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Clones} from "@openzeppelin/contracts/proxy/Clones.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {PactVault} from "./PactVault.sol";
import {PactVaultDeployer} from "./PactVaultDeployer.sol";
import {PactHook} from "./PactHook.sol";
import {PactManager} from "./PactManager.sol";
import {CuratorRegistry} from "./CuratorRegistry.sol";
import {Mandate} from "./interfaces/IPactVault.sol";
import {IPactVault} from "./interfaces/IPactVault.sol";
import {IPactHook} from "./interfaces/IPactHook.sol";
import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";

/// @title PactFactory
/// @notice Lets any LP create a Pact vault with their own mandate, management mode and curators, in one
///         transaction: it deploys the vault and a PactManager clone, wires them together, registers the vault
///         with PactHook (the factory is the hook's only registrar) and authorizes the manager to write curator
///         records. The caller becomes the vault owner.
contract PactFactory {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using LPFeeLibrary for uint24;

    struct CreateParams {
        PoolKey key; // must use `hook` and a static LP fee; created with `initializePool` if it doesn't exist yet
        int24 minWidthTicks;
        int24 maxWidthTicks;
        uint32 minRebalanceInterval;
        uint16 maxPriceDeviationBps;
        uint32 maxOutOfRangeDuration;
        uint16 maxSwapSlippageBps; // 0 = the vault never swaps
        uint16 minDeployedBps; // 0 = no minimum
        uint16 maxExposureBps; // 10_000 = the whole vault may be deployed
        int24 initialTickLower;
        int24 initialTickUpper;
        PactManager.Config management;
        address[] curators;
        string name;
        string symbol;
    }

    struct VaultRecord {
        address vault;
        address manager;
        address owner;
        uint64 createdAt;
    }

    /// @notice A vault that never received a deposit can be pruned after this long, freeing its pool slot.
    uint256 public constant PRUNE_AFTER = 1 days;

    IPoolManager public immutable poolManager;
    CuratorRegistry public immutable registry;
    address public immutable managerImplementation;
    address public immutable deployer;
    PactHook public hook;

    VaultRecord[] internal _vaults;
    mapping(address => uint256) public indexOf; // vault => index + 1

    error NotDeployer();
    error HookAlreadySet();
    error HookNotSet();
    error WrongHook();
    error UnknownVault();
    error CannotPrune();
    error DynamicFeeNotSupported();

    event VaultCreated(
        address indexed vault, address indexed manager, address indexed owner, PoolId poolId, PactManager.Mode mode
    );
    event VaultPruned(address indexed vault);

    constructor(IPoolManager poolManager_, CuratorRegistry registry_, address managerImplementation_) {
        poolManager = poolManager_;
        registry = registry_;
        managerImplementation = managerImplementation_;
        deployer = msg.sender;
    }

    /// @notice One-time wiring. The hook is deployed after the factory because its address is mined with the
    ///         factory as constructor argument (the registrar).
    function setHook(PactHook hook_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (address(hook) != address(0)) revert HookAlreadySet();
        hook = hook_;
    }

    /// @notice Creates a Pact pool (a v4 pool using the Pact hook) if it doesn't exist yet.
    /// @dev Static LP fees only: the hook never sets an LP fee, so a dynamic-fee pool would charge none.
    function initializePool(PoolKey calldata key, uint160 sqrtPriceX96) external returns (bool created) {
        if (address(key.hooks) != address(hook) || address(hook) == address(0)) revert WrongHook();
        if (key.fee.isDynamicFee()) revert DynamicFeeNotSupported();
        (uint160 current,,,) = poolManager.getSlot0(key.toId());
        if (current != 0) return false;
        poolManager.initialize(key, sqrtPriceX96);
        return true;
    }

    /// @notice Deploys a vault + manager for `p`. The caller becomes the vault owner.
    function createVault(CreateParams calldata p) external returns (address vault, address manager) {
        if (address(hook) == address(0)) revert HookNotSet();
        if (address(p.key.hooks) != address(hook)) revert WrongHook();
        if (p.key.fee.isDynamicFee()) revert DynamicFeeNotSupported();

        manager = Clones.clone(managerImplementation);
        vault = PactVaultDeployer.deploy(
            poolManager,
            Mandate({
                poolKey: p.key,
                manager: manager,
                minWidthTicks: p.minWidthTicks,
                maxWidthTicks: p.maxWidthTicks,
                minRebalanceInterval: p.minRebalanceInterval,
                maxPriceDeviationBps: p.maxPriceDeviationBps,
                maxOutOfRangeDuration: p.maxOutOfRangeDuration,
                maxSwapSlippageBps: p.maxSwapSlippageBps,
                minDeployedBps: p.minDeployedBps,
                maxExposureBps: p.maxExposureBps
            }),
            p.initialTickLower,
            p.initialTickUpper,
            p.name,
            p.symbol
        );

        registry.authorizeManager(manager);
        Currency bondCurrency = p.management.bondIsCurrency0 ? p.key.currency0 : p.key.currency1;
        PactManager(manager)
            .initialize(
                IPactVault(vault),
                IPactHook(address(hook)),
                ICuratorRegistry(address(registry)),
                IERC20(Currency.unwrap(bondCurrency)),
                msg.sender,
                p.management,
                p.curators
            );
        hook.registerVault(p.key, vault);

        _vaults.push(VaultRecord(vault, manager, msg.sender, uint64(block.timestamp)));
        indexOf[vault] = _vaults.length;
        emit VaultCreated(vault, manager, msg.sender, p.key.toId(), p.management.mode);
    }

    /// @notice Frees the pool slot of a vault that never received a deposit, `PRUNE_AFTER` after creation.
    ///         Stops anyone from filling a pool's vault slots with empty vaults. Callable by anyone. The hook stops
    ///         tracking the pruned vault, so its manager reports deposits closed from then on.
    function pruneVault(address vault) external {
        uint256 i = indexOf[vault];
        if (i == 0) revert UnknownVault();
        VaultRecord storage r = _vaults[i - 1];
        if (PactVault(vault).totalSupply() != 0 || block.timestamp < r.createdAt + PRUNE_AFTER) revert CannotPrune();
        hook.unregisterVault(vault);
        emit VaultPruned(vault);
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function vaultCount() external view returns (uint256) {
        return _vaults.length;
    }

    function vaultAt(uint256 i) external view returns (VaultRecord memory) {
        return _vaults[i];
    }

    function allVaults() external view returns (VaultRecord[] memory) {
        return _vaults;
    }
}
