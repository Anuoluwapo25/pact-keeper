// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @notice The PactManager functions PactVault calls.
interface IPactManager {
    /// @notice Whether new deposits are accepted: the hook still tracks the vault (it was not pruned), every active
    ///         curator is bonded, and none is suspended or slashable.
    function depositsOpen() external view returns (bool);

    /// @notice Pays the seat tax accrued so far to the vault's current LPs. Does nothing without a seat market.
    function settleSeatTax() external;
}
