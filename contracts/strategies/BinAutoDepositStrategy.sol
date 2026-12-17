// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import {
    BinAutoDepositRegistryV2
} from "contracts/BinAutoDepositRegistryV2.sol";
import { BinSettingsRegistryV2 } from "contracts/BinSettingsRegistryV2.sol";
import {
    BinFarmStrategy,
    BinFarmStrategyFees
} from "contracts/strategies/BinFarmStrategy.sol";
import {
    BinFarmStrategyEvents
} from "contracts/events/BinFarmStrategyEvents.sol";
import { StrategyModule, Sickle } from "contracts/modules/StrategyModule.sol";
import { IBinDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import { IBinFarmConnector } from "contracts/interfaces/IBinFarmConnector.sol";
import { ILBPair } from "contracts/interfaces/external/lfj/ILBPair.sol";
import { IBinZapLib } from "contracts/interfaces/libraries/IBinZapLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import {
    BinDeposit,
    BinIncrease,
    BinPosition,
    BinZapIn
} from "contracts/structs/BinFarmStrategyStructs.sol";
import { BinKey, BinSettings } from "contracts/structs/BinSettingsStructs.sol";

/// @notice Executes liquidity-denominated Bin AutoDeposit orders.
/// @dev Uses the canonical farm strategy's fee key and settings registry.
contract BinAutoDepositStrategy is
    StrategyModule,
    IBinDeposit,
    BinFarmStrategyEvents
{
    error InvalidDependencies();
    error InvalidBin();
    error ActiveIdShiftExceeded();
    error SavedRebalanceSettingsLost();
    error LegacyAutoDepositEnabled();

    struct MintedBins {
        uint256[] ids;
        uint256[] shares;
        uint256[] liquidity;
    }

    BinFarmStrategy public immutable farmStrategy;
    BinAutoDepositRegistryV2 public immutable autoDepositRegistry;
    BinSettingsRegistryV2 public immutable binSettingsRegistry;
    ITransferLib public immutable transferLib;
    ISwapLib public immutable swapLib;
    IBinZapLib public immutable binZapLib;

    constructor(
        BinFarmStrategy farmStrategy_,
        BinAutoDepositRegistryV2 orders_,
        ITransferLib transferLib_,
        ISwapLib swapLib_,
        IBinZapLib binZapLib_
    )
        StrategyModule(
            farmStrategy_.factory(), farmStrategy_.connectorRegistry()
        )
    {
        BinSettingsRegistryV2 settings = BinSettingsRegistryV2(
            address(farmStrategy_.binSettingsRegistry())
        );
        if (
            orders_.factory() != factory
                || orders_.connectorRegistry() != connectorRegistry
                || orders_.ORDER_VERSION() != 2 || settings.factory() != factory
                || settings.OWNER_EXIT_VERSION() != 2
        ) revert InvalidDependencies();
        farmStrategy = farmStrategy_;
        autoDepositRegistry = orders_;
        binSettingsRegistry = settings;
        transferLib = transferLib_;
        swapLib = swapLib_;
        binZapLib = binZapLib_;
    }

    function depositFor(
        Sickle sickle,
        uint256 id,
        BinDeposit calldata params,
        uint256[] calldata expectedBinIds
    ) external override {
        _requireApproved(sickle);
        if (
            autoDepositRegistry.automation()
                    .actionPermission(
                        address(farmStrategy), IBinDeposit.depositFor.selector
                    ) != 0
        ) revert LegacyAutoDepositEnabled();

        (BinSettings memory settings, address[] memory sweeps) =
            autoDepositRegistry.beforeDeposit(sickle, id, params);
        uint24 entryActiveId = params.lbPair.getActiveId();
        _transferIn(sickle, params.increase);
        MintedBins memory minted =
            _mint(sickle, params.increase.zap, expectedBinIds, entryActiveId);
        _stake(sickle, params, minted);

        BinKey memory key = BinKey(
            sickle,
            params.lbPair,
            params.farm.stakingContract,
            params.farm.poolIndex
        );
        binSettingsRegistry.setAfterMint(
            key, settings, minted.ids, minted.shares
        );
        BinSettings memory actual = binSettingsRegistry.getBinSettings(key);
        if (
            (settings.autoRebalance && !actual.autoRebalance)
                || (settings.shiftConfig.enabled && !actual.shiftConfig.enabled)
        ) revert SavedRebalanceSettingsLost();

        if (sweeps.length != 0) {
            _call(
                sickle,
                address(transferLib),
                abi.encodeCall(ITransferLib.transferTokensToUser, (sweeps))
            );
        }
        autoDepositRegistry.afterDeposit(id, minted.ids, minted.liquidity);
        emit SickleDepositedBin(
            sickle,
            params.lbPair,
            params.farm.stakingContract,
            params.farm.poolIndex,
            minted.ids,
            minted.shares
        );
    }

    function _transferIn(
        Sickle sickle,
        BinIncrease calldata increase
    ) private {
        bytes4 fee = increase.zap.swaps.length == 0
            ? bytes4(0)
            : BinFarmStrategyFees.Deposit;
        _call(
            sickle,
            address(transferLib),
            abi.encodeCall(
                ITransferLib.transferTokensFromUser,
                (
                    increase.tokensIn,
                    increase.amountsIn,
                    address(farmStrategy),
                    fee
                )
            )
        );
    }

    function _mint(
        Sickle sickle,
        BinZapIn calldata zap,
        uint256[] calldata expectedBinIds,
        uint24 entryActiveId
    ) private returns (MintedBins memory minted) {
        if (zap.swaps.length != 0) {
            _call(
                sickle,
                address(swapLib),
                abi.encodeCall(ISwapLib.swapMultiple, (zap.swaps))
            );
        }

        ILBPair pair = zap.addLiquidityParams.lbPair;
        uint24 current = pair.getActiveId();
        uint24 movement = current > entryActiveId
            ? current - entryActiveId
            : entryActiveId - current;
        if (movement > zap.addLiquidityParams.idSlippage) {
            revert ActiveIdShiftExceeded();
        }

        int256[] calldata offsets = zap.addLiquidityParams.deltaIds;
        minted.ids = new uint256[](offsets.length);
        minted.shares = new uint256[](offsets.length);
        minted.liquidity = new uint256[](offsets.length);
        for (uint256 i; i < offsets.length; ++i) {
            int256 bin = int256(uint256(current)) + offsets[i];
            if (bin < 0 || bin > int256(uint256(type(uint24).max))) {
                revert InvalidBin();
            }
            uint256 binId = uint256(bin);
            minted.ids[i] = binId;
            minted.shares[i] = pair.balanceOf(address(sickle), binId);
        }

        _call(
            sickle,
            address(binZapLib),
            abi.encodeCall(
                IBinZapLib.addLiquidityChecked,
                (zap.addLiquidityParams, expectedBinIds)
            )
        );

        _measureMint(pair, sickle, minted);
    }

    function _measureMint(
        ILBPair pair,
        Sickle sickle,
        MintedBins memory minted
    ) private view {
        for (uint256 i; i < minted.ids.length; ++i) {
            uint256 binId = minted.ids[i];
            uint256 shares =
                pair.balanceOf(address(sickle), binId) - minted.shares[i];
            minted.shares[i] = shares;
            if (shares == 0) continue;
            (uint128 reserveX, uint128 reserveY) = pair.getBin(uint24(binId));
            uint256 binLiquidity = pair.getPriceFromId(uint24(binId)) * reserveX
                + (uint256(reserveY) << 128);
            minted.liquidity[i] =
                Math.mulDiv(shares, binLiquidity, pair.totalSupply(binId));
        }
    }

    function _stake(
        Sickle sickle,
        BinDeposit calldata params,
        MintedBins memory minted
    ) private {
        if (params.farm.stakingContract == address(0)) return;
        _call(
            sickle,
            connectorRegistry.connectorOf(params.farm.stakingContract),
            abi.encodeCall(
                IBinFarmConnector.deposit,
                (
                    BinPosition(params.farm, params.lbPair),
                    minted.ids,
                    minted.shares,
                    params.increase.extraData
                )
            )
        );
    }

    function _call(
        Sickle sickle,
        address target,
        bytes memory data
    ) private {
        address[] memory targets = new address[](1);
        bytes[] memory calls = new bytes[](1);
        targets[0] = target;
        calls[0] = data;
        sickle.multicall(targets, calls);
    }
}
