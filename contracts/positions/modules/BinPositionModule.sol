// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    ExitDelaySettingsRegistry
} from "contracts/ExitDelaySettingsRegistry.sol";
import { BinFarmStrategy } from "contracts/strategies/BinFarmStrategy.sol";
import { BinPosition } from "contracts/structs/BinFarmStrategyStructs.sol";
import { BinKey } from "contracts/structs/BinSettingsStructs.sol";
import {
    CompoundPlan,
    Log,
    Step
} from "contracts/structs/PositionModuleStructs.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";
import {
    PositionModuleBase
} from "contracts/positions/modules/PositionModuleBase.sol";

/// @notice Bin position identity and legacy exit delays for the policy
/// registry.
contract BinPositionModule is PositionModuleBase {
    ExitDelaySettingsRegistry public immutable legacyExitDelays;

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        BinFarmStrategy farmStrategy,
        ExitDelaySettingsRegistry legacyExitDelays_
    )
        PositionModuleBase(
            PositionKinds.BIN,
            factory_,
            connectorRegistry_,
            address(farmStrategy)
        )
    {
        _checkLegacy(factory_, address(legacyExitDelays_));
        legacyExitDelays = legacyExitDelays_;
    }

    function destinationNeedsLink() external pure override returns (bool) {
        return true;
    }

    function settingsKey(
        bytes calldata position
    ) external pure override returns (bytes32, bytes32) {
        BinPosition memory p = _decode(position);
        return (
            PositionKinds.BIN_NS,
            keccak256(
                abi.encode(p.lbPair, p.farm.stakingContract, p.farm.poolIndex)
            )
        );
    }

    /* Not offered for multi-compound */

    function targetIdOf(
        Sickle,
        bytes calldata
    ) external pure override returns (bytes32) {
        revert Unsupported();
    }

    function sourceBinding(
        bytes calldata,
        bytes calldata
    ) external pure override returns (bytes32) {
        revert Unsupported();
    }

    function checkSource(
        Sickle,
        bytes calldata,
        bytes32,
        bytes calldata
    ) external pure override {
        revert Unsupported();
    }

    function checkDestination(
        Sickle,
        bytes calldata,
        bytes calldata
    ) external pure override {
        revert Unsupported();
    }

    function compoundLabel(
        bytes calldata
    ) external pure override returns (address, uint256) {
        revert Unsupported();
    }

    function planClaim(
        Sickle,
        bytes calldata,
        bytes calldata,
        bool,
        address,
        uint256
    ) external pure override returns (Step[] memory, Log[] memory) {
        revert Unsupported();
    }

    function planCompoundInto(
        Sickle,
        bytes calldata,
        bytes calldata
    ) external pure override returns (CompoundPlan memory) {
        revert Unsupported();
    }

    function legacyExitDelay(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bool, uint8) {
        BinPosition memory p = _decode(position);
        return (
            true,
            legacyExitDelays.getBinExitDelay(
                BinKey(
                    sickle, p.lbPair, p.farm.stakingContract, p.farm.poolIndex
                )
            )
        );
    }

    function _decode(
        bytes calldata position
    ) private pure returns (BinPosition memory p) {
        p = abi.decode(position, (BinPosition));
        if (address(p.lbPair) == address(0)) revert InvalidPosition();
    }
}
