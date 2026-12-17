// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    CompoundPlan,
    Log,
    PositionLink,
    Step
} from "contracts/structs/PositionModuleStructs.sol";

/// @notice A view-only planner for one position kind. Modules hold no
/// storage, custody or approvals, are never a Sickle target or caller, and
/// are only staticcalled by the cores and the policy registry. Everything a
/// module plans runs as legs of `sickle.multicall` on the Sickle the core
/// bound, through the Sickle's own caller and target whitelist.
interface IPositionModule {
    function KIND() external view returns (bytes32);
    function factory() external view returns (SickleFactory);
    function connectorRegistry() external view returns (ConnectorRegistry);

    /// @notice The family strategy identity used by deployed module registries.
    function feeStrategy() external view returns (address);

    /// @notice Whether a keeper destination of this kind must hold its own
    /// opt-in naming itself (NFT and Ekubo destinations; not ERC20 farms).
    function destinationNeedsLink() external view returns (bool);

    /* Identity */

    /// @notice The settings slot of a position: its namespace and the key
    /// within it. Pure decoding; reverts for malformed or zero identities.
    function settingsKey(
        bytes calldata position
    ) external view returns (bytes32 ns, bytes32 key);

    /// @notice The destination identity a position has when rewards are
    /// compounded into it.
    function targetIdOf(
        Sickle sickle,
        bytes calldata position
    ) external view returns (bytes32);

    /// @notice Validates an owner's opt-in input for a source position and
    /// returns the binding a keeper claim must match.
    function sourceBinding(
        bytes calldata position,
        bytes calldata linkInput
    ) external view returns (bytes32);

    /* Keeper checks */

    function checkSource(
        Sickle sickle,
        bytes calldata position,
        bytes32 binding,
        bytes calldata claim
    ) external view;

    /// @notice A keeper destination must already exist, be controlled by the
    /// Sickle and be exactly the one the deposit adds to.
    function checkDestination(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view;

    /* Plans */

    /// @notice The farm identity source compound events name for this
    /// destination; a zero staking contract means sources emit their harvest
    /// events instead (destinations without a farm, such as Ekubo ranges).
    function compoundLabel(
        bytes calldata position
    ) external view returns (address stakingContract, uint256 poolIndex);

    function planClaim(
        Sickle sickle,
        bytes calldata position,
        bytes calldata claim,
        bool compounding,
        address labelStakingContract,
        uint256 labelPoolIndex
    ) external view returns (Step[] memory steps, Log[] memory logs);

    function planCompoundInto(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view returns (CompoundPlan memory plan);

    /* Predecessor bridge to the frozen typed registries */

    function legacyLink(
        Sickle sickle,
        bytes calldata position
    ) external view returns (bool found, PositionLink memory link);

    function legacyExitDelay(
        Sickle sickle,
        bytes calldata position
    ) external view returns (bool found, uint8 delayMin);
}
