// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Farm } from "contracts/structs/FarmStrategyStructs.sol";
import { IBinDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import { BinAutoDepositRegistry } from "contracts/BinAutoDepositRegistry.sol";
import { InvalidEntry } from "contracts/structs/AutoDepositStructs.sol";

import { ILBPair } from "contracts/interfaces/external/lfj/ILBPair.sol";

import {
    StrategyModule,
    SickleFactory,
    Sickle
} from "contracts/modules/StrategyModule.sol";
import { legValue } from "contracts/structs/StrategyBatchStructs.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IBinFarmConnector } from "contracts/interfaces/IBinFarmConnector.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";
import { IBinZapLib } from "contracts/interfaces/libraries/IBinZapLib.sol";
import { LbTokenTransferLib } from "contracts/libraries/LbTokenTransferLib.sol";
import { BinSettingsRegistry } from "contracts/BinSettingsRegistry.sol";
import { BinKey, BinSettings } from "contracts/structs/BinSettingsStructs.sol";
import {
    BinFarmStrategyEvents
} from "contracts/events/BinFarmStrategyEvents.sol";
import {
    BinPosition,
    BinDeposit,
    BinIncrease,
    BinWithdraw,
    BinHarvest,
    BinCompound,
    BinRebalance,
    BinMove,
    SimpleBinHarvest,
    BinZapIn,
    BinZapOut,
    BinRemoveLiquidity
} from "contracts/structs/BinFarmStrategyStructs.sol";

library BinFarmStrategyFees {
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

contract BinFarmStrategy is StrategyModule, IBinDeposit, BinFarmStrategyEvents {
    struct CurrentBins {
        uint256[] ids;
        uint256[] amounts;
    }

    error InvalidParameters();
    error KeeperWalletPullNotAllowed();
    error ArrayLengthMismatch();
    error ActiveIdOutsideBounds();

    struct Libraries {
        BinAutoDepositRegistry autoDepositRegistry;
        ITransferLib transferLib;
        ISwapLib swapLib;
        IFeesLib feesLib;
        IBinZapLib binZapLib;
        LbTokenTransferLib lbTokenTransferLib;
    }

    IBinZapLib private immutable binZapLib;
    ISwapLib private immutable swapLib;
    ITransferLib private immutable transferLib;
    IFeesLib private immutable feesLib;
    LbTokenTransferLib private immutable lbTokenTransferLib;
    BinSettingsRegistry public immutable binSettingsRegistry;
    address public immutable strategyAddress;
    BinAutoDepositRegistry public immutable autoDepositRegistry;

    constructor(
        SickleFactory factory,
        ConnectorRegistry connectorRegistry,
        BinSettingsRegistry binSettingsRegistry_,
        Libraries memory libraries
    ) StrategyModule(factory, connectorRegistry) {
        autoDepositRegistry = libraries.autoDepositRegistry;
        if (
            address(autoDepositRegistry) != address(0)
                && (autoDepositRegistry.factory() != factory
                    || autoDepositRegistry.connectorRegistry()
                        != connectorRegistry)
        ) revert InvalidEntry();
        binZapLib = libraries.binZapLib;
        swapLib = libraries.swapLib;
        transferLib = libraries.transferLib;
        feesLib = libraries.feesLib;
        lbTokenTransferLib = libraries.lbTokenTransferLib;
        binSettingsRegistry = binSettingsRegistry_;
        strategyAddress = address(this);
    }

    modifier onlyApprovedFor(
        Sickle sickle
    ) {
        _requireApproved(sickle);
        _;
    }

    /// @notice Deposits tokens into a Liquidity Book farm
    /// @param params Deposit parameters including farm and zap details
    /// @param settings Owner automation consent for the minted bins
    /// @param expectedBinIds Bin IDs from activeIdDesired and deltaIds; actual
    /// minted IDs may shift within idSlippage
    /// @param sweepTokens Tokens to sweep back to user
    /// @param approved Address approved for automation
    /// @param referralCode Referral code for new sickle deployment
    function deposit(
        BinDeposit calldata params,
        BinSettings calldata settings,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens,
        address approved,
        bytes32 referralCode
    ) external payable {
        if (
            address(params.lbPair)
                != address(params.increase.zap.addLiquidityParams.lbPair)
        ) {
            revert InvalidParameters();
        }
        Sickle sickle = getOrDeploySickle(msg.sender, approved, referralCode);

        (uint256[] memory mintedIds, uint256[] memory liquidityMinted) =
            _depositCore(sickle, params, expectedBinIds);

        _setSettingsAfterMint(
            sickle,
            params.lbPair,
            params.farm.stakingContract,
            params.farm.poolIndex,
            settings,
            mintedIds,
            liquidityMinted
        );

        _sweep(sickle, sweepTokens);

        _emitSickleDepositedBin(
            sickle, params.lbPair, params.farm, mintedIds, liquidityMinted
        );
    }

    function _depositCore(
        Sickle sickle,
        BinDeposit calldata params,
        uint256[] calldata expectedBinIds
    )
        private
        returns (uint256[] memory mintedIds, uint256[] memory liquidityMinted)
    {
        _transferInTokens(sickle, params.increase);

        (mintedIds, liquidityMinted) =
            _zapInAndGetMinted(sickle, params.increase.zap, expectedBinIds);

        _farmLiquidityAction(
            sickle,
            IBinFarmConnector.deposit.selector,
            params.farm,
            params.lbPair,
            mintedIds,
            liquidityMinted,
            params.increase.extraData
        );
    }

    /// @notice Increases an existing bin position
    /// @param position Current position details
    /// @param params Increase parameters
    /// @param expectedBinIds Bin IDs from activeIdDesired and deltaIds
    /// @param sweepTokens Tokens to sweep back to user
    function increase(
        BinPosition calldata position,
        BinIncrease calldata params,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens
    ) external payable {
        _increase(
            getSickle(msg.sender),
            position,
            params,
            expectedBinIds,
            sweepTokens,
            false
        );
    }

    function _increase(
        Sickle sickle,
        BinPosition calldata position,
        BinIncrease calldata params,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens,
        bool keeper
    ) private {
        if (
            address(position.lbPair)
                != address(params.zap.addLiquidityParams.lbPair)
        ) {
            revert InvalidParameters();
        }
        if (!keeper) _transferInTokens(sickle, params);

        (uint256[] memory mintedIds, uint256[] memory liquidityMinted) =
            _zapInAndGetMinted(sickle, params.zap, expectedBinIds);

        _afterMint(sickle, position, mintedIds, liquidityMinted, keeper);

        _depositToFarmDirect(
            sickle, position, mintedIds, liquidityMinted, params.extraData
        );

        _sweep(sickle, sweepTokens);

        emit SickleIncreasedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            mintedIds,
            liquidityMinted
        );
    }

    /// @notice Withdraws from a bin farm position
    /// @param position Position details
    /// @param binIds Bin IDs to withdraw
    /// @param binAmounts Amounts to withdraw per bin
    /// @param params Withdrawal parameters
    /// @param sweepTokens Tokens to sweep back to user
    function withdraw(
        BinPosition calldata position,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        BinWithdraw calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);

        bytes4 fee = params.zap.swaps.length > 0
            ? BinFarmStrategyFees.Withdraw
            : bytes4(0);

        _withdraw(sickle, position, binIds, binAmounts, params, fee, false);

        _sweep(sickle, sweepTokens);
        _clearSettings(sickle, position);

        emit SickleWithdrewBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            binIds,
            binAmounts
        );
    }

    /// @notice Harvests rewards from a bin farm
    /// @param position Position details
    /// @param params Harvest parameters
    function harvest(
        BinPosition calldata position,
        BinHarvest calldata params
    ) external {
        Sickle sickle = getSickle(msg.sender);

        _harvest(sickle, position, params, BinFarmStrategyFees.Harvest);

        emit SickleHarvestedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex
        );
    }

    /// @notice Compounds rewards back into the position
    /// @param position Position details
    /// @param params Compound parameters
    /// @param expectedBinIds Expected bin IDs for compounded liquidity
    /// @param sweepTokens Tokens to sweep back to user
    function compound(
        BinPosition calldata position,
        BinCompound calldata params,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);

        (uint256[] memory mintedIds, uint256[] memory liquidityMinted) = _compound(
            sickle,
            position,
            params,
            expectedBinIds,
            sweepTokens,
            BinFarmStrategyFees.Compound
        );
        _afterMint(sickle, position, mintedIds, liquidityMinted, false);

        _emitSickleCompoundedBin(
            sickle, position.lbPair, position.farm, mintedIds, liquidityMinted
        );
    }

    /// @notice Exits a bin farm position (harvest + withdraw)
    /// @param position Position details
    /// @param binIds Bin IDs to withdraw
    /// @param binAmounts Amounts to withdraw per bin
    /// @param harvestParams Harvest parameters
    /// @param withdrawParams Withdrawal parameters
    /// @param sweepTokens Tokens to sweep back to user
    function exit(
        BinPosition calldata position,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        BinHarvest calldata harvestParams,
        BinWithdraw calldata withdrawParams,
        address[] calldata sweepTokens
    ) external {
        _exit(
            getSickle(msg.sender),
            position,
            binIds,
            binAmounts,
            harvestParams,
            withdrawParams,
            sweepTokens,
            BinFarmStrategyFees.Harvest,
            false
        );
    }

    function _exit(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] memory binIds,
        uint256[] memory binAmounts,
        BinHarvest calldata harvestParams,
        BinWithdraw calldata withdrawParams,
        address[] calldata sweepTokens,
        bytes4 harvestFee,
        bool useCurrentAmounts
    ) private {
        _harvest(sickle, position, harvestParams, harvestFee);
        _withdraw(
            sickle,
            position,
            binIds,
            binAmounts,
            withdrawParams,
            BinFarmStrategyFees.Withdraw,
            useCurrentAmounts
        );
        _sweep(sickle, sweepTokens);
        _clearSettings(sickle, position);
        emit SickleExitedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            binIds,
            binAmounts
        );
    }

    /// @notice Rebalances a bin position to new bins
    /// @param params Rebalance parameters
    /// @param newBinIds Expected new bin IDs after rebalance
    /// @param sweepTokens Tokens to sweep back to user
    function rebalance(
        BinRebalance calldata params,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens
    ) external {
        if (
            address(params.position.lbPair)
                != address(params.increase.zap.addLiquidityParams.lbPair)
        ) revert InvalidParameters();
        Sickle sickle = getSickle(msg.sender);
        CurrentBins memory current =
            _ownerCurrentBins(sickle, params.position, params.currentIds);
        (uint256[] memory mintedIds, uint256[] memory mintedAmounts) = _rebalance(
            sickle,
            params,
            current,
            newBinIds,
            sweepTokens,
            BinFarmStrategyFees.Harvest
        );
        binSettingsRegistry.updateAfterOwnerRebalance(
            _binKey(sickle, params.position),
            mintedIds,
            mintedAmounts,
            params.increase.zap.addLiquidityParams
        );
    }

    function _rebalance(
        Sickle sickle,
        BinRebalance calldata params,
        CurrentBins memory current,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens,
        bytes4 harvestFee
    )
        private
        returns (uint256[] memory mintedIds, uint256[] memory newAmounts)
    {
        bytes4 withdrawFee = _getRebalanceFee(params.position.lbPair);

        _harvest(sickle, params.position, params.harvest, harvestFee);

        _withdraw(
            sickle,
            params.position,
            current.ids,
            current.amounts,
            params.withdraw,
            withdrawFee,
            true
        );

        (mintedIds, newAmounts) =
            _zapInAndGetMinted(sickle, params.increase.zap, newBinIds);

        _depositToFarmDirect(
            sickle,
            params.position,
            mintedIds,
            newAmounts,
            params.increase.extraData
        );

        _sweep(sickle, sweepTokens);

        emit SickleRebalancedBin(
            sickle,
            params.position.lbPair,
            params.position.farm.stakingContract,
            params.position.farm.poolIndex,
            current.ids,
            current.amounts,
            mintedIds,
            newAmounts
        );
    }

    /// @notice Moves a bin position to a different pool/farm
    /// @param params Move parameters including current and new position details
    /// @param settings Owner automation consent for the destination bins
    /// @param newBinIds Expected bin IDs in the new position
    /// @param sweepTokens Tokens to sweep back to user
    function move(
        BinMove calldata params,
        BinSettings calldata settings,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens
    ) external {
        if (
            address(params.deposit.lbPair)
                != address(
                    params.deposit.increase.zap.addLiquidityParams.lbPair
                )
        ) {
            revert InvalidParameters();
        }
        Sickle sickle = getSickle(msg.sender);
        CurrentBins memory current =
            _ownerCurrentBins(sickle, params.position, params.currentIds);

        _harvest(
            sickle, params.position, params.harvest, BinFarmStrategyFees.Harvest
        );

        _withdraw(
            sickle,
            params.position,
            current.ids,
            current.amounts,
            params.withdraw,
            _getRebalanceFee(params.position.lbPair),
            true
        );

        (uint256[] memory mintedIds, uint256[] memory newAmounts) =
            _zapInAndGetMinted(sickle, params.deposit.increase.zap, newBinIds);

        _depositToFarm(sickle, params.deposit, mintedIds, newAmounts);

        _clearSettings(sickle, params.position);
        _setSettingsAfterMint(
            sickle,
            params.deposit.lbPair,
            params.deposit.farm.stakingContract,
            params.deposit.farm.poolIndex,
            settings,
            mintedIds,
            newAmounts
        );

        _sweep(sickle, sweepTokens);

        _emitMovedBin(
            sickle, params, current.ids, current.amounts, mintedIds, newAmounts
        );
    }

    function _emitMovedBin(
        Sickle sickle,
        BinMove calldata params,
        uint256[] memory currentIds,
        uint256[] memory currentAmounts,
        uint256[] memory mintedIds,
        uint256[] memory newAmounts
    ) private {
        emit SickleMovedBin(
            sickle,
            params.position.lbPair,
            params.position.farm.stakingContract,
            params.position.farm.poolIndex,
            params.deposit.lbPair,
            params.deposit.farm.stakingContract,
            params.deposit.farm.poolIndex,
            currentIds,
            currentAmounts,
            mintedIds,
            newAmounts
        );
    }

    /// @notice Simple harvest without swaps
    /// @param position Position details
    /// @param params Simple harvest parameters
    function simpleHarvest(
        BinPosition calldata position,
        SimpleBinHarvest calldata params
    ) external {
        Sickle sickle = getSickle(msg.sender);

        _simpleHarvest(sickle, position, params);

        emit SickleHarvestedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex
        );
    }

    /// @notice Deposits existing LB tokens directly into the strategy
    /// @param position Position details (farm and lbPair)
    /// @param settings Owner automation consent for the deposited bins
    /// @param binIds Bin IDs to deposit
    /// @param binAmounts Amounts to deposit per bin
    /// @param extraData Additional data for farm deposit
    /// @param approved Address approved for automation
    /// @param referralCode Referral code for new sickle deployment
    function simpleDeposit(
        BinPosition calldata position,
        BinSettings calldata settings,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        bytes calldata extraData,
        address approved,
        bytes32 referralCode
    ) external {
        if (binIds.length != binAmounts.length) {
            revert ArrayLengthMismatch();
        }

        Sickle sickle = getOrDeploySickle(msg.sender, approved, referralCode);

        _singleMulticall(
            sickle,
            address(lbTokenTransferLib),
            abi.encodeCall(
                LbTokenTransferLib.transferLbTokensFromUser,
                (position.lbPair, binIds, binAmounts)
            )
        );

        _depositToFarmDirect(sickle, position, binIds, binAmounts, extraData);

        _setSettingsAfterMint(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            settings,
            binIds,
            binAmounts
        );

        emit SickleDepositedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            binIds,
            binAmounts
        );
    }

    /// @notice Withdraws LB tokens directly to the user (without zapping)
    /// @param position Position details
    /// @param binIds Bin IDs to withdraw
    /// @param binAmounts Amounts to withdraw per bin
    /// @param extraData Additional data for farm withdrawal
    function simpleWithdraw(
        BinPosition calldata position,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        bytes calldata extraData
    ) external {
        if (binIds.length != binAmounts.length) {
            revert ArrayLengthMismatch();
        }

        Sickle sickle = getSickle(msg.sender);

        _returnBinShares(sickle, position, binIds, binAmounts, extraData);

        emit SickleWithdrewBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            binIds,
            binAmounts
        );
    }

    /// @notice Claims rewards and returns bin shares without swapping.
    function simpleExit(
        BinPosition calldata position,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        SimpleBinHarvest calldata harvestParams,
        bytes calldata withdrawExtraData
    ) external {
        if (binIds.length != binAmounts.length) revert ArrayLengthMismatch();
        Sickle sickle = getSickle(msg.sender);
        _simpleHarvest(sickle, position, harvestParams);
        _returnBinShares(
            sickle, position, binIds, binAmounts, withdrawExtraData
        );
        emit SickleExitedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex,
            binIds,
            binAmounts
        );
    }

    /* Keeper functions: Automation.executeFor routes these only after owner
       action consent and automator permission checks. */

    function depositFor(
        Sickle sickle,
        uint256 id,
        BinDeposit calldata params,
        uint256[] calldata expectedBinIds
    ) external override onlyApprovedFor(sickle) {
        (BinSettings memory settings, address[] memory sweeps) =
            autoDepositRegistry.beforeDeposit(sickle, id, params);
        (uint256[] memory ids, uint256[] memory amounts) =
            _depositCore(sickle, params, expectedBinIds);
        binSettingsRegistry.setAfterMint(
            BinKey(
                sickle,
                params.lbPair,
                params.farm.stakingContract,
                params.farm.poolIndex
            ),
            settings,
            ids,
            amounts
        );
        if (sweeps.length != 0) {
            _singleMulticall(
                sickle,
                address(transferLib),
                abi.encodeCall(ITransferLib.transferTokensToUser, (sweeps))
            );
        }
        autoDepositRegistry.afterDeposit(id, ids, amounts);
        _emitSickleDepositedBin(
            sickle, params.lbPair, params.farm, ids, amounts
        );
    }

    function harvestFor(
        Sickle sickle,
        BinPosition calldata position,
        BinHarvest calldata params
    ) external onlyApprovedFor(sickle) {
        binSettingsRegistry.validateHarvestFor(_binKey(sickle, position));
        _harvest(sickle, position, params, BinFarmStrategyFees.HarvestFor);
        emit SickleHarvestedBin(
            sickle,
            position.lbPair,
            position.farm.stakingContract,
            position.farm.poolIndex
        );
    }

    function compoundFor(
        Sickle sickle,
        BinPosition calldata position,
        BinCompound calldata params,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        BinKey memory key = _binKey(sickle, position);
        binSettingsRegistry.validateCompoundFor(key);
        (uint256[] memory mintedIds, uint256[] memory mintedAmounts) = _compound(
            sickle,
            position,
            params,
            expectedBinIds,
            sweepTokens,
            BinFarmStrategyFees.CompoundFor
        );
        _afterMint(sickle, position, mintedIds, mintedAmounts, true);
        _emitSickleCompoundedBin(
            sickle, position.lbPair, position.farm, mintedIds, mintedAmounts
        );
    }

    function exitFor(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] calldata binIds,
        uint256[] calldata binAmounts,
        BinHarvest calldata harvestParams,
        BinWithdraw calldata withdrawParams,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        if (binIds.length != binAmounts.length) revert ArrayLengthMismatch();
        BinKey memory key = _binKey(sickle, position);
        CurrentBins memory current =
            _currentBins(sickle, position.lbPair, binIds);
        binSettingsRegistry.validateExitFor(key, current.ids, current.amounts);
        _exit(
            sickle,
            position,
            current.ids,
            current.amounts,
            harvestParams,
            withdrawParams,
            sweepTokens,
            BinFarmStrategyFees.HarvestFor,
            true
        );
    }

    function rebalanceFor(
        Sickle sickle,
        BinRebalance calldata params,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens
    ) external onlyApprovedFor(sickle) {
        _rebalanceFor(sickle, params, newBinIds, sweepTokens, 0, 0);
    }

    function boundedRebalanceFor(
        Sickle sickle,
        BinRebalance calldata params,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens,
        uint24 minActiveId,
        uint24 maxActiveId
    ) external onlyApprovedFor(sickle) {
        if (minActiveId > maxActiveId) revert ActiveIdOutsideBounds();
        _rebalanceFor(
            sickle, params, newBinIds, sweepTokens, minActiveId, maxActiveId
        );
    }

    function _rebalanceFor(
        Sickle sickle,
        BinRebalance calldata params,
        uint256[] calldata newBinIds,
        address[] calldata sweepTokens,
        uint24 minActiveId,
        uint24 maxActiveId
    ) private {
        if (
            address(params.position.lbPair)
                != address(params.increase.zap.addLiquidityParams.lbPair)
        ) revert InvalidParameters();
        BinKey memory key = _binKey(sickle, params.position);
        CurrentBins memory current =
            _currentBins(sickle, params.position.lbPair, params.currentIds);
        uint64 shiftTarget = binSettingsRegistry.validateRebalanceFor(
            key,
            current.ids,
            current.amounts,
            params.increase.zap.addLiquidityParams,
            minActiveId,
            maxActiveId
        );
        (uint256[] memory mintedIds, uint256[] memory mintedAmounts) = _rebalance(
            sickle,
            params,
            current,
            newBinIds,
            sweepTokens,
            BinFarmStrategyFees.HarvestFor
        );
        binSettingsRegistry.updateRangeAfterRebalance(
            key, mintedIds, mintedAmounts, shiftTarget
        );
    }

    /// @dev Owner rebalances and moves withdraw every burnable bin in full,
    /// including bins outside the recorded consent range.
    function _ownerCurrentBins(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] calldata currentIds
    ) private view returns (CurrentBins memory current) {
        current = _currentBins(sickle, position.lbPair, currentIds);
        binSettingsRegistry.validateOwnerFullWithdrawal(
            _binKey(sickle, position), current.ids, current.amounts
        );
    }

    /// @dev The Sickle's burnable share balances in the requested bins.
    function _currentBins(
        Sickle sickle,
        ILBPair lbPair,
        uint256[] calldata ids
    ) private view returns (CurrentBins memory current) {
        (current.ids, current.amounts) = binSettingsRegistry.burnableBalances(
            address(sickle), lbPair, ids
        );
    }

    /// @dev Keeper mints must stay inside the consent range; owner mints
    /// extend it to cover the whole position.
    function _afterMint(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] memory ids,
        uint256[] memory amounts,
        bool keeper
    ) private {
        BinKey memory key = _binKey(sickle, position);
        if (keeper) {
            binSettingsRegistry.validateMinted(key, ids);
        } else {
            binSettingsRegistry.includeAfterOwnerMint(key, ids, amounts);
        }
    }

    function _binKey(
        Sickle sickle,
        BinPosition calldata position
    ) private pure returns (BinKey memory) {
        return BinKey({
            sickle: sickle,
            lbPair: position.lbPair,
            stakingContract: position.farm.stakingContract,
            poolIndex: position.farm.poolIndex
        });
    }

    function _clearSettings(
        Sickle sickle,
        BinPosition calldata position
    ) private {
        binSettingsRegistry.syncAfterOwnerWithdrawal(_binKey(sickle, position));
    }

    function _setSettingsAfterMint(
        Sickle sickle,
        ILBPair lbPair,
        address stakingContract,
        uint256 poolIndex,
        BinSettings calldata settings,
        uint256[] memory ids,
        uint256[] memory amounts
    ) private {
        binSettingsRegistry.setAfterMint(
            BinKey(sickle, lbPair, stakingContract, poolIndex),
            settings,
            ids,
            amounts
        );
    }

    function _transferInTokens(
        Sickle sickle,
        BinIncrease calldata params
    ) private {
        bytes4 fee = params.zap.swaps.length > 0
            ? BinFarmStrategyFees.Deposit
            : bytes4(0);
        _singleMulticallValue(
            sickle,
            address(transferLib),
            abi.encodeCall(
                ITransferLib.transferTokensFromUser,
                (params.tokensIn, params.amountsIn, strategyAddress, fee)
            ),
            legValue(strategyAddress, params.tokensIn, params.amountsIn)
        );
    }

    /// @dev Existing Sickles have a void-returning multicall. Run swaps first,
    /// then snapshot only the bins at the resulting active ID before minting.
    /// BinZapLib verifies that the router mints exactly those bins and amounts.
    function _zapInAndGetMinted(
        Sickle sickle,
        BinZapIn calldata zap,
        uint256[] calldata expectedBinIds
    ) private returns (uint256[] memory mintedIds, uint256[] memory minted) {
        if (zap.swaps.length > 0) {
            _singleMulticall(sickle, address(swapLib), _swapCall(zap.swaps));
        }

        ILBPair lbPair = zap.addLiquidityParams.lbPair;
        int256 activeId = int256(uint256(lbPair.getActiveId()));
        int256[] calldata deltaIds = zap.addLiquidityParams.deltaIds;
        mintedIds = new uint256[](deltaIds.length);
        // Validate every bin ID before the first balance read.
        for (uint256 i; i < deltaIds.length; ++i) {
            int256 id = activeId + deltaIds[i];
            if (id < 0 || id > int256(uint256(type(uint24).max))) {
                revert InvalidParameters();
            }
            mintedIds[i] = uint256(id);
        }
        uint256[] memory beforeBalances = new uint256[](deltaIds.length);
        for (uint256 i; i < deltaIds.length; ++i) {
            beforeBalances[i] = _shares(lbPair, sickle, mintedIds[i]);
        }

        _singleMulticall(
            sickle,
            address(binZapLib),
            abi.encodeCall(
                IBinZapLib.addLiquidityChecked,
                (zap.addLiquidityParams, expectedBinIds)
            )
        );

        minted = new uint256[](mintedIds.length);
        for (uint256 i; i < mintedIds.length; ++i) {
            minted[i] =
                _shares(lbPair, sickle, mintedIds[i]) - beforeBalances[i];
        }
    }

    function _shares(
        ILBPair lbPair,
        Sickle sickle,
        uint256 id
    ) private view returns (uint256) {
        return lbPair.balanceOf(address(sickle), id);
    }

    function _depositToFarm(
        Sickle sickle,
        BinDeposit calldata p,
        uint256[] memory ids,
        uint256[] memory amounts
    ) private {
        _farmLiquidityAction(
            sickle,
            IBinFarmConnector.deposit.selector,
            p.farm,
            p.lbPair,
            ids,
            amounts,
            p.increase.extraData
        );
    }

    function _depositToFarmDirect(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes calldata extraData
    ) private {
        _farmLiquidityAction(
            sickle,
            IBinFarmConnector.deposit.selector,
            position.farm,
            position.lbPair,
            ids,
            amounts,
            extraData
        );
    }

    function _withdrawFromFarm(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes calldata extraData
    ) private {
        _farmLiquidityAction(
            sickle,
            IBinFarmConnector.withdraw.selector,
            position.farm,
            position.lbPair,
            ids,
            amounts,
            extraData
        );
    }

    function _farmLiquidityAction(
        Sickle sickle,
        bytes4 selector,
        Farm calldata farm,
        ILBPair pair,
        uint256[] memory ids,
        uint256[] memory amounts,
        bytes calldata extraData
    ) private {
        if (farm.stakingContract == address(0)) return;
        _singleMulticall(
            sickle,
            _farmConnector(farm.stakingContract),
            abi.encodeWithSelector(
                selector, BinPosition(farm, pair), ids, amounts, extraData
            )
        );
    }

    function _withdraw(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] memory binIds,
        uint256[] memory binAmounts,
        BinWithdraw calldata params,
        bytes4 fee,
        bool useCurrentAmounts
    ) private {
        if (binIds.length != binAmounts.length) {
            revert ArrayLengthMismatch();
        }
        BinRemoveLiquidity calldata remove = params.zap.removeLiquidityParams;
        if (address(position.lbPair) != address(remove.lbPair)) {
            revert InvalidParameters();
        }
        // Owner calldata must name the same shares twice. Keeper and full
        // owner withdrawals pass the registry's current balances instead.
        if (
            !useCurrentAmounts
                && (!_sameAmounts(binIds, remove.ids)
                    || !_sameAmounts(binAmounts, remove.amounts))
        ) revert InvalidParameters();

        _withdrawFromFarm(
            sickle, position, binIds, binAmounts, params.extraData
        );

        _singleMulticall(
            sickle,
            address(binZapLib),
            abi.encodeCall(
                IBinZapLib.zapOut,
                (BinZapOut(
                        BinRemoveLiquidity(
                            remove.lbPair,
                            remove.tokenX,
                            remove.tokenY,
                            binIds,
                            binAmounts,
                            remove.amountXMin,
                            remove.amountYMin
                        ),
                        params.zap.swaps
                    ))
            )
        );

        _singleMulticall(
            sickle, address(feesLib), _chargeFees(fee, params.tokensOut)
        );
    }

    function _harvest(
        Sickle sickle,
        BinPosition calldata position,
        BinHarvest calldata params,
        bytes4 fee
    ) private {
        if (position.farm.stakingContract == address(0)) {
            return;
        }

        if (params.swaps.length > 0) {
            _claimAndSwap(sickle, position, params, fee);
        } else {
            _claim(sickle, position, params.harvest, fee);
        }

        if (params.sweepTokens.length > 0) {
            _sweep(sickle, params.sweepTokens);
        }
    }

    function _simpleHarvest(
        Sickle sickle,
        BinPosition calldata position,
        SimpleBinHarvest calldata params
    ) private {
        if (position.farm.stakingContract == address(0)) {
            return;
        }
        _claim(sickle, position, params, BinFarmStrategyFees.Harvest);
        _sweep(sickle, params.rewardTokens);
    }

    function _claimAndSwap(
        Sickle sickle,
        BinPosition calldata position,
        BinHarvest calldata params,
        bytes4 fee
    ) private {
        address farmConnector = _farmConnector(position.farm.stakingContract);

        address[] memory targets = new address[](3);
        bytes[] memory data = new bytes[](3);

        targets[0] = farmConnector;
        data[0] = _claimCall(position, params.harvest.extraData);

        targets[1] = address(swapLib);
        data[1] = _swapCall(params.swaps);

        targets[2] = address(feesLib);
        data[2] = _chargeFees(fee, params.outputTokens);

        sickle.multicall(targets, data);
    }

    function _claim(
        Sickle sickle,
        BinPosition calldata position,
        SimpleBinHarvest calldata params,
        bytes4 fee
    ) private {
        address farmConnector = _farmConnector(position.farm.stakingContract);

        address[] memory targets = new address[](2);
        bytes[] memory data = new bytes[](2);

        targets[0] = farmConnector;
        data[0] = _claimCall(position, params.extraData);

        targets[1] = address(feesLib);
        data[1] = _chargeFees(fee, params.rewardTokens);

        sickle.multicall(targets, data);
    }

    function _farmConnector(
        address stakingContract
    ) private view returns (address) {
        return connectorRegistry.connectorOf(stakingContract);
    }

    function _claimCall(
        BinPosition calldata position,
        bytes calldata extraData
    ) private pure returns (bytes memory) {
        return abi.encodeCall(IBinFarmConnector.claim, (position, extraData));
    }

    function _swapCall(
        SwapParams[] calldata swaps
    ) private pure returns (bytes memory) {
        return abi.encodeCall(ISwapLib.swapMultiple, (swaps));
    }

    function _chargeFees(
        bytes4 fee,
        address[] calldata tokens
    ) private view returns (bytes memory) {
        return
            abi.encodeCall(IFeesLib.chargeFees, (strategyAddress, fee, tokens));
    }

    function _compound(
        Sickle sickle,
        BinPosition calldata position,
        BinCompound calldata params,
        uint256[] calldata expectedBinIds,
        address[] calldata sweepTokens,
        bytes4 fee
    )
        private
        returns (uint256[] memory mintedIds, uint256[] memory liquidityMinted)
    {
        if (
            address(position.lbPair)
                != address(params.zap.addLiquidityParams.lbPair)
        ) revert InvalidParameters();
        if (position.farm.stakingContract != address(0)) {
            _claim(sickle, position, params.harvest, fee);
        }

        (mintedIds, liquidityMinted) =
            _zapInAndGetMinted(sickle, params.zap, expectedBinIds);

        _depositToFarmDirect(
            sickle,
            position,
            mintedIds,
            liquidityMinted,
            params.depositExtraData
        );

        _sweep(sickle, sweepTokens);
    }

    function _sweep(
        Sickle sickle,
        address[] calldata sweepTokens
    ) private {
        _singleMulticall(
            sickle,
            address(transferLib),
            abi.encodeCall(ITransferLib.transferTokensToUser, (sweepTokens))
        );
    }

    /// @dev Unstake if needed, then send the shares to the owner.
    function _returnBinShares(
        Sickle sickle,
        BinPosition calldata position,
        uint256[] calldata ids,
        uint256[] calldata amounts,
        bytes calldata extraData
    ) private {
        _withdrawFromFarm(sickle, position, ids, amounts, extraData);
        _singleMulticall(
            sickle,
            address(lbTokenTransferLib),
            abi.encodeCall(
                LbTokenTransferLib.transferLbTokensToUser,
                (position.lbPair, ids, amounts)
            )
        );
        _clearSettings(sickle, position);
    }

    function _singleMulticall(
        Sickle sickle,
        address target,
        bytes memory callData
    ) private {
        _singleMulticallValue(sickle, target, callData, 0);
    }

    function _singleMulticallValue(
        Sickle sickle,
        address target,
        bytes memory callData,
        uint256 value
    ) private {
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = target;
        data[0] = callData;
        sickle.multicall{ value: value }(targets, data);
    }

    function _getRebalanceFee(
        ILBPair pair
    ) private pure returns (bytes4) {
        uint16 binStep = pair.getBinStep();
        if (binStep <= 5) return BinFarmStrategyFees.RebalanceLow;
        if (binStep <= 30) return BinFarmStrategyFees.RebalanceMid;
        return BinFarmStrategyFees.RebalanceHigh;
    }

    function _sameAmounts(
        uint256[] memory a,
        uint256[] calldata b
    ) private pure returns (bool) {
        if (a.length != b.length) return false;
        for (uint256 i; i < a.length; ++i) {
            if (a[i] != b[i]) return false;
        }
        return true;
    }

    function _emitSickleCompoundedBin(
        Sickle sickle,
        ILBPair pair,
        Farm calldata farm,
        uint256[] memory ids,
        uint256[] memory amounts
    ) private {
        emit SickleCompoundedBin(
            sickle, pair, farm.stakingContract, farm.poolIndex, ids, amounts
        );
    }

    function _emitSickleDepositedBin(
        Sickle sickle,
        ILBPair pair,
        Farm calldata farm,
        uint256[] memory ids,
        uint256[] memory amounts
    ) private {
        emit SickleDepositedBin(
            sickle, pair, farm.stakingContract, farm.poolIndex, ids, amounts
        );
    }
}
