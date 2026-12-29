// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { INftFarmConnector } from "contracts/interfaces/INftFarmConnector.sol";
import {
    INftLiquidityConnector
} from "contracts/interfaces/INftLiquidityConnector.sol";
import { INftZapLib } from "contracts/interfaces/libraries/INftZapLib.sol";
import {
    ExitDelaySettingsRegistry
} from "contracts/ExitDelaySettingsRegistry.sol";
import {
    MultiCompoundSettingsRegistry,
    MultiCompoundConfig
} from "contracts/MultiCompoundSettingsRegistry.sol";
import { NftFarmStrategy } from "contracts/strategies/NftFarmStrategy.sol";
import { Farm } from "contracts/structs/FarmStrategyStructs.sol";
import { CompoundTarget } from "contracts/structs/MultiFarmStrategyStructs.sol";
import {
    NftPosition,
    SimpleNftHarvest
} from "contracts/structs/NftFarmStrategyStructs.sol";
import { NftDestinationPool } from "contracts/libraries/NftDestinationPool.sol";
import { NftPoolKey } from "contracts/structs/NftLiquidityStructs.sol";
import { NftKey } from "contracts/structs/NftSettingsStructs.sol";
import { NftZapIn } from "contracts/structs/NftZapStructs.sol";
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

/// @title NftPositionModule
/// @notice Plans NFT liquidity positions (V3 and V4 position managers, and,
/// as a second instance, ERC-6909 positions) for the position-module cores,
/// with MultiFarmStrategy's claim and compound legs.
///
/// Identity: (manager, token id) in the shared NFT namespace, so a position
/// has one policy slot whatever kind tag reaches it. A destination is
/// identified like the legacy registry identifies it, by (farm, PoolId,
/// pool): V4-style managers report a PoolId; V3-style managers report the
/// pool through the manager's factory.
contract NftPositionModule is PositionModuleBase {
    INftZapLib public immutable nftZapLib;
    MultiCompoundSettingsRegistry public immutable legacyMultiCompound;
    ExitDelaySettingsRegistry public immutable legacyExitDelays;

    bytes32 internal constant HARVESTED = keccak256(
        "SickleHarvestedNft(address,address,uint256,address,uint256)"
    );
    bytes32 internal constant COMPOUNDED = keccak256(
        "SickleCompoundedNft(address,address,uint256,address,uint256)"
    );
    bytes32 internal constant WITHDREW =
        keccak256("SickleWithdrewNft(address,address,uint256,address,uint256)");
    bytes32 internal constant DEPOSITED = keccak256(
        "SickleDepositedNft(address,address,uint256,address,uint256)"
    );

    error DepositPositionMismatch();
    error DepositPositionNotControlled(address nftOwner);
    error DestinationPoolNotDeclared();
    error SourceFarmMismatch();

    /// @param kind PositionKinds.NFT, or PositionKinds.ERC6909 for the
    /// instance bound to Erc6909FarmStrategy.
    /// @param farmStrategy NftFarmStrategy, or Erc6909FarmStrategy: the fee
    /// key of the kind's exits.
    constructor(
        bytes32 kind,
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        NftFarmStrategy farmStrategy,
        INftZapLib nftZapLib_,
        MultiCompoundSettingsRegistry legacyMultiCompound_,
        ExitDelaySettingsRegistry legacyExitDelays_
    )
        PositionModuleBase(
            kind, factory_, connectorRegistry_, address(farmStrategy)
        )
    {
        _checkLegacy(factory_, address(legacyMultiCompound_));
        _checkLegacy(factory_, address(legacyExitDelays_));
        nftZapLib = nftZapLib_;
        legacyMultiCompound = legacyMultiCompound_;
        legacyExitDelays = legacyExitDelays_;
    }

    function destinationNeedsLink() external pure override returns (bool) {
        return true;
    }

    /* Identity */

    function settingsKey(
        bytes calldata position
    ) external pure override returns (bytes32, bytes32) {
        NftPosition memory p = _decode(position);
        return (PositionKinds.NFT_NS, keccak256(abi.encode(p.nft, p.tokenId)));
    }

    function targetIdOf(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bytes32) {
        return _targetId(_target(sickle, _decode(position)));
    }

    /// @dev The NFT key carries no farm, so a link binds the farm rewards are
    /// claimed from, and a keeper claim must name it.
    function sourceBinding(
        bytes calldata position,
        bytes calldata linkInput
    ) external pure override returns (bytes32) {
        NftPosition memory p = _decode(position);
        if (linkInput.length != 0) revert InvalidPosition();
        return keccak256(abi.encode(p.farm));
    }

    /* Keeper checks */

    function checkSource(
        Sickle,
        bytes calldata position,
        bytes32 binding,
        bytes calldata
    ) external view override {
        NftPosition memory p = _decode(position);
        if (keccak256(abi.encode(p.farm)) != binding) {
            revert SourceFarmMismatch();
        }
        _connector(p.farm.stakingContract);
    }

    /// @dev MultiFarmStrategy's destination checks: the zap adds to exactly
    /// this NFT, which the Sickle (or its owner) holds or has staked.
    function checkDestination(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override {
        NftPosition memory p = _decode(position);
        (NftZapIn memory zap,,) = abi.decode(deposit, (NftZapIn, bytes, bool));
        _checkZap(p, zap);
        address nftOwner = p.nft.ownerOf(p.tokenId);
        if (nftOwner != address(sickle) && nftOwner != sickle.owner()) {
            bool staked = INftFarmConnector(_connector(p.farm.stakingContract))
                .isStaked(address(sickle), p);
            if (!staked) revert DepositPositionNotControlled(nftOwner);
        }
    }

    /* Plans */

    function compoundLabel(
        bytes calldata position
    ) external pure override returns (address, uint256) {
        NftPosition memory p = _decode(position);
        return (p.farm.stakingContract, p.farm.poolIndex);
    }

    /// @param claim abi.encode(SimpleNftHarvest).
    function planClaim(
        Sickle sickle,
        bytes calldata position,
        bytes calldata claim,
        bool compounding,
        address labelFarm,
        uint256 labelIndex
    ) external view override returns (Step[] memory steps, Log[] memory logs) {
        NftPosition memory p = _decode(position);
        SimpleNftHarvest memory harvest = abi.decode(claim, (SimpleNftHarvest));
        steps = _one(_claim(p, harvest));
        logs = _oneLog(
            compounding && labelFarm != address(0)
                ? _event(COMPOUNDED, sickle, p, labelFarm, labelIndex)
                : _event(
                    HARVESTED,
                    sickle,
                    p,
                    p.farm.stakingContract,
                    p.farm.poolIndex
                )
        );
    }

    /// @param deposit abi.encode(NftZapIn zap, bytes depositExtraData, bool
    /// compoundInPlace). Out of place, the NFT is unstaked first and staked
    /// again after the sweep, as MultiFarmStrategy does.
    function planCompoundInto(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override returns (CompoundPlan memory plan) {
        NftPosition memory p = _decode(position);
        (NftZapIn memory zap, bytes memory extraData, bool inPlace) =
            abi.decode(deposit, (NftZapIn, bytes, bool));
        _checkZap(p, zap);
        plan.add = _one(
            Step(address(nftZapLib), abi.encodeCall(INftZapLib.zapIn, (zap)))
        );
        if (!inPlace) {
            address connector = _connector(p.farm.stakingContract);
            plan.pre = _one(
                Step(
                    connector,
                    abi.encodeCall(
                        INftFarmConnector.withdrawNft, (p, extraData)
                    )
                )
            );
            plan.preLogs = _oneLog(
                _event(
                    WITHDREW,
                    sickle,
                    p,
                    p.farm.stakingContract,
                    p.farm.poolIndex
                )
            );
            plan.post = _one(
                Step(
                    connector,
                    abi.encodeCall(
                        INftFarmConnector.depositExistingNft, (p, extraData)
                    )
                )
            );
            plan.postLogs = _oneLog(
                _event(
                    DEPOSITED,
                    sickle,
                    p,
                    p.farm.stakingContract,
                    p.farm.poolIndex
                )
            );
        }
    }

    /* Legacy */

    function legacyLink(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bool, PositionLink memory l) {
        NftPosition memory p = _decode(position);
        MultiCompoundConfig memory config =
            legacyMultiCompound.getNftConfig(NftKey(sickle, p.nft, p.tokenId));
        if (!config.enabled) return (true, l);
        l = PositionLink(
            true,
            _targetId(
                CompoundTarget(
                    config.target, config.targetPoolId, config.targetPool
                )
            ),
            keccak256(abi.encode(config.source))
        );
        return (true, l);
    }

    function legacyExitDelay(
        Sickle sickle,
        bytes calldata position
    ) external view override returns (bool, uint8) {
        NftPosition memory p = _decode(position);
        return (
            true,
            legacyExitDelays.getNftExitDelay(NftKey(sickle, p.nft, p.tokenId))
        );
    }

    /* Internal */

    /// @dev ExitBatchStrategy._exitNft's legs and order.
    function _claim(
        NftPosition memory p,
        SimpleNftHarvest memory harvest
    ) private view returns (Step memory) {
        return Step(
            _connector(p.farm.stakingContract),
            abi.encodeCall(
                INftFarmConnector.claim,
                (
                    p,
                    harvest.rewardTokens,
                    harvest.amount0Max,
                    harvest.amount1Max,
                    harvest.extraData
                )
            )
        );
    }

    function _checkZap(
        NftPosition memory p,
        NftZapIn memory zap
    ) private pure {
        if (
            zap.addLiquidityParams.nft != p.nft
                || zap.addLiquidityParams.tokenId != p.tokenId
        ) revert DepositPositionMismatch();
    }

    /// @dev The legacy CompoundTarget of a destination. A V4-style connector
    /// derives a PoolId without a factory; a V3-style one reports the pool
    /// given the manager's factory. Managers that expose no factory (the
    /// Shadow-style CL managers) use the factory of the pool the destination's
    /// own legacy opt-in declares, and that pool itself when it exposes none
    /// either. Every deposit still goes into the exact NFT the keeper names,
    /// after the custody check.
    function _target(
        Sickle sickle,
        NftPosition memory p
    ) private view returns (CompoundTarget memory) {
        INftLiquidityConnector connector =
            INftLiquidityConnector(_connector(address(p.nft)));
        try connector.positionPoolKey(
            address(0), address(p.nft), p.tokenId
        ) returns (
            NftPoolKey memory key
        ) {
            if (key.poolId != bytes32(0)) {
                return CompoundTarget(p.farm, key.poolId, address(0));
            }
        } catch { }
        address declared = _declaredPool(sickle, p);
        address pool =
            NftDestinationPool.derive(connector, p.nft, p.tokenId, declared);
        if (pool == address(0)) pool = declared;
        if (pool == address(0)) revert DestinationPoolNotDeclared();
        return CompoundTarget(p.farm, bytes32(0), pool);
    }

    /// @dev Only a destination's own opt-in declares its pool. One that claims
    /// from another farm is a source, and declares the pool it compounds into.
    function _declaredPool(
        Sickle sickle,
        NftPosition memory p
    ) private view returns (address) {
        MultiCompoundConfig memory config =
            legacyMultiCompound.getNftConfig(NftKey(sickle, p.nft, p.tokenId));
        if (
            !config.enabled || config.targetPoolId != bytes32(0)
                || config.target.stakingContract != p.farm.stakingContract
                || config.target.poolIndex != p.farm.poolIndex
                || config.source.stakingContract != p.farm.stakingContract
                || config.source.poolIndex != p.farm.poolIndex
        ) return address(0);
        return config.targetPool;
    }

    function _decode(
        bytes calldata position
    ) private pure returns (NftPosition memory p) {
        p = abi.decode(position, (NftPosition));
        if (address(p.nft) == address(0) || p.tokenId == 0) {
            revert InvalidPosition();
        }
    }

    function _targetId(
        CompoundTarget memory target
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(PositionKinds.LEGACY_TARGET, target));
    }

    function _event(
        bytes32 signature,
        Sickle sickle,
        NftPosition memory p,
        address stakingContract,
        uint256 poolIndex
    ) private pure returns (Log memory) {
        return _log(
            signature,
            sickle,
            _addr(address(p.nft)),
            bytes32(p.tokenId),
            abi.encode(stakingContract, poolIndex)
        );
    }
}
