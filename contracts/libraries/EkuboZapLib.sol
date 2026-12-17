// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";

import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";
import { IEkuboZapLib } from "contracts/interfaces/libraries/IEkuboZapLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { DelegateModule } from "contracts/modules/DelegateModule.sol";
import {
    EkuboAddLiquidity,
    EkuboZapIn,
    EkuboZapOut
} from "contracts/structs/EkuboStructs.sol";

/// @title EkuboZapLib
/// @notice Swaps, then adds liquidity to an Ekubo range; or removes it, then
/// swaps. Runs under DELEGATECALL from a Sickle, like NftZapLib. The
/// connector is resolved from the Positions contract through
/// ConnectorRegistry and must also be a whitelisted Sickle target
/// (`_delegateToConnector`).
/// @dev Positions pulls ERC20 payment with transferFrom from the Sickle, so
/// each token is approved to that Positions contract for exactly the
/// deposit maximum, from zero (USDT-style tokens), and reset to zero after.
/// Native token0 (address(0)) needs no approval.
contract EkuboZapLib is DelegateModule, IEkuboZapLib {
    error LiquidityAmountError();

    ISwapLib public immutable swapLib;
    ConnectorRegistry public immutable connectorRegistry;

    constructor(
        ConnectorRegistry connectorRegistry_,
        ISwapLib swapLib_
    ) {
        connectorRegistry = connectorRegistry_;
        swapLib = swapLib_;
    }

    function zapIn(
        EkuboZapIn memory zap
    ) external payable override {
        for (uint256 i; i < zap.swaps.length; ++i) {
            _delegateTo(
                address(swapLib), abi.encodeCall(ISwapLib.swap, (zap.swaps[i]))
            );
        }

        EkuboAddLiquidity memory add = zap.addLiquidityParams;
        address token0 = add.position.poolKey.token0;
        address token1 = add.position.poolKey.token1;
        address spender = address(add.position.positions);
        if (add.amount0Desired == 0) {
            add.amount0Desired = token0 == address(0)
                ? address(this).balance
                : IERC20(token0).balanceOf(address(this));
        }
        if (add.amount1Desired == 0) {
            add.amount1Desired = IERC20(token1).balanceOf(address(this));
        }
        if (add.amount0Desired == 0 && add.amount1Desired == 0) {
            revert LiquidityAmountError();
        }
        if (token0 != address(0)) {
            _approve(token0, spender, add.amount0Desired);
        }
        _approve(token1, spender, add.amount1Desired);

        _delegateToConnector(
            connectorRegistry.connectorOf(spender),
            abi.encodeCall(IEkuboConnector.addLiquidity, (add))
        );

        if (token0 != address(0)) {
            SafeTransferLib.safeApprove(token0, spender, 0);
        }
        SafeTransferLib.safeApprove(token1, spender, 0);
    }

    function zapOut(
        EkuboZapOut memory zap
    ) external override {
        _delegateToConnector(
            connectorRegistry.connectorOf(
                address(zap.removeLiquidityParams.position.positions)
            ),
            abi.encodeCall(
                IEkuboConnector.removeLiquidity, (zap.removeLiquidityParams)
            )
        );

        for (uint256 i; i < zap.swaps.length; ++i) {
            _delegateTo(
                address(swapLib), abi.encodeCall(ISwapLib.swap, (zap.swaps[i]))
            );
        }
    }

    function _approve(
        address token,
        address spender,
        uint256 amount
    ) private {
        SafeTransferLib.safeApprove(token, spender, 0);
        if (amount != 0) SafeTransferLib.safeApprove(token, spender, amount);
    }
}
