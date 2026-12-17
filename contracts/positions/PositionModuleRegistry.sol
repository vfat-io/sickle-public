// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Admin } from "contracts/base/Admin.sol";
import { TimelockAdmin } from "contracts/base/TimelockAdmin.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { StrategyModule } from "contracts/modules/StrategyModule.sol";
import { IPositionModule } from "contracts/interfaces/IPositionModule.sol";
import { PositionRef } from "contracts/structs/PositionModuleStructs.sol";

/// @notice The lifecycle side of the policy registry, called through the
/// module registry's relay.
interface IPositionPolicyLifecycle {
    function moduleRegistry() external view returns (address);

    function moved(
        Sickle sickle,
        PositionRef calldata from,
        PositionRef calldata to,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external;

    function closed(
        Sickle sickle,
        PositionRef calldata ref
    ) external;

    function retarget(
        Sickle sickle,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external;
}

/// @title PositionModuleRegistry
/// @notice The stable anchor of the position-module stack: which module plans
/// each position kind, which typed post-exit calls the cores may make, and
/// which policy registry holds multi-compound links and exit delays. The
/// cores and the family settings libraries bind only this contract, so a new
/// kind or a new policy generation never cascades into them.
///
/// Governance mirrors ConnectorRegistry. Registering an unused kind is an
/// admin action; replacing a module, re-enabling a retired kind, allowing a
/// post-call or pointing at another policy registry widens authority and is
/// a timelock action. Retiring a kind only reduces risk: owner exits through
/// the family strategies are unaffected.
contract PositionModuleRegistry is Admin, TimelockAdmin {
    SickleFactory public immutable factory;
    ConnectorRegistry public immutable connectorRegistry;

    mapping(bytes32 kind => IPositionModule) private modules;
    mapping(bytes32 kind => bool) public retired;
    mapping(address target => mapping(bytes4 selector => bool)) public
        postCallAllowed;
    address public policyRegistry;

    event KindRegistered(bytes32 indexed kind, address module);
    event ModuleReplaced(bytes32 indexed kind, address module);
    event KindRetired(bytes32 indexed kind);
    event KindUnretired(bytes32 indexed kind);
    event PostCallAllowed(address target, bytes4 selector, bool allowed);
    event PolicyRegistrySet(address policyRegistry);

    error KindNotRegistered(bytes32 kind);
    error KindAlreadyRegistered(bytes32 kind);
    error KindIsRetired(bytes32 kind);
    error InvalidModule(address module);
    error InvalidPostCall(address target);
    error InvalidPolicyRegistry();
    error OnlySickle();

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        address admin_,
        address timelockAdmin_
    ) Admin(admin_) TimelockAdmin(timelockAdmin_) {
        factory = factory_;
        connectorRegistry = connectorRegistry_;
    }

    /* Reads */

    /// @notice The active module for `kind`. Reverts for an unknown or
    /// retired kind, so no core can plan for it.
    function moduleOf(
        bytes32 kind
    ) external view returns (IPositionModule module) {
        module = modules[kind];
        if (address(module) == address(0)) revert KindNotRegistered(kind);
        if (retired[kind]) revert KindIsRetired(kind);
    }

    /// @notice The module for `kind` even when retired, or zero. Lifecycle
    /// bookkeeping uses it so a retired kind's settings still follow its
    /// positions.
    function moduleOfAny(
        bytes32 kind
    ) external view returns (IPositionModule) {
        return modules[kind];
    }

    /* Admin */

    function registerKind(
        bytes32 kind,
        IPositionModule module
    ) external onlyAdmin {
        if (address(modules[kind]) != address(0)) {
            revert KindAlreadyRegistered(kind);
        }
        _checkModule(kind, module);
        modules[kind] = module;
        emit KindRegistered(kind, address(module));
    }

    function retireKind(
        bytes32 kind
    ) external onlyAdmin {
        if (address(modules[kind]) == address(0)) {
            revert KindNotRegistered(kind);
        }
        if (!retired[kind]) {
            retired[kind] = true;
            emit KindRetired(kind);
        }
    }

    /* Timelock */

    function replaceModule(
        bytes32 kind,
        IPositionModule module
    ) external onlyTimelockAdmin {
        if (address(modules[kind]) == address(0)) {
            revert KindNotRegistered(kind);
        }
        _checkModule(kind, module);
        modules[kind] = module;
        emit ModuleReplaced(kind, address(module));
    }

    function unretireKind(
        bytes32 kind
    ) external onlyTimelockAdmin {
        if (address(modules[kind]) == address(0)) {
            revert KindNotRegistered(kind);
        }
        if (retired[kind]) {
            retired[kind] = false;
            emit KindUnretired(kind);
        }
    }

    /// @notice Allow (or revoke) one typed normal call the cores may make
    /// after an exit. Never a Sickle, the factory or this registry: core
    /// caller status reaches SickleFactory.getOrDeploy and other
    /// whitelisted-caller entrypoints, so an open post-call would be a
    /// theft primitive.
    function allowPostCall(
        address target,
        bytes4 selector,
        bool allowed
    ) external onlyTimelockAdmin {
        if (
            target == address(0) || target.code.length == 0
                || target == address(factory) || target == address(this)
                || factory.admins(target) != address(0)
        ) revert InvalidPostCall(target);
        postCallAllowed[target][selector] = allowed;
        emit PostCallAllowed(target, selector, allowed);
    }

    function setPolicyRegistry(
        address policyRegistry_
    ) external onlyTimelockAdmin {
        if (
            policyRegistry_.code.length == 0
                || IPositionPolicyLifecycle(policyRegistry_).moduleRegistry()
                    != address(this)
        ) revert InvalidPolicyRegistry();
        policyRegistry = policyRegistry_;
        emit PolicyRegistrySet(policyRegistry_);
    }

    /* Lifecycle relay. Called by a recognized Sickle, from a family
       settings library it delegatecalls; a no-op until a policy registry is
       set, so family libraries can bind this registry before configuration. */

    function relayMoved(
        PositionRef calldata from,
        PositionRef calldata to,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external {
        address policy = _relayTarget();
        if (policy == address(0)) return;
        IPositionPolicyLifecycle(policy)
            .moved(
                Sickle(payable(msg.sender)), from, to, fromTargetId, toTargetId
            );
    }

    function relayClosed(
        PositionRef calldata ref
    ) external {
        address policy = _relayTarget();
        if (policy == address(0)) return;
        IPositionPolicyLifecycle(policy)
            .closed(Sickle(payable(msg.sender)), ref);
    }

    function relayRetarget(
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external {
        address policy = _relayTarget();
        if (policy == address(0)) return;
        IPositionPolicyLifecycle(policy)
            .retarget(Sickle(payable(msg.sender)), fromTargetId, toTargetId);
    }

    /* Internal */

    function _relayTarget() private view returns (address) {
        if (factory.admins(msg.sender) == address(0)) revert OnlySickle();
        return policyRegistry;
    }

    /// @dev The module declares the kind, shares this stack's factory and
    /// connector registry, and its exit fee key is a strategy of the same
    /// deployment (the ExitBatchStrategy check).
    function _checkModule(
        bytes32 kind,
        IPositionModule module
    ) private view {
        if (
            address(module).code.length == 0 || module.KIND() != kind
                || module.factory() != factory
                || module.connectorRegistry() != connectorRegistry
        ) revert InvalidModule(address(module));
        address fee = module.feeStrategy();
        if (
            fee.code.length == 0 || StrategyModule(fee).factory() != factory
                || StrategyModule(fee).connectorRegistry() != connectorRegistry
        ) revert InvalidModule(address(module));
    }
}
