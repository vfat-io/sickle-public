// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { IEkuboDeposit } from "contracts/interfaces/IAutoDeposit.sol";

import {
    EkuboAutoDepositRegistry
} from "contracts/EkuboAutoDepositRegistry.sol";

import { InvalidEntry } from "contracts/structs/AutoDepositStructs.sol";

import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {
    StrategyModule,
    SickleFactory,
    Sickle
} from "contracts/modules/StrategyModule.sol";
import { legValue } from "contracts/structs/StrategyBatchStructs.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EkuboSettingsRegistry } from "contracts/EkuboSettingsRegistry.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import {
    EkuboFarmStrategyEvents
} from "contracts/events/EkuboFarmStrategyEvents.sol";
import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";
import {
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { IEkuboZapLib } from "contracts/interfaces/libraries/IEkuboZapLib.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import {
    INftTransferLib
} from "contracts/interfaces/libraries/INftTransferLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import {
    EkuboAddLiquidity,
    EkuboCompound,
    EkuboHarvest,
    EkuboIncrease,
    EkuboKey,
    EkuboMove,
    EkuboPosition,
    EkuboPriceBounds,
    EkuboRange,
    EkuboRebalance,
    EkuboWithdraw,
    EkuboZapIn
} from "contracts/structs/EkuboStructs.sol";
import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";
import {
    IEkuboSettingsLib
} from "contracts/interfaces/libraries/IEkuboSettingsLib.sol";

/// @notice Fee descriptors, identical to NftFarmStrategyFees. The fee policy
/// key is (EkuboFarmStrategy address, descriptor), so plans set these rates
/// for this strategy separately.
library EkuboFarmStrategyFees {
    bytes4 constant Deposit = bytes4(keccak256("FarmDepositFee"));
    bytes4 constant Harvest = bytes4(keccak256("FarmHarvestFee"));
    bytes4 constant Compound = bytes4(keccak256("FarmCompoundFee"));
    bytes4 constant Withdraw = bytes4(keccak256("FarmWithdrawFee"));
    bytes4 constant HarvestFor = bytes4(keccak256("FarmHarvestForFee"));
    bytes4 constant CompoundFor = bytes4(keccak256("FarmCompoundForFee"));
    bytes4 constant RebalanceLow = bytes4(keccak256("RebalanceLowFee"));
    bytes4 constant RebalanceMid = bytes4(keccak256("RebalanceMidFee"));
    bytes4 constant RebalanceHigh = bytes4(keccak256("RebalanceHighFee"));
}

/// @title EkuboFarmStrategy
/// @notice Sickle strategy for Ekubo v3 liquidity positions, covering every
/// pool type and extension, through the Positions NFT.
///
/// Why a separate strategy. NftFarmStrategy identifies a
/// position by NFT id and carries int24 ticks. An Ekubo NFT stores neither
/// pool nor range, can hold many ranges in many pools, and uses int32 ticks.
/// Here a position is the full EkuboPosition (Positions, tokenId, pool key,
/// native ticks), supplied by the caller and proved against Ekubo on every
/// use. Nothing is recorded per NFT, so an NFT minted anywhere (vfat, Ekubo's
/// UI, Fynd, another contract) works from the moment it is transferred in.
///
/// Custody. The Sickle holds the NFT itself; there is no farm. Positions
/// contracts are authenticated by ConnectorRegistry: `connectorOf(positions)`
/// must resolve, and the connector must be a whitelisted Sickle target. No
/// pool or extension is listed anywhere.
///
/// Never burns. One NFT can hold ranges this strategy has never seen and
/// cannot enumerate. A burn would leave them in Core under an id that only
/// the original minter can recreate. NFTs are therefore never burned: an
/// emptied NFT stays in the Sickle, or goes to the owner through
/// simpleWithdraw/simpleExit. Each owner or keeper action affects only the
/// range it names.
///
/// Keepers (Automation.executeFor, Sickle first argument): operations on
/// existing positions use the consented EkuboKey in EkuboSettingsRegistry.
/// A rebalance re-deposits into the same NFT and pool. AutoDeposit requires
/// current AUTO_DEPOSIT consent and a saved order in EkuboAutoDepositRegistry
/// that authorizes wallet funding and may authorize minting a new NFT.
contract EkuboFarmStrategy is
    StrategyModule,
    IEkuboDeposit,
    EkuboFarmStrategyEvents
{
    using EkuboPositionLib for EkuboPosition;

    uint256 constant REBALANCE_LOW_FEE_PPM = 500; // 0.05%
    uint256 constant REBALANCE_MID_FEE_PPM = 3000; // 0.3%

    error InvalidTarget();
    error IncompleteWithdrawal(uint128 remaining);
    error KeeperWalletPullNotAllowed();
    error ArrayLengthMismatch();

    struct Libraries {
        EkuboAutoDepositRegistry autoDepositRegistry;
        ITransferLib transferLib;
        ISwapLib swapLib;
        IFeesLib feesLib;
        IEkuboZapLib ekuboZapLib;
        INftTransferLib nftTransferLib;
        IEkuboSettingsLib settingsLib;
    }

    ITransferLib private immutable transferLib;
    ISwapLib private immutable swapLib;
    IFeesLib private immutable feesLib;
    IEkuboZapLib private immutable ekuboZapLib;
    INftTransferLib private immutable nftTransferLib;
    EkuboSettingsRegistry public immutable settingsRegistry;
    IEkuboSettingsLib public immutable settingsLib;
    /// @notice Fee policy key in both direct and batched execution.
    address public immutable strategyAddress;

    EkuboAutoDepositRegistry public immutable autoDepositRegistry;

    constructor(
        SickleFactory factory,
        ConnectorRegistry connectorRegistry,
        EkuboSettingsRegistry settingsRegistry_,
        Libraries memory libraries
    ) StrategyModule(factory, connectorRegistry) {
        autoDepositRegistry = libraries.autoDepositRegistry;
        if (
            address(autoDepositRegistry) != address(0)
                && (autoDepositRegistry.factory() != factory
                    || autoDepositRegistry.connectorRegistry()
                        != connectorRegistry)
        ) revert InvalidEntry();
        transferLib = libraries.transferLib;
        swapLib = libraries.swapLib;
        feesLib = libraries.feesLib;
        ekuboZapLib = libraries.ekuboZapLib;
        nftTransferLib = libraries.nftTransferLib;
        settingsRegistry = settingsRegistry_;
        settingsLib = libraries.settingsLib;
        strategyAddress = address(this);
    }

    modifier onlyApprovedFor(
        Sickle sickle
    ) {
        _requireApproved(sickle);
        _;
    }

    /* Owner: zap actions */

    /// @notice Deposit into a new NFT (`tokenId == 0`, minted with the
    /// given salt) or a new range of an NFT the Sickle holds.
    /// @param settings Owner automation consent for the deposited range.
    function deposit(
        EkuboIncrease calldata params,
        EkuboSettings calldata settings,
        address[] calldata sweepTokens,
        address approved,
        bytes32 referralCode
    ) external payable {
        _deposit(
            getOrDeploySickle(msg.sender, approved, referralCode),
            params,
            settings,
            sweepTokens
        );
    }

    function _deposit(
        Sickle sickle,
        EkuboIncrease calldata params,
        EkuboSettings memory settings,
        address[] memory sweepTokens
    ) private returns (EkuboPosition memory) {
        EkuboPosition memory target =
            _resolveTarget(sickle, params.zap.addLiquidityParams);
        _transferIn(sickle, params);
        _zapIn(sickle, params.zap);
        _setSettings(sickle, target, settings);
        _sweep(sickle, sweepTokens);
        emit EkuboDeposited(sickle, _poolId(target), target.tokenId, target);
        return target;
    }

    /// @notice Add liquidity to an existing range. Settings are kept.
    function increase(
        EkuboPosition calldata position,
        EkuboIncrease calldata params,
        address[] calldata sweepTokens
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _requireSameTarget(position, params.zap.addLiquidityParams);
        _transferIn(sickle, params);
        _zapIn(sickle, params.zap);
        _sweep(sickle, sweepTokens);
        emit EkuboIncreased(
            sickle, _poolId(position), position.tokenId, position
        );
    }

    /// @notice Remove part or all of a range. Removing all of it clears its
    /// settings; the NFT stays in the Sickle.
    function decrease(
        EkuboPosition calldata position,
        EkuboWithdraw calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        _zapOut(sickle, position, params, _swapFee(params));
        _sweep(sickle, sweepTokens);
        if (position.liquidity() == 0) {
            _clearSettings(sickle, position);
            emit EkuboExited(
                sickle, _poolId(position), position.tokenId, position
            );
        } else {
            emit EkuboDecreased(
                sickle, _poolId(position), position.tokenId, position
            );
        }
    }

    /// @notice Remove all of a range and clear its settings, without
    /// collecting fees separately (they are collected with the liquidity).
    function withdraw(
        EkuboPosition calldata position,
        EkuboWithdraw calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        _withdrawFull(sickle, position, params, _swapFee(params));
        _sweep(sickle, sweepTokens);
        _clearSettings(sickle, position);
        emit EkuboExited(sickle, _poolId(position), position.tokenId, position);
    }

    function harvest(
        EkuboPosition calldata position,
        EkuboHarvest calldata params
    ) external {
        Sickle sickle = getSickle(msg.sender);
        _harvest(sickle, position, params, EkuboFarmStrategyFees.Harvest);
    }

    /// @notice Collect the range's fees and add them back to the same range.
    function compound(
        EkuboPosition calldata position,
        EkuboCompound calldata params,
        address[] calldata sweepTokens
    ) external {
        _compound(
            getSickle(msg.sender),
            position,
            params,
            sweepTokens,
            EkuboFarmStrategyFees.Compound
        );
    }

    /// @notice Harvest, then remove all of the range, then clear its
    /// settings.
    function exit(
        EkuboPosition calldata position,
        EkuboHarvest calldata harvestParams,
        EkuboWithdraw calldata withdrawParams,
        address[] calldata sweepTokens
    ) external {
        _exit(
            getSickle(msg.sender),
            position,
            harvestParams,
            withdrawParams,
            sweepTokens,
            EkuboFarmStrategyFees.Harvest
        );
    }

    /// @notice Withdraw a range in full and re-deposit into another range of
    /// the same pool and Positions contract: the same NFT, another NFT the
    /// Sickle holds, or a new one. Settings move to the new range.
    function rebalance(
        EkuboRebalance calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        EkuboPosition memory target =
            _resolveTarget(sickle, params.increase.zap.addLiquidityParams);
        if (
            target.positions != params.position.positions
                || !EkuboPositionLib.samePoolKey(
                    target.poolKey, params.position.poolKey
                )
        ) revert InvalidTarget();
        _rebalance(
            sickle, params, target, sweepTokens, EkuboFarmStrategyFees.Harvest
        );
    }

    /// @notice Withdraw a range in full and deposit into any pool or
    /// Positions contract, with new settings.
    function move(
        EkuboMove calldata params,
        EkuboSettings calldata settings,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        if (params.deposit.tokensIn.length != 0) revert InvalidTarget();
        EkuboPosition memory target =
            _resolveTarget(sickle, params.deposit.zap.addLiquidityParams);
        if (target.samePosition(params.position)) revert InvalidTarget();
        if (target.liquidity() != 0) {
            revert EkuboSettingsRegistry.RebalanceTargetOccupied();
        }
        _harvest(
            sickle,
            params.position,
            params.harvest,
            EkuboFarmStrategyFees.Harvest
        );
        _withdrawFull(
            sickle,
            params.position,
            params.withdraw,
            _rebalanceFee(params.position.poolKey.config)
        );
        _zapIn(sickle, params.deposit.zap);
        _singleMulticall(
            sickle,
            address(settingsLib),
            abi.encodeCall(
                IEkuboSettingsLib.transferAfterRebalance,
                (params.position, target)
            )
        );
        _setSettings(sickle, target, settings);
        _sweep(sickle, sweepTokens);
        emit EkuboMoved(
            sickle,
            _poolId(params.position),
            _poolId(target),
            params.position,
            target
        );
    }

    /* Owner: NFT custody */

    /// @notice Transfer an Ekubo NFT minted anywhere into the Sickle, with
    /// settings for the ranges listed. Ranges not listed are held, and the
    /// owner can act on them later.
    function simpleDeposit(
        IEkuboPositions positions,
        uint256 tokenId,
        EkuboRange[] calldata ranges,
        EkuboSettings[] calldata settings,
        address approved,
        bytes32 referralCode
    ) external {
        if (ranges.length != settings.length) revert ArrayLengthMismatch();
        Sickle sickle = getOrDeploySickle(msg.sender, approved, referralCode);
        _connector(positions);
        _singleMulticall(
            sickle,
            address(nftTransferLib),
            abi.encodeCall(
                INftTransferLib.transferErc721FromUser,
                (IERC721(address(positions)), tokenId)
            )
        );
        for (uint256 i; i < ranges.length; ++i) {
            _setSettings(
                sickle, _position(positions, tokenId, ranges[i]), settings[i]
            );
        }
        emit EkuboNftDeposited(sickle, positions, tokenId);
    }

    /// @notice Collect one range's fees to the owner, without swaps.
    function simpleHarvest(
        EkuboPosition calldata position
    ) external {
        Sickle sickle = getSickle(msg.sender);
        _collect(
            sickle,
            position,
            _poolTokens(position),
            EkuboFarmStrategyFees.Harvest
        );
        _sweep(sickle, _poolTokens(position));
        emit EkuboHarvested(
            sickle, _poolId(position), position.tokenId, position
        );
    }

    /// @notice Transfer the NFT, with every range in it, back to the owner,
    /// clearing the listed ranges' settings.
    function simpleWithdraw(
        IEkuboPositions positions,
        uint256 tokenId,
        EkuboRange[] calldata ranges
    ) external {
        _simpleWithdraw(getSickle(msg.sender), positions, tokenId, ranges);
    }

    /// @notice Collect the listed ranges' fees, then transfer the NFT back to
    /// the owner.
    function simpleExit(
        IEkuboPositions positions,
        uint256 tokenId,
        EkuboRange[] calldata ranges,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        for (uint256 i; i < ranges.length; ++i) {
            EkuboPosition memory p = _position(positions, tokenId, ranges[i]);
            _collect(sickle, p, _poolTokens(p), EkuboFarmStrategyFees.Harvest);
        }
        _sweep(sickle, sweepTokens);
        _simpleWithdraw(sickle, positions, tokenId, ranges);
    }

    /* Keeper: Automation.executeFor routes these only after owner action
       consent and automator permission checks. */

    function harvestFor(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboHarvest calldata params
    ) external onlyApprovedFor(sickle) {
        settingsRegistry.validateHarvestFor(EkuboKey(sickle, position));
        _harvest(sickle, position, params, EkuboFarmStrategyFees.HarvestFor);
    }

    function compoundFor(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboCompound calldata params,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        settingsRegistry.validateCompoundFor(EkuboKey(sickle, position));
        _compound(
            sickle,
            position,
            params,
            sweepTokens,
            EkuboFarmStrategyFees.CompoundFor
        );
    }

    function exitFor(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboHarvest calldata harvestParams,
        EkuboWithdraw calldata withdrawParams,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        settingsRegistry.validateExitFor(EkuboKey(sickle, position));
        _exit(
            sickle,
            position,
            harvestParams,
            withdrawParams,
            sweepTokens,
            EkuboFarmStrategyFees.HarvestFor
        );
    }

    function rebalanceFor(
        Sickle sickle,
        EkuboRebalance calldata params,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        _rebalanceFor(sickle, params, sweepTokens, EkuboPriceBounds(0, 0));
    }

    /// @notice `rebalanceFor` for calldata built for one pool price window.
    /// The window is checked before the harvest, withdrawal and swaps, so a
    /// stale quote reverts cheaply (see ShiftMath's price guard).
    function boundedRebalanceFor(
        Sickle sickle,
        EkuboRebalance calldata params,
        address[] calldata sweepTokens,
        EkuboPriceBounds calldata bounds
    ) external onlyApprovedFor(sickle) {
        _rebalanceFor(sickle, params, sweepTokens, bounds);
    }

    /* Private: flows */

    function _rebalanceFor(
        Sickle sickle,
        EkuboRebalance calldata params,
        address[] calldata sweepTokens,
        EkuboPriceBounds memory bounds
    ) private {
        EkuboAddLiquidity calldata add = params.increase.zap.addLiquidityParams;
        _connector(params.position.positions);
        settingsRegistry.validateRebalanceFor(
            EkuboKey(sickle, params.position),
            add.position,
            bounds,
            add.amount0Min,
            add.amount1Min
        );
        _rebalance(
            sickle,
            params,
            add.position,
            sweepTokens,
            EkuboFarmStrategyFees.HarvestFor
        );
    }

    function _rebalance(
        Sickle sickle,
        EkuboRebalance calldata params,
        EkuboPosition memory target,
        address[] calldata sweepTokens,
        bytes4 harvestFee
    ) private {
        if (target.samePosition(params.position)) revert InvalidTarget();
        if (target.liquidity() != 0) {
            revert EkuboSettingsRegistry.RebalanceTargetOccupied();
        }
        _harvest(sickle, params.position, params.harvest, harvestFee);
        _withdrawFull(
            sickle,
            params.position,
            params.withdraw,
            _rebalanceFee(params.position.poolKey.config)
        );
        _zapIn(sickle, params.increase.zap);
        _singleMulticall(
            sickle,
            address(settingsLib),
            abi.encodeCall(
                IEkuboSettingsLib.transferAfterRebalance,
                (params.position, target)
            )
        );
        _sweep(sickle, sweepTokens);
        emit EkuboRebalanced(
            sickle,
            _poolId(target),
            params.position.tokenId,
            params.position,
            target
        );
    }

    function _compound(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboCompound calldata params,
        address[] calldata sweepTokens,
        bytes4 fee
    ) private {
        _requireSameTarget(position, params.zap.addLiquidityParams);
        _collect(sickle, position, _poolTokens(position), fee);
        _zapIn(sickle, params.zap);
        _sweep(sickle, sweepTokens);
        emit EkuboCompounded(
            sickle, _poolId(position), position.tokenId, position
        );
    }

    function _exit(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboHarvest calldata harvestParams,
        EkuboWithdraw calldata withdrawParams,
        address[] calldata sweepTokens,
        bytes4 harvestFee
    ) private {
        _harvest(sickle, position, harvestParams, harvestFee);
        _withdrawFull(
            sickle, position, withdrawParams, EkuboFarmStrategyFees.Withdraw
        );
        _sweep(sickle, sweepTokens);
        _clearSettings(sickle, position);
        emit EkuboExited(sickle, _poolId(position), position.tokenId, position);
    }

    /// @dev Swaps are optional. Without them the fee is charged on the
    /// range's own tokens, so a caller cannot choose fee-free token lists.
    function _harvest(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboHarvest calldata params,
        bytes4 fee
    ) private {
        if (params.swaps.length == 0) {
            _collect(sickle, position, _poolTokens(position), fee);
        } else {
            address[] memory targets = new address[](3);
            bytes[] memory data = new bytes[](3);
            targets[0] = _connector(position.positions);
            data[0] = abi.encodeCall(IEkuboConnector.collectFees, (position));
            targets[1] = address(swapLib);
            data[1] = abi.encodeCall(ISwapLib.swapMultiple, (params.swaps));
            targets[2] = address(feesLib);
            data[2] = abi.encodeCall(
                IFeesLib.chargeFees, (strategyAddress, fee, params.outputTokens)
            );
            sickle.multicall(targets, data);
        }
        if (params.sweepTokens.length != 0) _sweep(sickle, params.sweepTokens);
        emit EkuboHarvested(
            sickle, _poolId(position), position.tokenId, position
        );
    }

    function _collect(
        Sickle sickle,
        EkuboPosition memory position,
        address[] memory feeTokens,
        bytes4 fee
    ) private {
        address[] memory targets = new address[](2);
        bytes[] memory data = new bytes[](2);
        targets[0] = _connector(position.positions);
        data[0] = abi.encodeCall(IEkuboConnector.collectFees, (position));
        targets[1] = address(feesLib);
        data[1] = abi.encodeCall(
            IFeesLib.chargeFees, (strategyAddress, fee, feeTokens)
        );
        sickle.multicall(targets, data);
    }

    /// @dev The removal must name `position` and leave it empty. Checked on
    /// Core's liquidity after the removal, not on the requested amount.
    function _withdrawFull(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboWithdraw calldata params,
        bytes4 fee
    ) private {
        _zapOut(sickle, position, params, fee);
        uint128 remaining = position.liquidity();
        if (remaining != 0) revert IncompleteWithdrawal(remaining);
    }

    function _zapOut(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboWithdraw calldata params,
        bytes4 fee
    ) private {
        if (!position.samePosition(params.zap.removeLiquidityParams.position)) {
            revert InvalidTarget();
        }
        _connector(position.positions);
        address[] memory targets = new address[](2);
        bytes[] memory data = new bytes[](2);
        targets[0] = address(ekuboZapLib);
        data[0] = abi.encodeCall(IEkuboZapLib.zapOut, (params.zap));
        targets[1] = address(feesLib);
        data[1] = abi.encodeCall(
            IFeesLib.chargeFees,
            (
                strategyAddress,
                fee,
                params.zap.swaps.length == 0
                    ? _poolTokens(position)
                    : params.tokensOut
            )
        );
        sickle.multicall(targets, data);
    }

    function _zapIn(
        Sickle sickle,
        EkuboZapIn calldata zap
    ) private {
        _singleMulticall(
            sickle,
            address(ekuboZapLib),
            abi.encodeCall(IEkuboZapLib.zapIn, (zap))
        );
    }

    function _transferIn(
        Sickle sickle,
        EkuboIncrease calldata params
    ) private {
        bytes4 fee = params.zap.swaps.length != 0
            ? EkuboFarmStrategyFees.Deposit
            : bytes4(0);
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = address(transferLib);
        data[0] = abi.encodeCall(
            ITransferLib.transferTokensFromUser,
            (params.tokensIn, params.amountsIn, strategyAddress, fee)
        );
        uint256 value =
            legValue(strategyAddress, params.tokensIn, params.amountsIn);
        sickle.multicall{ value: value }(targets, data);
    }

    function _simpleWithdraw(
        Sickle sickle,
        IEkuboPositions positions,
        uint256 tokenId,
        EkuboRange[] calldata ranges
    ) private {
        _connector(positions);
        _singleMulticall(
            sickle,
            address(nftTransferLib),
            abi.encodeCall(
                INftTransferLib.transferErc721ToUser,
                (IERC721(address(positions)), tokenId)
            )
        );
        for (uint256 i; i < ranges.length; ++i) {
            _clearSettings(sickle, _position(positions, tokenId, ranges[i]));
        }
        emit EkuboNftWithdrawn(sickle, positions, tokenId);
    }

    function _sweep(
        Sickle sickle,
        address[] memory sweepTokens
    ) private {
        if (sweepTokens.length == 0) return;
        _singleMulticall(
            sickle,
            address(transferLib),
            abi.encodeCall(ITransferLib.transferTokensToUser, (sweepTokens))
        );
    }

    function _clearSettings(
        Sickle sickle,
        EkuboPosition memory position
    ) private {
        _singleMulticall(
            sickle,
            address(settingsLib),
            abi.encodeCall(IEkuboSettingsLib.clearAfterExit, (position))
        );
    }

    function _setSettings(
        Sickle sickle,
        EkuboPosition memory position,
        EkuboSettings memory settings
    ) private {
        _singleMulticall(
            sickle,
            address(settingsLib),
            abi.encodeCall(
                IEkuboSettingsLib.setAfterDeposit, (position, settings)
            )
        );
    }

    function _singleMulticall(
        Sickle sickle,
        address target,
        bytes memory callData
    ) private {
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = target;
        data[0] = callData;
        sickle.multicall(targets, data);
    }

    /* Private: identity */

    /// @dev Authenticates the Positions contract: ConnectorRegistry reverts
    /// for an unregistered target.
    function _connector(
        IEkuboPositions positions
    ) private view returns (address) {
        return connectorRegistry.connectorOf(address(positions));
    }

    /// @dev The position a deposit creates or grows. A mint's token id is
    /// `saltToId(sickle, salt)`, fixed before the call.
    function _resolveTarget(
        Sickle sickle,
        EkuboAddLiquidity calldata add
    ) private view returns (EkuboPosition memory target) {
        target = add.position;
        _connector(target.positions);
        if (target.tokenId == 0) {
            target.tokenId =
                target.positions.saltToId(address(sickle), add.salt);
        }
    }

    /// @dev Increase and compound add liquidity to the existing `position`.
    function _requireSameTarget(
        EkuboPosition calldata position,
        EkuboAddLiquidity calldata add
    ) private view {
        _connector(position.positions);
        if (position.tokenId == 0 || !position.samePosition(add.position)) {
            revert InvalidTarget();
        }
    }

    function _position(
        IEkuboPositions positions,
        uint256 tokenId,
        EkuboRange calldata range
    ) private pure returns (EkuboPosition memory) {
        return EkuboPosition(
            positions, tokenId, range.poolKey, range.tickLower, range.tickUpper
        );
    }

    function _poolTokens(
        EkuboPosition memory position
    ) private pure returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = position.poolKey.token0;
        tokens[1] = position.poolKey.token1;
    }

    function _poolId(
        EkuboPosition memory position
    ) private pure returns (bytes32) {
        return EkuboLib.poolId(position.poolKey);
    }

    function _swapFee(
        EkuboWithdraw calldata params
    ) private pure returns (bytes4) {
        return params.zap.swaps.length != 0
            ? EkuboFarmStrategyFees.Withdraw
            : bytes4(0);
    }

    /// @dev NftFarmStrategy's tiers on the pool fee in millionths. Pools
    /// with a zero pool fee (SignedExclusiveSwap, Ve33, Oracle) are Low.
    function _rebalanceFee(
        bytes32 config
    ) private pure returns (bytes4) {
        uint256 fee = EkuboPositionLib.feePpm(config);
        if (fee <= REBALANCE_LOW_FEE_PPM) {
            return EkuboFarmStrategyFees.RebalanceLow;
        }
        if (fee <= REBALANCE_MID_FEE_PPM) {
            return EkuboFarmStrategyFees.RebalanceMid;
        }
        return EkuboFarmStrategyFees.RebalanceHigh;
    }

    function depositFor(
        Sickle sickle,
        uint256 id,
        EkuboIncrease calldata params
    ) external override onlyApprovedFor(sickle) {
        (
            uint256 before_,
            EkuboSettings memory settings,
            address[] memory sweeps
        ) = autoDepositRegistry.beforeDeposit(sickle, id, params);
        EkuboPosition memory result = _deposit(sickle, params, settings, sweeps);
        autoDepositRegistry.afterDeposit(id, before_, result.tokenId);
    }
}
