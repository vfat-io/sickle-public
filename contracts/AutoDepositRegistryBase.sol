// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import {
    AutomationPermissions
} from "contracts/libraries/AutomationPermissions.sol";
import { DepositBudget } from "contracts/structs/AutoDepositOrderStructs.sol";

import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EntryBounds } from "contracts/structs/AutoDepositStructs.sol";

import { Farm } from "contracts/structs/FarmStrategyStructs.sol";

/// @notice Shared lifecycle and owner budget checks for family deposit orders.
abstract contract AutoDepositRegistryBase {
    error InvalidEntry();
    error EntryTriggerNotMet();
    error EntryOutputTooLow();
    enum Status {
        Pending,
        Executing,
        Filled,
        Cancelled
    }

    /// @dev Family registries store the target and typed settings separately.
    struct Order {
        address owner;
        Sickle sickle;
        bytes4 selector;
        uint64 deadline;
        Status status;
        address executingStrategy;
    }

    error InvalidOrder();
    error NotAuthorized();
    SickleFactory public immutable factory;
    Automation public immutable automation;
    ConnectorRegistry public immutable connectorRegistry;
    uint256 public nextOrderId = 1;
    mapping(uint256 => Order) internal orders;
    mapping(uint256 => DepositBudget) internal budgets;
    event OrderFilled(uint256 indexed id, uint256 resultId);
    event OrderCancelled(uint256 indexed id);

    constructor(
        SickleFactory factory_,
        Automation automation_,
        ConnectorRegistry connectors_
    ) {
        if (
            address(connectors_) == address(0)
                || address(factory_) == address(0)
                || address(automation_) == address(0)
                || automation_.factory() != factory_
                || automation_.registry() != factory_.registry()
        ) revert InvalidOrder();
        factory = factory_;
        automation = automation_;
        connectorRegistry = connectors_;
    }

    function _createOrder(
        bytes4 selector,
        uint64 deadline,
        DepositBudget calldata budget,
        uint256 outputCount,
        bool allowReceiptId
    ) internal returns (uint256 id) {
        _budget(budget, outputCount);
        Sickle sickle = Sickle(payable(factory.sickles(msg.sender)));
        if (address(sickle) == address(0) || deadline <= block.timestamp) {
            revert InvalidOrder();
        }
        if (!allowReceiptId && budget.bounds.receiptId != 0) {
            revert InvalidOrder();
        }
        id = nextOrderId++;
        Order storage o = orders[id];
        o.owner = msg.sender;
        o.sickle = sickle;
        o.selector = selector;
        o.deadline = deadline;
        budgets[id] = budget;
    }

    function getBudget(
        uint256 id
    ) external view returns (DepositBudget memory) {
        return budgets[id];
    }

    function getOrder(
        uint256 id
    ) external view returns (Order memory) {
        return orders[id];
    }

    function cancelOrder(
        uint256 id
    ) external {
        Order storage o = orders[id];
        if (o.owner != msg.sender) revert NotAuthorized();
        if (o.status != Status.Pending) revert InvalidOrder();
        o.status = Status.Cancelled;
        emit OrderCancelled(id);
    }

    function _priceTokens(
        uint256 base,
        uint256 quote,
        int256 trigger
    ) internal pure {
        if (trigger <= 0 || base == quote) revert InvalidOrder();
    }

    function _budget(
        DepositBudget calldata b,
        uint256 outputs
    ) internal pure {
        if (
            b.tokensIn.length == 0 || b.tokensIn.length != b.amountsIn.length
                || b.bounds.minOutput.length != outputs
        ) revert InvalidOrder();
        for (uint256 i; i < b.tokensIn.length; ++i) {
            if (
                _nativeAsset(b.tokensIn[i]) == address(0) || b.amountsIn[i] == 0
            ) {
                revert InvalidOrder();
            }
        }
        bool bounded;
        for (uint256 i; i < outputs; ++i) {
            if (b.bounds.minOutput[i] != 0) bounded = true;
        }
        if (!bounded) revert InvalidOrder();
    }

    function _consume(
        Sickle sickle,
        uint256 id,
        bytes4 selector,
        address[] calldata inputs,
        uint256[] calldata amounts
    ) internal returns (Order storage o) {
        o = orders[id];
        if (
            o.sickle != sickle || o.status != Status.Pending
                || block.timestamp > o.deadline || o.selector != selector
        ) revert InvalidOrder();
        if (
            sickle.approved() != address(automation)
                || !factory.registry().isWhitelistedCaller(msg.sender)
                || automation.actionPermission(msg.sender, selector)
                    != AutomationPermissions.AUTO_DEPOSIT
        ) revert NotAuthorized();
        DepositBudget storage b = budgets[id];
        if (!_same(inputs, b.tokensIn) || !_same(amounts, b.amountsIn)) {
            revert InvalidEntry();
        }
        o.status = Status.Executing;
        o.executingStrategy = msg.sender;
    }

    function _executing(
        uint256 id
    ) internal view returns (Order storage o) {
        o = orders[id];
        if (o.status != Status.Executing || o.executingStrategy != msg.sender) {
            revert NotAuthorized();
        }
    }

    function _settle(
        uint256 id,
        Order storage o,
        uint256 resultId
    ) internal {
        o.status = Status.Filled;
        o.executingStrategy = address(0);
        emit OrderFilled(id, resultId);
    }

    function _checkSweeps(
        address[] calldata sweeps,
        address pool
    ) internal pure {
        for (uint256 i; i < sweeps.length; ++i) {
            if (sweeps[i] == pool) revert InvalidOrder();
        }
    }

    function _farm(
        Farm calldata a,
        Farm storage b
    ) internal view {
        if (
            a.stakingContract != b.stakingContract || a.poolIndex != b.poolIndex
        ) {
            revert InvalidEntry();
        }
    }

    function _checkTrigger(
        int256 value,
        EntryBounds storage bounds
    ) internal view {
        if (bounds.atOrAbove ? value < bounds.trigger : value > bounds.trigger) revert EntryTriggerNotMet();
    }

    function _checkUnsignedTrigger(
        uint256 value,
        EntryBounds storage bounds
    ) internal view {
        if (value == 0 || value > uint256(type(int256).max)) {
            revert InvalidEntry();
        }
        _checkTrigger(int256(value), bounds);
    }

    function _checkEntryOutput(
        uint256 before_,
        uint256 after_,
        EntryBounds storage bounds
    ) internal view {
        if (after_ < before_ || after_ - before_ < bounds.minOutput[0]) {
            revert EntryOutputTooLow();
        }
    }

    function _nativeAsset(
        address token
    ) internal pure returns (address) {
        return token == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE
            ? address(0)
            : token;
    }

    function _same(
        address[] calldata a,
        address[] storage b
    ) internal view returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    function _same(
        uint256[] calldata a,
        uint256[] storage b
    ) internal view returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    function _same(
        int256[] calldata a,
        int256[] storage b
    ) internal view returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }
}
