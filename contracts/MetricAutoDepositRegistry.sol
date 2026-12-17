// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import { AutoDepositRegistryBase } from "contracts/AutoDepositRegistryBase.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { MetricStrategy } from "contracts/strategies/MetricStrategy.sol";
import {
    IMetricLiquidityConnector
} from "contracts/interfaces/IMetricLiquidityConnector.sol";
import {
    IMetricOmmPool
} from "contracts/interfaces/external/metric/IMetricOmm.sol";
import { IMetricDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import {
    DepositBudget,
    MetricDepositTarget
} from "contracts/structs/AutoDepositOrderStructs.sol";
import { MetricIncrease } from "contracts/structs/MetricStrategyStructs.sol";
import { MetricSettings } from "contracts/structs/MetricSettingsStructs.sol";

/// @notice Owner-fixed Metric wallet budgets, bins and automation settings.
contract MetricAutoDepositRegistry is AutoDepositRegistryBase {
    mapping(uint256 => MetricDepositTarget) private metricTargets;
    mapping(uint256 => MetricSettings) private metricConfigs;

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
        MetricDepositTarget target,
        MetricSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        MetricDepositTarget calldata target,
        MetricSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        _priceTokens(
            budget.bounds.baseTokenIndex,
            budget.bounds.quoteTokenIndex,
            budget.bounds.trigger
        );
        if (
            budget.bounds.baseTokenIndex > 1
                || budget.bounds.quoteTokenIndex > 1
        ) revert InvalidOrder();
        id = _createOrder(
            IMetricDeposit.depositFor.selector,
            deadline,
            budget,
            target.weights.binIdxs.length,
            false
        );
        metricTargets[id] = target;
        metricConfigs[id] = settings;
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

    function getMetricTarget(
        uint256 id
    ) external view returns (MetricDepositTarget memory) {
        return metricTargets[id];
    }

    function getMetricSettings(
        uint256 id
    ) external view returns (MetricSettings memory) {
        return metricConfigs[id];
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        MetricIncrease calldata p
    )
        external
        returns (uint256[] memory beforeShares, MetricSettings memory settings)
    {
        _consume(
            sickle,
            id,
            IMetricDeposit.depositFor.selector,
            p.tokensIn,
            p.amountsIn
        );
        MetricDepositTarget storage t = metricTargets[id];
        if (
            p.liquidity.position.pool != t.position.pool
                || p.liquidity.position.salt != t.position.salt
                || !_same(p.liquidity.weights.binIdxs, t.weights.binIdxs)
                || !_same(p.liquidity.weights.shares, t.weights.shares)
                || !_same(p.sweepTokens, budgets[id].sweepTokens)
                || keccak256(p.liquidity.extensionData)
                    != keccak256(t.extensionData)
        ) revert InvalidEntry();
        IMetricLiquidityConnector connector = _connector();
        connector.poolInfo(t.position.pool);
        (uint128 sell, uint128 buy) =
            IMetricOmmPool(t.position.pool).getSellAndBuyPrices();
        if (sell == 0 || buy < sell) revert InvalidEntry();
        uint256 price = (uint256(sell) + buy) / 2;
        // Metric exits use the pool's native Q64.64 token1/token0 midpoint.
        if (budgets[id].bounds.baseTokenIndex == 1) {
            price = (uint256(1) << 128) / price;
        }
        _checkUnsignedTrigger(price, budgets[id].bounds);
        beforeShares = connector.positionShares(
            t.position, address(sickle), t.weights.binIdxs
        );
        settings = metricConfigs[id];
    }

    function afterDeposit(
        uint256 id,
        uint256[] calldata beforeShares
    ) external {
        Order storage o = _executing(id);
        MetricDepositTarget storage t = metricTargets[id];
        uint256[] memory afterShares = _connector()
            .positionShares(t.position, address(o.sickle), t.weights.binIdxs);
        uint256[] storage minimum = budgets[id].bounds.minOutput;
        for (uint256 i; i < minimum.length; ++i) {
            if (
                afterShares[i] < beforeShares[i]
                    || afterShares[i] - beforeShares[i] < minimum[i]
            ) revert EntryOutputTooLow();
        }
        _settle(id, o, t.position.salt);
    }

    /// @dev Resolve the current family's connector without binding durable
    /// orders to one settings-registry or library generation.
    function _connector() private view returns (IMetricLiquidityConnector) {
        return IMetricLiquidityConnector(
            connectorRegistry.connectorOf(
                address(MetricStrategy(msg.sender).metricFactory())
            )
        );
    }
}
