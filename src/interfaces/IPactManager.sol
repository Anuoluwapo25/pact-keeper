// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The PactManager functions PactVault calls.
interface IPactManager {
    /// @notice Whether new deposits are accepted: every active curator is bonded and none is suspended.
    function depositsOpen() external view returns (bool);
}
