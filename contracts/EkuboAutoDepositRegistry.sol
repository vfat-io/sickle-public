// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import { IEkuboDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import {
    DepositBudget,
    EkuboDepositTarget
} from "contracts/structs/AutoDepositOrderStructs.sol";

import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EntryBounds } from "contracts/structs/AutoDepositStructs.sol";

import {
    EkuboIncrease,
    EkuboPosition
} from "contracts/structs/EkuboStructs.sol";

import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";

import { AutoDepositRegistryBase } from "contracts/AutoDepositRegistryBase.sol";

/// @notice Owner-fixed budgets, targets and automation settings.
contract EkuboAutoDepositRegistry is AutoDepositRegistryBase {
    using EkuboPositionLib for EkuboPosition;
    mapping(uint256 => EkuboDepositTarget) private ekuboTargets;
    mapping(uint256 => EkuboSettings) private ekuboConfigs;
    constructor(
        SickleFactory factory_,
        Automation automation_,
        ConnectorRegistry connectors_
    ) AutoDepositRegistryBase(factory_, automation_, connectors_) { }
    event OrderCreated(
        uint256 indexed id,
        address indexed owner,
        Sickle indexed sickle,
        bytes4 selector,
        uint64 deadline,
        DepositBudget budget,
        EkuboDepositTarget target,
        EkuboSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        EkuboDepositTarget calldata target,
        EkuboSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        if (
            budget.bounds.trigger < EkuboPositionLib.MIN_TICK
                || budget.bounds.trigger > EkuboPositionLib.MAX_TICK
        ) revert InvalidOrder();
        id = _createOrder(
            IEkuboDeposit.depositFor.selector, deadline, budget, 1, false
        );
        ekuboTargets[id] = target;
        ekuboConfigs[id] = settings;
        emit OrderCreated(
            id,
            msg.sender,
            orders[id].sickle,
            orders[id].selector,
            deadline,
            budget,
            target,
            settings
        );
    }

    function getEkuboTarget(
        uint256 id
    ) external view returns (EkuboDepositTarget memory) {
        return ekuboTargets[id];
    }

    function getEkuboSettings(
        uint256 id
    ) external view returns (EkuboSettings memory) {
        return ekuboConfigs[id];
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        EkuboIncrease calldata p
    )
        external
        returns (
            uint256 outputBefore,
            EkuboSettings memory settings,
            address[] memory sweeps
        )
    {
        _consume(
            sickle,
            id,
            IEkuboDeposit.depositFor.selector,
            p.tokensIn,
            p.amountsIn
        );
        EkuboDepositTarget storage t = ekuboTargets[id];
        if (
            keccak256(abi.encode(p.zap.addLiquidityParams.position))
                    != keccak256(abi.encode(t.position))
                || p.zap.addLiquidityParams.salt != t.salt
        ) revert InvalidEntry();
        _ekuboTrigger(t.position, budgets[id].bounds);
        EkuboPosition memory target = _ekuboTarget(sickle, t);
        outputBefore = target.liquidity();
        settings = ekuboConfigs[id];
        sweeps = budgets[id].sweepTokens;
    }

    function afterDeposit(
        uint256 id,
        uint256 outputBefore,
        uint256 resultId
    ) external {
        Order storage o = _executing(id);
        EkuboPosition memory target = _ekuboTarget(o.sickle, ekuboTargets[id]);
        if (target.tokenId != resultId) revert InvalidEntry();
        _checkEntryOutput(outputBefore, target.liquidity(), budgets[id].bounds);
        _settle(id, o, resultId);
    }

    function _ekuboTarget(
        Sickle sickle,
        EkuboDepositTarget storage t
    ) private view returns (EkuboPosition memory target) {
        target = t.position;
        if (target.tokenId == 0) {
            target.tokenId = target.positions.saltToId(address(sickle), t.salt);
        }
    }

    function _ekuboTrigger(
        EkuboPosition memory position,
        EntryBounds storage bounds
    ) private view {
        (, int32 tick,) = IEkuboConnector(
                connectorRegistry.connectorOf(address(position.positions))
            ).poolState(position.poolKey);
        _checkTrigger(tick, bounds);
    }
}
