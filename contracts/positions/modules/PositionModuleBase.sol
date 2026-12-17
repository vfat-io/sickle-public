// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IPositionModule } from "contracts/interfaces/IPositionModule.sol";
import {
    Log,
    PositionLink,
    Step
} from "contracts/structs/PositionModuleStructs.sol";

/// @dev The legacy typed registries expose their factory.
interface IFactoryBound {
    function factory() external view returns (SickleFactory);
}

/// @notice Shared immutables and helpers for position modules. A module has
/// no storage; everything here is immutable.
abstract contract PositionModuleBase is IPositionModule {
    bytes32 public immutable override KIND;
    SickleFactory public immutable override factory;
    ConnectorRegistry public immutable override connectorRegistry;
    address public immutable override feeStrategy;

    error Unsupported();
    error InvalidPosition();
    error InvalidConfiguration();

    constructor(
        bytes32 kind,
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        address feeStrategy_
    ) {
        if (feeStrategy_ == address(0)) revert InvalidConfiguration();
        KIND = kind;
        factory = factory_;
        connectorRegistry = connectorRegistry_;
        feeStrategy = feeStrategy_;
    }

    /* Defaults a kind overrides when it supports the feature */

    function legacyLink(
        Sickle,
        bytes calldata
    ) external view virtual override returns (bool, PositionLink memory l) {
        return (false, l);
    }

    function legacyExitDelay(
        Sickle,
        bytes calldata
    ) external view virtual override returns (bool, uint8) {
        return (false, 0);
    }

    /// @dev A legacy typed registry of another factory would read every
    /// opt-in and exit delay as absent.
    function _checkLegacy(
        SickleFactory factory_,
        address registry
    ) internal view {
        if (
            registry.code.length == 0
                || IFactoryBound(registry).factory() != factory_
        ) revert InvalidConfiguration();
    }

    /* Leg builders */

    function _connector(
        address target
    ) internal view returns (address) {
        return connectorRegistry.connectorOf(target);
    }

    function _one(
        Step memory step
    ) internal pure returns (Step[] memory steps) {
        steps = new Step[](1);
        steps[0] = step;
    }

    function _log(
        bytes32 signature,
        Sickle sickle,
        bytes32 topic2,
        bytes32 topic3,
        bytes memory data
    ) internal pure returns (Log memory l) {
        l.topics = new bytes32[](4);
        l.topics[0] = signature;
        l.topics[1] = bytes32(uint256(uint160(address(sickle))));
        l.topics[2] = topic2;
        l.topics[3] = topic3;
        l.data = data;
    }

    function _oneLog(
        Log memory l
    ) internal pure returns (Log[] memory logs) {
        logs = new Log[](1);
        logs[0] = l;
    }

    function _addr(
        address a
    ) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(a)));
    }
}
