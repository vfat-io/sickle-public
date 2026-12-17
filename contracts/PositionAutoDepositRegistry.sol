// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import {
    IFarmDeposit,
    IBalancerDeposit
} from "contracts/interfaces/IAutoDeposit.sol";
import {
    DepositBudget,
    FarmDepositTarget,
    BalancerDepositTarget
} from "contracts/structs/AutoDepositOrderStructs.sol";
import {
    PositionSettings
} from "contracts/structs/PositionSettingsStructs.sol";

import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EntryBounds } from "contracts/structs/AutoDepositStructs.sol";

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { DepositParams, Farm } from "contracts/structs/FarmStrategyStructs.sol";

import {
    BalancerDepositParams,
    BalancerPosition
} from "contracts/structs/BalancerStrategyStructs.sol";
import { AddLiquidityParams } from "contracts/structs/LiquidityStructs.sol";

import { IFarmConnector } from "contracts/interfaces/IFarmConnector.sol";
import {
    ILiquidityConnector
} from "contracts/interfaces/ILiquidityConnector.sol";

import { AutoDepositRegistryBase } from "contracts/AutoDepositRegistryBase.sol";
import {
    IBalancerV3VaultProvider
} from "contracts/interfaces/external/balancer/v3/IBalancerV3Vault.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

/// @notice Owner-fixed budgets, targets and automation settings.
contract PositionAutoDepositRegistry is AutoDepositRegistryBase {
    mapping(uint256 => FarmDepositTarget) private farmTargets;
    mapping(uint256 => BalancerDepositTarget) private balancerTargets;
    mapping(uint256 => PositionSettings) private positionConfigs;
    constructor(
        SickleFactory factory_,
        Automation automation_,
        ConnectorRegistry connectors_
    ) AutoDepositRegistryBase(factory_, automation_, connectors_) { }
    event FarmOrderCreated(
        uint256 indexed id,
        address indexed owner,
        Sickle indexed sickle,
        bytes4 selector,
        uint64 deadline,
        DepositBudget budget,
        FarmDepositTarget target,
        PositionSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        FarmDepositTarget calldata target,
        PositionSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        _priceTokens(
            budget.bounds.baseTokenIndex,
            budget.bounds.quoteTokenIndex,
            budget.bounds.trigger
        );
        _checkSweeps(budget.sweepTokens, settings.pool);
        if (settings.pool == address(0) || settings.router == address(0)) {
            revert InvalidOrder();
        }
        if (target.farm.stakingContract == address(0)) revert InvalidOrder();
        id = _createOrder(
            IFarmDeposit.depositFor.selector, deadline, budget, 1, false
        );
        farmTargets[id] = target;
        positionConfigs[id] = settings;
        emit FarmOrderCreated(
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

    function getFarmTarget(
        uint256 id
    ) external view returns (FarmDepositTarget memory) {
        return farmTargets[id];
    }
    event BalancerOrderCreated(
        uint256 indexed id,
        address indexed owner,
        Sickle indexed sickle,
        bytes4 selector,
        uint64 deadline,
        DepositBudget budget,
        BalancerDepositTarget target,
        PositionSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        BalancerDepositTarget calldata target,
        PositionSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        _priceTokens(
            budget.bounds.baseTokenIndex,
            budget.bounds.quoteTokenIndex,
            budget.bounds.trigger
        );
        _checkSweeps(budget.sweepTokens, settings.pool);
        if (
            settings.pool == address(0) || settings.router == address(0)
                || target.position.pool != settings.pool
        ) {
            revert InvalidOrder();
        }
        if (settings.automateRewards && target.position.gauge == address(0)) {
            revert InvalidOrder();
        }
        id = _createOrder(
            IBalancerDeposit.depositFor.selector, deadline, budget, 1, false
        );
        balancerTargets[id] = target;
        positionConfigs[id] = settings;
        emit BalancerOrderCreated(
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

    function getBalancerTarget(
        uint256 id
    ) external view returns (BalancerDepositTarget memory) {
        return balancerTargets[id];
    }

    function getPositionSettings(
        uint256 id
    ) external view returns (PositionSettings memory) {
        return positionConfigs[id];
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        DepositParams calldata p
    )
        external
        returns (
            uint256 outputBefore,
            PositionSettings memory settings,
            address[] memory sweeps
        )
    {
        _consume(
            sickle,
            id,
            IFarmDeposit.depositFor.selector,
            p.tokensIn,
            p.amountsIn
        );
        FarmDepositTarget storage t = farmTargets[id];
        _farm(p.farm, t.farm);
        AddLiquidityParams calldata add = p.zap.addLiquidityParams;
        if (
            add.router != positionConfigs[id].router
                || add.lpToken != positionConfigs[id].pool
                || keccak256(p.extraData) != keccak256(t.farmData)
        ) revert InvalidEntry();
        _poolTrigger(id, add.tokens);
        outputBefore = _farmBalance(sickle, t.farm, positionConfigs[id].pool);
        settings = positionConfigs[id];
        sweeps = budgets[id].sweepTokens;
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        BalancerDepositParams calldata p
    )
        external
        returns (
            uint256 outputBefore,
            PositionSettings memory settings,
            address[] memory sweeps
        )
    {
        _consume(
            sickle,
            id,
            IBalancerDeposit.depositFor.selector,
            p.tokensIn,
            p.amountsIn
        );
        BalancerDepositTarget storage t = balancerTargets[id];
        AddLiquidityParams calldata add = p.zap.addLiquidityParams;
        if (
            p.position.pool != t.position.pool
                || p.position.gauge != t.position.gauge
                || add.lpToken != positionConfigs[id].pool
                || add.router != positionConfigs[id].router
                || keccak256(p.gaugeExtraData) != keccak256(t.gaugeData)
        ) revert InvalidEntry();
        _poolTrigger(id, add.tokens);
        outputBefore = _autoDepositBalancerBalance(sickle, t.position);
        settings = positionConfigs[id];
        sweeps = budgets[id].sweepTokens;
    }

    function afterDeposit(
        uint256 id,
        uint256 outputBefore,
        uint256 resultId
    ) external {
        Order storage o = _executing(id);
        uint256 outputAfter;
        if (o.selector == IFarmDeposit.depositFor.selector) {
            outputAfter = _farmBalance(
                o.sickle, farmTargets[id].farm, positionConfigs[id].pool
            );
        } else {
            outputAfter = _autoDepositBalancerBalance(
                o.sickle, balancerTargets[id].position
            );
        }
        _checkEntryOutput(outputBefore, outputAfter, budgets[id].bounds);
        _settle(id, o, resultId);
    }

    function _poolTrigger(
        uint256 id,
        address[] calldata tokens
    ) private view {
        PositionSettings storage config = positionConfigs[id];
        EntryBounds storage b = budgets[id].bounds;
        ILiquidityConnector c =
            ILiquidityConnector(connectorRegistry.connectorOf(config.router));
        address[] memory assets = c.getTokens(config.pool);
        if (
            tokens.length != assets.length || b.baseTokenIndex >= assets.length
                || b.quoteTokenIndex >= assets.length
        ) revert InvalidEntry();
        for (uint256 i; i < assets.length; ++i) {
            if (_nativeAsset(assets[i]) != _nativeAsset(tokens[i])) {
                revert InvalidEntry();
            }
        }
        uint256 price =
            c.getPoolPrice(config.pool, b.baseTokenIndex, b.quoteTokenIndex);
        if (orders[id].selector == IBalancerDeposit.depositFor.selector) {
            // The existing connector exposes rate-scaled prices. Orders use
            // whole-token prices, so read current rates at every fill.
            (, uint256[] memory rates) = IBalancerV3VaultProvider(address(c))
                .VAULT().getPoolTokenRates(config.pool);
            price = Math.mulDiv(
                price, rates[b.baseTokenIndex], rates[b.quoteTokenIndex]
            );
        }
        _checkUnsignedTrigger(price, b);
    }

    function _farmBalance(
        Sickle sickle,
        Farm storage farm,
        address pool
    ) private view returns (uint256) {
        IFarmConnector c =
            IFarmConnector(connectorRegistry.connectorOf(farm.stakingContract));
        return IERC20(pool).balanceOf(address(sickle))
            + (c.isStaked(farm, address(sickle))
                    ? c.balanceOf(farm, address(sickle))
                    : 0);
    }

    function _autoDepositBalancerBalance(
        Sickle sickle,
        BalancerPosition storage position
    ) private view returns (uint256) {
        return IERC20(position.pool).balanceOf(address(sickle))
            + (position.gauge == address(0)
                    ? 0
                    : IFarmConnector(
                        connectorRegistry.connectorOf(position.gauge)
                    ).balanceOf(Farm(position.gauge, 0), address(sickle)));
    }
}
