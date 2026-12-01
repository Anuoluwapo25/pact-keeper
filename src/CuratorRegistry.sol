// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {ICuratorRegistry} from "./interfaces/ICuratorRegistry.sol";

/// @title CuratorRegistry
/// @notice Curator sign-up and a public record of what each curator has done.
///
///         Two kinds of data, kept apart on purpose:
///         - `Profile` is **self-reported** (name, a metadata URI describing strategies). Nothing checks it.
///         - `Stats` and the vault list are **written only by PactManagers that PactFactory created**, as a side
///           effect of on-chain actions (rebalances, proposals, approvals, slashes). They are evidence, not a score.
///
///         There is deliberately no reputation score and no performance number here: returns depend on market
///         conditions and must be computed from vault data by whoever reads them, with that caveat.
contract CuratorRegistry is ICuratorRegistry {
    struct Profile {
        string name;
        string metadataURI; // self-reported: strategies, supported pools, contact
        uint64 registeredAt;
    }

    struct Stats {
        uint32 vaultsJoined;
        uint32 activeVaults;
        uint32 rebalances; // executed rebalances proposed (or performed) by this curator
        uint32 proposals;
        uint32 approvals;
        uint32 slashes;
        uint64 lastActionAt;
        uint256 totalSlashed; // in each vault's bond token units; tokens may differ across vaults
    }

    /// @notice The factory, which is the only address that can authorize managers. Set once by the deployer.
    address public factory;
    address public immutable deployer;

    mapping(address => Profile) internal _profiles;
    mapping(address => Stats) internal _stats;
    mapping(address => address[]) internal _vaultsOf;
    /// @dev curator => vault => listed in `_vaultsOf`, so recording a join costs the same however many vaults a
    ///      curator has joined.
    mapping(address => mapping(address => bool)) internal _joined;
    mapping(address => bool) public isManager;
    address[] internal _curators;

    error NotDeployer();
    error FactoryAlreadySet();
    error NotFactory();
    error NotManager();
    error AlreadyRegistered();
    error NotRegistered();
    error EmptyName();

    event CuratorRegistered(address indexed curator, string name, string metadataURI);
    event ProfileUpdated(address indexed curator, string name, string metadataURI);
    event ManagerAuthorized(address indexed manager);

    constructor() {
        deployer = msg.sender;
    }

    function setFactory(address factory_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (factory != address(0)) revert FactoryAlreadySet();
        factory = factory_;
    }

    function authorizeManager(address manager) external {
        if (msg.sender != factory) revert NotFactory();
        isManager[manager] = true;
        emit ManagerAuthorized(manager);
    }

    modifier onlyManager() {
        if (!isManager[msg.sender]) revert NotManager();
        _;
    }

    // ------------------------------------------------------------------
    // Self-reported profile
    // ------------------------------------------------------------------

    function register(string calldata name, string calldata metadataURI) external {
        if (_profiles[msg.sender].registeredAt != 0) revert AlreadyRegistered();
        if (bytes(name).length == 0) revert EmptyName();
        _profiles[msg.sender] = Profile(name, metadataURI, uint64(block.timestamp));
        _curators.push(msg.sender);
        emit CuratorRegistered(msg.sender, name, metadataURI);
    }

    function updateProfile(string calldata name, string calldata metadataURI) external {
        Profile storage p = _profiles[msg.sender];
        if (p.registeredAt == 0) revert NotRegistered();
        if (bytes(name).length == 0) revert EmptyName();
        p.name = name;
        p.metadataURI = metadataURI;
        emit ProfileUpdated(msg.sender, name, metadataURI);
    }

    // ------------------------------------------------------------------
    // On-chain record (factory-created managers only)
    // ------------------------------------------------------------------

    function recordJoined(address curator, address vault) external onlyManager {
        Stats storage s = _stats[curator];
        if (!_joined[curator][vault]) {
            _joined[curator][vault] = true;
            _vaultsOf[curator].push(vault);
            ++s.vaultsJoined;
        }
        ++s.activeVaults;
    }

    function recordLeft(address curator, address) external onlyManager {
        Stats storage s = _stats[curator];
        if (s.activeVaults > 0) --s.activeVaults;
    }

    function recordRebalance(address curator) external onlyManager {
        Stats storage s = _stats[curator];
        ++s.rebalances;
        s.lastActionAt = uint64(block.timestamp);
    }

    function recordProposal(address curator) external onlyManager {
        Stats storage s = _stats[curator];
        ++s.proposals;
        s.lastActionAt = uint64(block.timestamp);
    }

    function recordApproval(address curator) external onlyManager {
        Stats storage s = _stats[curator];
        ++s.approvals;
        s.lastActionAt = uint64(block.timestamp);
    }

    function recordSlash(address curator, uint256 amount) external onlyManager {
        Stats storage s = _stats[curator];
        ++s.slashes;
        s.totalSlashed += amount;
    }

    // ------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------

    function isRegistered(address curator) external view returns (bool) {
        return _profiles[curator].registeredAt != 0;
    }

    function profile(address curator) external view returns (Profile memory) {
        return _profiles[curator];
    }

    function stats(address curator) external view returns (Stats memory) {
        return _stats[curator];
    }

    function vaultsOf(address curator) external view returns (address[] memory) {
        return _vaultsOf[curator];
    }

    function curatorCount() external view returns (uint256) {
        return _curators.length;
    }

    function allCurators() external view returns (address[] memory) {
        return _curators;
    }
}
