// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The CuratorRegistry functions PactManager calls.
interface ICuratorRegistry {
    function isRegistered(address curator) external view returns (bool);
    function recordJoined(address curator, address vault) external;
    function recordLeft(address curator, address vault) external;
    function recordRebalance(address curator) external;
    function recordProposal(address curator) external;
    function recordApproval(address curator) external;
    function recordSlash(address curator, uint256 amount) external;
}
