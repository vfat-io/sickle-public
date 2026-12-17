// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { ICustomConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    StakeDaoCurveVaultConnectorBase
} from "contracts/connectors/stakedao/StakeDaoCurveVaultConnectorBase.sol";

/// @notice Resolves Stake DAO V2 Curve reward vaults to their farm connector.
/// @dev Vault validation lives in the connector, so routing and every
/// deposit, withdraw and claim check the same ProtocolController lookup. Any
/// vault the factory creates later resolves with no admin transaction.
///
/// The connector is the Ethereum `StakeDaoCurveVaultConnector` or the L2
/// `StakeDaoCurveSidechainVaultConnector`; both share the base's `isVault`.
/// The constructor and `vaultConnector()` ABI is a plain address either way.
contract StakeDaoCurveRegistry is ICustomConnectorRegistry {
    StakeDaoCurveVaultConnectorBase public immutable vaultConnector;

    constructor(
        StakeDaoCurveVaultConnectorBase vaultConnector_
    ) {
        vaultConnector = vaultConnector_;
    }

    function connectorOf(
        address target
    ) external view override returns (address) {
        if (vaultConnector.isVault(target)) {
            return address(vaultConnector);
        }
        return address(0);
    }
}
