// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { INftFarmConnector } from "contracts/interfaces/INftFarmConnector.sol";
import {
    IErc6909LiquidityConnector
} from "contracts/interfaces/IErc6909LiquidityConnector.sol";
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
import { CompoundTarget } from "contracts/structs/MultiFarmStrategyStructs.sol";
import {
    NftPosition,
    SimpleNftHarvest
} from "contracts/structs/NftFarmStrategyStructs.sol";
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

/// @title Erc6909PositionModule
/// @notice Standalone planner for ERC-6909 range-share LP positions (for
/// example Fables hooks on Robinhood). Kept independent from NftPositionModule
/// so fleet-wide ERC-721 NftPositionModule bytecode stays unchanged across
/// chains that do not deploy ERC-6909 positions.
///
/// Custody: verifies destination control through
/// IErc6909LiquidityConnector.positionLiquidityOf for the Sickle (falling back
/// to INftFarmConnector.isStaked when the Sickle holds zero shares directly,
/// for custodial staking) and never calls ERC-721 ownerOf.
///
/// Kind discrimination: linking, legacy-read, keeper-check, and planning paths
/// require the registered LP connector to implement
/// IErc6909LiquidityConnector.positionLiquidityOf (96-byte return), rejecting
/// ERC-721 managers, empty connector code, malformed returns, and unexpected
/// revert data fail-closed as PositionKindMismatch.
///
/// Identity: (ledger, range id) stays pure in the shared NFT_NS namespace so
/// PositionPolicyRegistry.onRebalance preserves predecessor records across
/// generations without migrating the policy registry.
contract Erc6909PositionModule is PositionModuleBase {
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
    error PositionKindMismatch();

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        NftFarmStrategy erc6909FarmStrategy,
        INftZapLib nftZapLib_,
        MultiCompoundSettingsRegistry legacyMultiCompound_,
        ExitDelaySettingsRegistry legacyExitDelays_
    )
        PositionModuleBase(
            PositionKinds.ERC6909,
            factory_,
            connectorRegistry_,
            address(erc6909FarmStrategy)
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

    /// @dev Pure decoding into the shared NFT namespace so
    /// PositionPolicyRegistry.onRebalance preserves predecessor records for
    /// ERC-6909 slots without migrating the policy registry.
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
        NftPosition memory p = _decode(position);
        _requireErc6909(address(sickle), p);
        return _targetId(_target(sickle, p));
    }

    function sourceBinding(
        bytes calldata position,
        bytes calldata linkInput
    ) external view override returns (bytes32) {
        NftPosition memory p = _decode(position);
        if (linkInput.length != 0) revert InvalidPosition();
        _requireErc6909(address(0), p);
        return keccak256(abi.encode(p.farm));
    }

    /* Keeper checks */

    function checkSource(
        Sickle sickle,
        bytes calldata position,
        bytes32 binding,
        bytes calldata
    ) external view override {
        NftPosition memory p = _decode(position);
        _requireErc6909(address(sickle), p);
        if (keccak256(abi.encode(p.farm)) != binding) {
            revert SourceFarmMismatch();
        }
        _connector(p.farm.stakingContract);
    }

    /// @dev Verifies the destination is an ERC-6909 range controlled by the
    /// Sickle (holding positive shares directly, or staked in a
    /// custody-taking farm connector) without calling ERC-721 ownerOf.
    function checkDestination(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override {
        NftPosition memory p = _decode(position);
        uint128 liquidity = _requireErc6909(address(sickle), p);
        (NftZapIn memory zap,,) = abi.decode(deposit, (NftZapIn, bytes, bool));
        _checkZap(p, zap);
        if (liquidity == 0) {
            bool staked = INftFarmConnector(_connector(p.farm.stakingContract))
                .isStaked(address(sickle), p);
            if (!staked) revert DepositPositionNotControlled(address(0));
        }
    }

    /* Plans */

    function compoundLabel(
        bytes calldata position
    ) external view override returns (address, uint256) {
        NftPosition memory p = _decode(position);
        _requireErc6909(address(0), p);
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
        _requireErc6909(address(sickle), p);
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
    /// compoundInPlace). Out of place, the range is unstaked first and staked
    /// again after the sweep.
    function planCompoundInto(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override returns (CompoundPlan memory plan) {
        NftPosition memory p = _decode(position);
        _requireErc6909(address(sickle), p);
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
        _requireErc6909(address(sickle), p);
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
        _requireErc6909(address(sickle), p);
        return (
            true,
            legacyExitDelays.getNftExitDelay(NftKey(sickle, p.nft, p.tokenId))
        );
    }

    /* Internal */

    /// @dev Requires the registered LP connector to implement
    /// IErc6909LiquidityConnector.positionLiquidityOf and return 96 bytes
    /// `(int24, int24, uint128)`. Empty connector code, missing selector,
    /// malformed length, or revert data all fail closed as
    /// PositionKindMismatch.
    function _requireErc6909(
        address holder,
        NftPosition memory p
    ) private view returns (uint128 liquidity) {
        address connector = _connector(address(p.nft));
        if (connector.code.length == 0) revert PositionKindMismatch();
        (bool ok, bytes memory result) = connector.staticcall(
            abi.encodeCall(
                IErc6909LiquidityConnector.positionLiquidityOf,
                (address(p.nft), holder, p.tokenId)
            )
        );
        if (!ok || result.length != 96) revert PositionKindMismatch();
        (,, liquidity) = abi.decode(result, (int24, int24, uint128));
    }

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
        address pool;
        try p.nft.factory() returns (address poolFactory) {
            try connector.positionPoolKey(
                poolFactory, address(p.nft), p.tokenId
            ) returns (
                NftPoolKey memory key
            ) {
                pool = key.poolAddress;
            } catch { }
        } catch { }
        if (pool == address(0)) pool = _declaredPool(sickle, p);
        if (pool == address(0)) revert DestinationPoolNotDeclared();
        return CompoundTarget(p.farm, bytes32(0), pool);
    }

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
