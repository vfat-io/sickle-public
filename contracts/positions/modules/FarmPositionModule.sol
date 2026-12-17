// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IFarmConnector } from "contracts/interfaces/IFarmConnector.sol";
import { IZapLib } from "contracts/interfaces/libraries/IZapLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import {
    ExitDelaySettingsRegistry
} from "contracts/ExitDelaySettingsRegistry.sol";
import {
    MultiCompoundSettingsRegistry,
    MultiCompoundConfig
} from "contracts/MultiCompoundSettingsRegistry.sol";
import { FarmStrategy } from "contracts/strategies/FarmStrategy.sol";
import { Farm } from "contracts/structs/FarmStrategyStructs.sol";
import { CompoundTarget } from "contracts/structs/MultiFarmStrategyStructs.sol";
import { PositionKey } from "contracts/structs/PositionSettingsStructs.sol";
import { ZapIn } from "contracts/structs/ZapStructs.sol";
import {
    CompoundPlan,
    Log,
    PositionLink,
    Step
} from "contracts/structs/PositionModuleStructs.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";
import {
    PositionModuleBase
} from "contracts/positions/modules/PositionModuleBase.sol";

/// @title FarmPositionModule
/// @notice Plans ERC20 farm positions (a Farm: staking contract and pool
/// index) for the position-module cores, with MultiFarmStrategy's claim and
/// deposit legs.
/// Legacy opt-ins and exit delays are read from the frozen typed registries.
contract FarmPositionModule is PositionModuleBase {
    IZapLib public immutable zapLib;
    MultiCompoundSettingsRegistry public immutable legacyMultiCompound;
    ExitDelaySettingsRegistry public immutable legacyExitDelays;

    bytes32 internal constant HARVESTED =
        keccak256("SickleHarvested(address,address,uint256)");
    bytes32 internal constant COMPOUNDED =
        keccak256("SickleCompounded(address,address,uint256,address,uint256)");

    error MissingDepositLpToken();

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        FarmStrategy farmStrategy,
        IZapLib zapLib_,
        MultiCompoundSettingsRegistry legacyMultiCompound_,
        ExitDelaySettingsRegistry legacyExitDelays_
    )
        PositionModuleBase(
            PositionKinds.FARM,
            factory_,
            connectorRegistry_,
            farmStrategy.strategyAddress()
        )
    {
        _checkLegacy(factory_, address(legacyMultiCompound_));
        _checkLegacy(factory_, address(legacyExitDelays_));
        zapLib = zapLib_;
        legacyMultiCompound = legacyMultiCompound_;
        legacyExitDelays = legacyExitDelays_;
    }

    /// @dev MultiFarmStrategy pins ERC20 destinations through the sources'
    /// opt-ins only.
    function destinationNeedsLink() external pure override returns (bool) {
        return false;
    }

    /* Identity */

    function settingsKey(
        bytes calldata position
    ) external pure override returns (bytes32, bytes32) {
        Farm memory farm = _decode(position);
        return (
            PositionKinds.FARM_NS,
            keccak256(abi.encode(farm.stakingContract, farm.poolIndex))
        );
    }

    function targetIdOf(
        Sickle,
        bytes calldata position
    ) external pure override returns (bytes32) {
        return
            _targetId(CompoundTarget(_decode(position), bytes32(0), address(0)));
    }

    function sourceBinding(
        bytes calldata position,
        bytes calldata linkInput
    ) external pure override returns (bytes32) {
        _decode(position);
        if (linkInput.length != 0) revert InvalidPosition();
        return bytes32(0);
    }

    /* Keeper checks */

    function checkSource(
        Sickle,
        bytes calldata position,
        bytes32,
        bytes calldata
    ) external view override {
        _connector(_decode(position).stakingContract);
    }

    /// @dev ZapLib.zapIn treats a zero lpToken as "swaps only", and no-op
    /// deposit connectors ignore it, so a keeper compound would charge the
    /// fee and deposit nothing.
    function checkDestination(
        Sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override {
        _connector(_decode(position).stakingContract);
        (ZapIn memory zap,) = abi.decode(deposit, (ZapIn, bytes));
        if (zap.addLiquidityParams.lpToken == address(0)) {
            revert MissingDepositLpToken();
        }
    }

    /* Plans */

    function compoundLabel(
        bytes calldata position
    ) external pure override returns (address, uint256) {
        Farm memory farm = _decode(position);
        return (farm.stakingContract, farm.poolIndex);
    }

    /// @param claim abi.encode(bytes claimExtraData).
    function planClaim(
        Sickle sickle,
        bytes calldata position,
        bytes calldata claim,
        bool compounding,
        address labelFarm,
        uint256 labelIndex
    ) external view override returns (Step[] memory steps, Log[] memory logs) {
        Farm memory farm = _decode(position);
        bytes memory extraData = abi.decode(claim, (bytes));
        steps = _one(
            Step(
                _connector(farm.stakingContract),
                abi.encodeCall(IFarmConnector.claim, (farm, extraData))
            )
        );
        if (compounding && labelFarm != address(0)) {
            logs = _oneLog(
                _log(
                    COMPOUNDED,
                    sickle,
                    _addr(farm.stakingContract),
                    _addr(labelFarm),
                    abi.encode(farm.poolIndex, labelIndex)
                )
            );
        } else {
            logs = _oneLog(_farmLog(HARVESTED, sickle, farm));
        }
    }

    /// @param deposit abi.encode(ZapIn zap, bytes depositExtraData).
    function planCompoundInto(
        Sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override returns (CompoundPlan memory plan) {
        Farm memory farm = _decode(position);
        (ZapIn memory zap, bytes memory extraData) =
            abi.decode(deposit, (ZapIn, bytes));
        plan.add = new Step[](2);
        plan.add[0] =
            Step(address(zapLib), abi.encodeCall(IZapLib.zapIn, (zap)));
        plan.add[1] = Step(
            _connector(farm.stakingContract),
            abi.encodeCall(
                IFarmConnector.deposit,
                (farm, zap.addLiquidityParams.lpToken, extraData)
            )
        );
    }

    /* Legacy */

    function legacyLink(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bool, PositionLink memory l) {
        Farm memory farm = _decode(position);
        MultiCompoundConfig memory config = legacyMultiCompound.getErc20Config(
            PositionKey(sickle, farm.stakingContract, farm.poolIndex)
        );
        if (!config.enabled) return (true, l);
        l = PositionLink(
            true,
            _targetId(
                CompoundTarget(
                    config.target, config.targetPoolId, config.targetPool
                )
            ),
            bytes32(0)
        );
        return (true, l);
    }

    function legacyExitDelay(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bool, uint8) {
        Farm memory farm = _decode(position);
        return (
            true,
            legacyExitDelays.getErc20ExitDelay(
                PositionKey(sickle, farm.stakingContract, farm.poolIndex)
            )
        );
    }

    /* Internal */

    function _decode(
        bytes calldata position
    ) private pure returns (Farm memory farm) {
        farm = abi.decode(position, (Farm));
        if (farm.stakingContract == address(0)) revert InvalidPosition();
    }

    function _targetId(
        CompoundTarget memory target
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(PositionKinds.LEGACY_TARGET, target));
    }

    function _farmLog(
        bytes32 signature,
        Sickle sickle,
        Farm memory farm
    ) private pure returns (Log memory) {
        return _log(
            signature,
            sickle,
            _addr(farm.stakingContract),
            bytes32(farm.poolIndex),
            ""
        );
    }
}
