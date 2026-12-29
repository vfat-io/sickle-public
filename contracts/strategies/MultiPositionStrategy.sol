// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    StrategyModule,
    SickleFactory,
    Sickle
} from "contracts/modules/StrategyModule.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import { IPositionModule } from "contracts/interfaces/IPositionModule.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";
import {
    CompoundPlan,
    Log,
    PositionLink,
    PositionRef,
    SourceClaim,
    Step
} from "contracts/structs/PositionModuleStructs.sol";
import {
    PositionModuleRegistry
} from "contracts/positions/PositionModuleRegistry.sol";
import {
    PositionPolicyRegistry
} from "contracts/positions/PositionPolicyRegistry.sol";
import { PositionCoreLib } from "contracts/positions/PositionCoreLib.sol";

/// @notice MultiFarmStrategy's descriptors, under this strategy's fee key.
library MultiPositionStrategyFees {
    bytes4 constant Harvest = bytes4(keccak256("FarmHarvestFee"));
    bytes4 constant Compound = bytes4(keccak256("FarmCompoundFee"));
    bytes4 constant CompoundFor = bytes4(keccak256("FarmCompoundForFee"));
}

/// @title MultiPositionStrategy
/// @notice Multi-harvest and multi-compound across positions of any
/// registered kind. Each kind's module plans its claim and deposit legs; this
/// core binds the Sickle, owns the only fee and sweep legs, checks keeper
/// consent in PositionPolicyRegistry and emits the modules' typed events.
///
/// Order (MultiFarmStrategy's): source claims, then the destination's `pre`
/// legs, then [fee, the destination's `add` legs, sweep] in one multicall,
/// then its `post` legs, then the source events.
///
/// Keepers (Automation.executeFor under MULTI_COMPOUND, Sickle first): every
/// source must hold an opt-in whose current destination is the deposit's
/// destination, and a destination of a kind that needs it must hold its own
/// opt-in naming itself. Modules check custody and the source binding.
contract MultiPositionStrategy is StrategyModule {
    using PositionCoreLib for Sickle;

    struct Libraries {
        ITransferLib transferLib;
        ISwapLib swapLib;
        IFeesLib feesLib;
    }

    PositionModuleRegistry public immutable moduleRegistry;
    ITransferLib public immutable transferLib;
    ISwapLib public immutable swapLib;
    IFeesLib public immutable feesLib;
    address public immutable strategyAddress;

    error NoSourcePositions();
    error PolicyRegistryNotSet();
    error DestinationNotLinked();
    error LinkNotEnabled(uint256 index);
    error TargetMismatch(uint256 index);
    error InvalidConfiguration();

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        PositionModuleRegistry moduleRegistry_,
        Libraries memory libraries
    ) StrategyModule(factory_, connectorRegistry_) {
        if (
            address(moduleRegistry_) == address(0)
                || address(libraries.transferLib) == address(0)
                || address(libraries.swapLib) == address(0)
                || address(libraries.feesLib) == address(0)
        ) revert InvalidConfiguration();
        moduleRegistry = moduleRegistry_;
        transferLib = libraries.transferLib;
        swapLib = libraries.swapLib;
        feesLib = libraries.feesLib;
        strategyAddress = address(this);
    }

    /// @notice Claim several positions' rewards, swap them, charge the
    /// harvest fee on `tokensOut` and sweep to the owner.
    function harvest(
        SourceClaim[] calldata sources,
        SwapParams[] calldata swaps,
        address[] calldata tokensOut,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        if (sources.length == 0) revert NoSourcePositions();
        (Step[] memory claims, Log[] memory logs) =
            _planClaims(sickle, sources, false, address(0), 0);
        sickle.run(claims);
        address[] memory targets = new address[](3);
        bytes[] memory data = new bytes[](3);
        targets[0] = address(swapLib);
        data[0] = abi.encodeCall(ISwapLib.swapMultiple, (swaps));
        targets[1] = address(feesLib);
        data[1] = abi.encodeCall(
            IFeesLib.chargeFees,
            (
                strategyAddress,
                MultiPositionStrategyFees.Harvest,
                PositionCoreLib.feeTokens(tokensOut)
            )
        );
        targets[2] = address(transferLib);
        data[2] =
            abi.encodeCall(ITransferLib.transferTokensToUser, (sweepTokens));
        sickle.multicall(targets, data);
        PositionCoreLib.emitLogs(logs);
    }

    /// @notice Claim several positions' rewards and add them to `target`.
    /// The owner may compound into any destination the module accepts,
    /// including a new position.
    function compound(
        SourceClaim[] calldata sources,
        PositionRef calldata target,
        bytes calldata deposit,
        address[] calldata rewardTokens,
        address[] calldata sweepTokens
    ) external {
        _compound(
            getSickle(msg.sender),
            sources,
            target,
            deposit,
            rewardTokens,
            sweepTokens,
            MultiPositionStrategyFees.Compound
        );
    }

    /// @notice `compound` for a keeper, into a consented, existing
    /// destination only.
    function compoundFor(
        Sickle sickle,
        SourceClaim[] calldata sources,
        PositionRef calldata target,
        bytes calldata deposit,
        address[] calldata rewardTokens,
        address[] calldata sweepTokens
    ) external onlyApproved(sickle) {
        _checkConsent(sickle, sources, target, deposit);
        _compound(
            sickle,
            sources,
            target,
            deposit,
            rewardTokens,
            sweepTokens,
            MultiPositionStrategyFees.CompoundFor
        );
    }

    /* Private */

    function _compound(
        Sickle sickle,
        SourceClaim[] calldata sources,
        PositionRef calldata target,
        bytes calldata deposit,
        address[] calldata rewardTokens,
        address[] calldata sweepTokens,
        bytes4 fee
    ) private {
        (
            Step[] memory claims,
            Log[] memory sourceLogs,
            CompoundPlan memory plan
        ) = _planCompound(sickle, sources, target, deposit);
        sickle.run(claims);
        sickle.run(plan.pre);
        PositionCoreLib.emitLogs(plan.preLogs);
        _addAndSweep(sickle, plan.add, fee, rewardTokens, sweepTokens);
        sickle.run(plan.post);
        PositionCoreLib.emitLogs(plan.postLogs);
        PositionCoreLib.emitLogs(sourceLogs);
    }

    function _planCompound(
        Sickle sickle,
        SourceClaim[] calldata sources,
        PositionRef calldata target,
        bytes calldata deposit
    )
        private
        view
        returns (
            Step[] memory claims,
            Log[] memory sourceLogs,
            CompoundPlan memory plan
        )
    {
        if (sources.length == 0) {
            revert NoSourcePositions();
        }
        IPositionModule targetModule = moduleRegistry.moduleOf(target.kind);
        (address labelFarm, uint256 labelIndex) =
            targetModule.compoundLabel(target.position);
        (claims, sourceLogs) =
            _planClaims(sickle, sources, true, labelFarm, labelIndex);
        plan = targetModule.planCompoundInto(sickle, target.position, deposit);
    }

    /// @dev [fee, the destination's add legs, sweep], in one multicall.
    function _addAndSweep(
        Sickle sickle,
        Step[] memory add,
        bytes4 fee,
        address[] calldata rewardTokens,
        address[] calldata sweepTokens
    ) private {
        uint256 n = add.length;
        address[] memory targets = new address[](n + 2);
        bytes[] memory data = new bytes[](n + 2);
        targets[0] = address(feesLib);
        data[0] = abi.encodeCall(
            IFeesLib.chargeFees,
            (strategyAddress, fee, PositionCoreLib.feeTokens(rewardTokens))
        );
        for (uint256 i; i < n; ++i) {
            targets[i + 1] = add[i].target;
            data[i + 1] = add[i].data;
        }
        targets[n + 1] = address(transferLib);
        data[n + 1] =
            abi.encodeCall(ITransferLib.transferTokensToUser, (sweepTokens));
        sickle.multicall(targets, data);
    }

    /// @dev One Sickle multicall of every source's claim legs, and the
    /// sources' events, in input order.
    function _planClaims(
        Sickle sickle,
        SourceClaim[] calldata sources,
        bool compounding,
        address labelFarm,
        uint256 labelIndex
    ) private view returns (Step[] memory steps, Log[] memory logs) {
        Step[][] memory stepsOf = new Step[][](sources.length);
        Log[][] memory logsOf = new Log[][](sources.length);
        for (uint256 i; i < sources.length; ++i) {
            (stepsOf[i], logsOf[i]) = _planClaim(
                sickle, sources[i], compounding, labelFarm, labelIndex
            );
        }
        steps = _flattenSteps(stepsOf);
        logs = _flattenLogs(logsOf);
    }

    function _planClaim(
        Sickle sickle,
        SourceClaim calldata source,
        bool compounding,
        address labelFarm,
        uint256 labelIndex
    ) private view returns (Step[] memory steps, Log[] memory logs) {
        IPositionModule module = moduleRegistry.moduleOf(source.ref.kind);
        (steps, logs) = module.planClaim(
            sickle,
            source.ref.position,
            source.claim,
            compounding,
            labelFarm,
            labelIndex
        );
    }

    function _flattenSteps(
        Step[][] memory parts
    ) private pure returns (Step[] memory out) {
        uint256 count;
        for (uint256 i; i < parts.length; ++i) {
            count += parts[i].length;
        }
        out = new Step[](count);
        count = 0;
        for (uint256 i; i < parts.length; ++i) {
            for (uint256 j; j < parts[i].length; ++j) {
                out[count++] = parts[i][j];
            }
        }
    }

    function _flattenLogs(
        Log[][] memory parts
    ) private pure returns (Log[] memory out) {
        uint256 count;
        for (uint256 i; i < parts.length; ++i) {
            count += parts[i].length;
        }
        out = new Log[](count);
        count = 0;
        for (uint256 i; i < parts.length; ++i) {
            for (uint256 j; j < parts[i].length; ++j) {
                out[count++] = parts[i][j];
            }
        }
    }

    function _checkConsent(
        Sickle sickle,
        SourceClaim[] calldata sources,
        PositionRef calldata target,
        bytes calldata deposit
    ) private view {
        if (sources.length == 0) revert NoSourcePositions();
        PositionPolicyRegistry policy =
            PositionPolicyRegistry(moduleRegistry.policyRegistry());
        if (address(policy) == address(0)) revert PolicyRegistryNotSet();
        IPositionModule targetModule = moduleRegistry.moduleOf(target.kind);
        targetModule.checkDestination(sickle, target.position, deposit);
        bytes32 targetId = targetModule.targetIdOf(sickle, target.position);
        if (targetModule.destinationNeedsLink()) {
            PositionLink memory own = policy.link(sickle, target);
            // A destination links to itself, so its link binds the farm the
            // keeper names. A link bound to another farm is a source's.
            if (
                !own.enabled
                    || own.binding
                        != targetModule.sourceBinding(target.position, "")
            ) revert DestinationNotLinked();
            if (own.targetId != targetId) {
                revert TargetMismatch(sources.length);
            }
        }
        for (uint256 i; i < sources.length; ++i) {
            PositionLink memory l = policy.link(sickle, sources[i].ref);
            if (!l.enabled) revert LinkNotEnabled(i);
            if (l.targetId != targetId) revert TargetMismatch(i);
            moduleRegistry.moduleOf(sources[i].ref.kind)
                .checkSource(
                    sickle, sources[i].ref.position, l.binding, sources[i].claim
                );
        }
    }
}
