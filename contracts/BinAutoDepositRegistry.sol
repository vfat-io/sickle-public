// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import { IBinDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import {
    DepositBudget,
    BinDepositTarget
} from "contracts/structs/AutoDepositOrderStructs.sol";

import { BinSettings } from "contracts/structs/BinSettingsStructs.sol";

import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";

import {
    BinDeposit,
    BinAddLiquidity
} from "contracts/structs/BinFarmStrategyStructs.sol";

import { AutoDepositRegistryBase } from "contracts/AutoDepositRegistryBase.sol";

/// @notice Owner-fixed budgets, targets and automation settings.
contract BinAutoDepositRegistry is AutoDepositRegistryBase {
    mapping(uint256 => BinDepositTarget) private binTargets;
    mapping(uint256 => BinSettings) private binConfigs;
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
        BinDepositTarget target,
        BinSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        BinDepositTarget calldata target,
        BinSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        if (
            budget.bounds.trigger < 0
                || uint256(budget.bounds.trigger) > type(uint24).max
        ) revert InvalidOrder();
        if (target.deltaIds.length == 0) revert InvalidOrder();
        id = _createOrder(
            IBinDeposit.depositFor.selector,
            deadline,
            budget,
            target.deltaIds.length,
            false
        );
        binTargets[id] = target;
        binConfigs[id] = settings;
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

    function getBinTarget(
        uint256 id
    ) external view returns (BinDepositTarget memory) {
        return binTargets[id];
    }

    function getBinSettings(
        uint256 id
    ) external view returns (BinSettings memory) {
        return binConfigs[id];
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        BinDeposit calldata p
    ) external returns (BinSettings memory settings, address[] memory sweeps) {
        _consume(
            sickle,
            id,
            IBinDeposit.depositFor.selector,
            p.increase.tokensIn,
            p.increase.amountsIn
        );
        BinDepositTarget storage t = binTargets[id];
        _farm(p.farm, t.farm);
        BinAddLiquidity calldata add = p.increase.zap.addLiquidityParams;
        if (
            p.lbPair != t.lbPair || add.lbPair != t.lbPair
                || add.idSlippage != t.idSlippage
                || !_same(add.deltaIds, t.deltaIds)
                || !_same(add.distributionX, t.distributionX)
                || !_same(add.distributionY, t.distributionY)
                || keccak256(p.increase.extraData) != keccak256(t.farmData)
        ) revert InvalidEntry();
        _checkTrigger(
            int256(uint256(t.lbPair.getActiveId())), budgets[id].bounds
        );
        settings = binConfigs[id];
        sweeps = budgets[id].sweepTokens;
    }

    function afterDeposit(
        uint256 id,
        uint256[] calldata ids,
        uint256[] calldata amounts
    ) external {
        Order storage o = _executing(id);
        uint256[] storage minimum = budgets[id].bounds.minOutput;
        if (ids.length != minimum.length || amounts.length != minimum.length) {
            revert InvalidEntry();
        }
        for (uint256 i; i < minimum.length; ++i) {
            if (amounts[i] < minimum[i]) revert EntryOutputTooLow();
        }
        _settle(id, o, 0);
    }
}
