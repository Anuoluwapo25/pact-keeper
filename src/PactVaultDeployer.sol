// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PactVault} from "./PactVault.sol";
import {Mandate} from "./interfaces/IPactVault.sol";

/// @notice Holds PactVault's creation code so PactFactory stays under the 24 KB contract-size limit.
/// @dev External library function: deployed once and called by the factory via DELEGATECALL, so the vault is
///      created by (and its CREATE address derives from) the factory.
library PactVaultDeployer {
    function deploy(
        IPoolManager poolManager,
        Mandate memory m,
        int24 initialTickLower,
        int24 initialTickUpper,
        string memory name,
        string memory symbol
    ) external returns (address) {
        return address(new PactVault(poolManager, m, initialTickLower, initialTickUpper, name, symbol));
    }
}
