// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { ILendingConnector } from "contracts/interfaces/ILendingConnector.sol";
import {
    IMorpho,
    Market,
    MarketParams,
    Position,
    Id
} from "@morpho-blue/interfaces/IMorpho.sol";
import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { MarketParamsLib } from "@morpho-blue/libraries/MarketParamsLib.sol";
import { SharesMathLib } from "@morpho-blue/libraries/SharesMathLib.sol";
import { MorphoBalancesLib } from
    "@morpho-blue/libraries/periphery/MorphoBalancesLib.sol";

using MorphoBalancesLib for IMorpho;

struct MorphoExtraData {
    MarketParams marketParams;
    uint256 shares; // For repay
    Id id;
}

contract MorphoConnector is ILendingConnector {
    error Unsupported();

    function mint(
        address target,
        uint256 amount,
        bytes memory extraData
    ) external override {
        MorphoExtraData memory data = abi.decode(extraData, (MorphoExtraData));
        SafeTransferLib.safeApprove(
            data.marketParams.collateralToken, target, amount
        );
        IMorpho(target).supplyCollateral(
            data.marketParams, amount, address(this), ""
        );
    }

    function redeem(
        address target,
        uint256 amount,
        bytes memory extraData
    ) external override {
        MorphoExtraData memory data = abi.decode(extraData, (MorphoExtraData));

        if (amount == type(uint256).max) {
            Position memory position =
                IMorpho(target).position(data.id, address(this));
            amount = position.collateral;
        }
        IMorpho(target).withdrawCollateral(
            data.marketParams, amount, address(this), address(this)
        );
    }

    function redeemUnderlying(
        address, // target
        uint256, // amount
        bytes memory // extraData
    ) external pure override {
        // Not used as the LendingStrategyTwoAsset does not apply to Morpho
        revert Unsupported();
    }

    function borrow(
        address target,
        uint256 amount,
        bytes memory extraData
    ) external override {
        MorphoExtraData memory data = abi.decode(extraData, (MorphoExtraData));
        IMorpho(target).borrow(
            data.marketParams, amount, 0, address(this), address(this)
        );
    }

    function repay(
        address target,
        uint256 amount,
        bytes memory extraData
    ) external override {
        MorphoExtraData memory data = abi.decode(extraData, (MorphoExtraData));
        Id marketId = MarketParamsLib.id(data.marketParams);
        uint256 liveShares =
            IMorpho(target).position(marketId, address(this)).borrowShares;
        if (liveShares == 0) {
            SafeTransferLib.safeApprove(data.marketParams.loanToken, target, 0);
            return;
        }
        uint256 sharesToRepay = data.shares == 0 || data.shares > liveShares
            ? liveShares
            : data.shares;
        uint256 approvalAmount = _exactRepayAssets(
            target, marketId, data.marketParams, sharesToRepay
        );
        if (approvalAmount > amount) {
            approvalAmount = amount;
        }
        SafeTransferLib.safeApprove(data.marketParams.loanToken, target, 0);
        SafeTransferLib.safeApprove(
            data.marketParams.loanToken, target, approvalAmount
        );
        IMorpho(target).repay(
            data.marketParams, 0, sharesToRepay, address(this), ""
        );
        SafeTransferLib.safeApprove(data.marketParams.loanToken, target, 0);
    }

    function repayFor(
        address target,
        address borrower,
        uint256 amount,
        bytes memory extraData
    ) external override {
        MorphoExtraData memory data = abi.decode(extraData, (MorphoExtraData));
        if (amount == 0) {
            // Repay all
            Id marketId = MarketParamsLib.id(data.marketParams);
            uint256 shares =
                IMorpho(target).position(marketId, borrower).borrowShares;
            if (shares == 0) {
                SafeTransferLib.safeApprove(
                    data.marketParams.loanToken, target, 0
                );
                return;
            }
            uint256 approvalAmount =
                _exactRepayAssets(target, marketId, data.marketParams, shares);
            SafeTransferLib.safeApprove(data.marketParams.loanToken, target, 0);
            SafeTransferLib.safeApprove(
                data.marketParams.loanToken, target, approvalAmount
            );
            IMorpho(target).repay(data.marketParams, 0, shares, borrower, "");
            SafeTransferLib.safeApprove(data.marketParams.loanToken, target, 0);
        } else {
            SafeTransferLib.safeApprove(
                data.marketParams.loanToken, target, amount
            );
            IMorpho(target).repay(data.marketParams, amount, 0, borrower, "");
        }
    }

    function _exactRepayAssets(
        address target,
        Id marketId,
        MarketParams memory marketParams,
        uint256 shares
    ) private returns (uint256) {
        IMorpho(target).accrueInterest(marketParams);
        Market memory market = IMorpho(target).market(marketId);
        return SharesMathLib.toAssetsUp(
            shares, market.totalBorrowAssets, market.totalBorrowShares
        );
    }
}
