// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { BinAutoDepositRegistry } from "contracts/BinAutoDepositRegistry.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";

/// @notice Bin AutoDeposit orders with minimum output in per-bin Q128
/// liquidity. @dev A separate registry keeps the original share-denominated
/// orders and
/// their history at their original address. Its strategy supplies liquidity
/// instead of shares to afterDeposit.
contract BinAutoDepositRegistryV2 is BinAutoDepositRegistry {
    uint256 public constant ORDER_VERSION = 2;

    constructor(
        SickleFactory factory,
        Automation automation,
        ConnectorRegistry connectors
    ) BinAutoDepositRegistry(factory, automation, connectors) { }
}
