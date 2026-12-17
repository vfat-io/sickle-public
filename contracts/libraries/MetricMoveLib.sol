// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { Sickle } from "contracts/Sickle.sol";
import { DelegateModule } from "contracts/modules/DelegateModule.sol";
import { MetricSettingsRegistry } from "contracts/MetricSettingsRegistry.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import { IBridgeLib } from "contracts/interfaces/libraries/IBridgeLib.sol";
import { IWETH9 } from "contracts/interfaces/external/IWETH.sol";
import {
    IMetricLiquidityConnector
} from "contracts/interfaces/IMetricLiquidityConnector.sol";
import {
    MetricPoolImmutables
} from "contracts/interfaces/external/metric/IMetricOmm.sol";
import {
    MetricAddLiquidity,
    MetricAutomatedExit,
    MetricBridgeDeposit,
    MetricBridgeWithdrawal,
    MetricMove,
    MetricPosition,
    MetricRemoveLiquidity
} from "contracts/structs/MetricStrategyStructs.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";
import { MetricSettings } from "contracts/structs/MetricSettingsStructs.sol";

/// @notice Reinvests Metric removal proceeds without spending existing
/// balances. @dev Delegated from Sickle. All dependencies are immutable. No
/// storage writes.
contract MetricMoveLib is DelegateModule {
    error InvalidSwapAsset(address token);
    error ExistingBalanceConsumed(address token);
    error InsufficientSwapBudget(address token);
    error InsufficientOutput(address token, uint256 received, uint256 minimum);
    error FullWithdrawalRequired();
    error InsufficientDeliveredBalance(address token, uint256 amount);

    struct AssetBalance {
        address token;
        uint256 startingBalance;
    }

    uint256 private constant SOURCE_TOKEN0 = 0;
    uint256 private constant SOURCE_TOKEN1 = 1;
    uint256 private constant DESTINATION_TOKEN0 = 2;
    uint256 private constant DESTINATION_TOKEN1 = 3;
    bytes4 private constant WITHDRAW_FEE = bytes4(keccak256("FarmWithdrawFee"));
    bytes4 private constant REBALANCE_FEE =
        bytes4(keccak256("RebalanceLowFee"));
    bytes4 private constant BRIDGE_DEPOSIT_FEE =
        bytes4(keccak256("BridgeDepositFee"));
    bytes4 private constant BRIDGE_WITHDRAW_FEE =
        bytes4(keccak256("BridgeWithdrawFee"));
    address private constant NATIVE =
        0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    ISwapLib public immutable swapLib;
    IFeesLib public immutable feesLib;
    IBridgeLib public immutable bridgeLib;
    IWETH9 public immutable wrappedNative;
    MetricSettingsRegistry public immutable settingsRegistry;

    constructor(
        ISwapLib swapLib_,
        IFeesLib feesLib_,
        IBridgeLib bridgeLib_,
        IWETH9 wrappedNative_,
        MetricSettingsRegistry settingsRegistry_
    ) {
        swapLib = swapLib_;
        feesLib = feesLib_;
        bridgeLib = bridgeLib_;
        wrappedNative = wrappedNative_;
        settingsRegistry = settingsRegistry_;
    }

    function executeMove(
        MetricMove calldata params,
        address feeStrategy
    ) external {
        IMetricLiquidityConnector connector = settingsRegistry.connector();
        MetricPoolImmutables memory source =
            connector.poolInfo(params.removal.position.pool);
        MetricPoolImmutables memory destination =
            connector.poolInfo(params.addition.position.pool);
        AssetBalance[4] memory balances = [
            _snapshot(source.token0),
            _snapshot(source.token1),
            _snapshot(destination.token0),
            _snapshot(destination.token1)
        ];

        _removeAll(connector, params.removal);
        _charge(feeStrategy, balances[SOURCE_TOKEN0], REBALANCE_FEE);
        _charge(feeStrategy, balances[SOURCE_TOKEN1], REBALANCE_FEE);
        for (uint256 i; i < params.swaps.length; ++i) {
            _swap(balances, params.swaps[i]);
        }

        _add(connector, params.addition, balances);

        _transferProceeds(balances[SOURCE_TOKEN0]);
        _transferProceeds(balances[SOURCE_TOKEN1]);
        _transferProceeds(balances[DESTINATION_TOKEN0]);
        _transferProceeds(balances[DESTINATION_TOKEN1]);
    }

    function syncRebalance(
        MetricPosition calldata position,
        int256[] calldata bins
    ) external {
        settingsRegistry.syncAfterRebalance(position, bins);
    }

    function syncOwnerPosition(
        MetricPosition calldata position,
        int256[] calldata additions
    ) external {
        settingsRegistry.syncAfterOwnerLiquidityChange(position, additions);
    }

    function setSettings(
        MetricPosition calldata position,
        MetricSettings calldata settings,
        int256[] calldata bins
    ) external {
        settingsRegistry.setSettings(
            Sickle(payable(address(this))), position, settings, bins
        );
    }

    function executeExit(
        MetricAutomatedExit calldata params,
        address tokenOut,
        address feeStrategy
    ) external {
        IMetricLiquidityConnector connector = settingsRegistry.connector();
        MetricPoolImmutables memory source =
            connector.poolInfo(params.removal.position.pool);
        AssetBalance memory source0 = _snapshot(source.token0);
        AssetBalance memory source1 = _snapshot(source.token1);
        AssetBalance memory output;
        if (tokenOut != address(0)) {
            output = _snapshot(
                tokenOut == NATIVE ? address(wrappedNative) : tokenOut
            );
        }
        _removeAll(connector, params.removal);
        _charge(feeStrategy, source0, WITHDRAW_FEE);
        _charge(feeStrategy, source1, WITHDRAW_FEE);
        if (tokenOut == address(0)) {
            if (params.swaps.length != 0 || params.minimumOutput != 0) {
                revert InvalidSwapAsset(tokenOut);
            }
        } else {
            _swapInto(params.swaps, source0, source1, output);
            uint256 amount = _proceeds(output);
            if (amount < params.minimumOutput || amount == 0) {
                revert InsufficientOutput(
                    tokenOut, amount, params.minimumOutput
                );
            }
            if (tokenOut == NATIVE) {
                wrappedNative.withdraw(amount);
                SafeTransferLib.safeTransferETH(
                    Sickle(payable(address(this))).owner(), amount
                );
            } else {
                _transferToken(output.token, amount);
            }
        }
        settingsRegistry.clearAfterExit(params.removal.position);
        _transferProceeds(source0);
        _transferProceeds(source1);
    }

    function executeBridgeDeposit(
        address token,
        uint256 amount,
        MetricBridgeDeposit calldata params,
        address feeStrategy
    ) external {
        IMetricLiquidityConnector connector = settingsRegistry.connector();
        MetricPoolImmutables memory destination =
            connector.poolInfo(params.addition.position.pool);
        AssetBalance memory funded;
        if (token == address(0)) {
            if (amount == 0 || address(this).balance < amount) {
                revert InsufficientDeliveredBalance(token, amount);
            }
            funded = _snapshot(address(wrappedNative));
            wrappedNative.deposit{ value: amount }();
        } else {
            funded = _snapshot(token);
            if (amount == 0 || amount > funded.startingBalance) {
                revert InsufficientDeliveredBalance(token, amount);
            }
            funded.startingBalance -= amount;
        }
        AssetBalance[4] memory balances = [
            funded,
            funded,
            _snapshot(destination.token0),
            _snapshot(destination.token1)
        ];
        if (destination.token0 == funded.token) {
            balances[DESTINATION_TOKEN0] = funded;
        }
        if (destination.token1 == funded.token) {
            balances[DESTINATION_TOKEN1] = funded;
        }
        _charge(feeStrategy, funded, BRIDGE_DEPOSIT_FEE);
        for (uint256 i; i < params.swaps.length; ++i) {
            _swap(balances, params.swaps[i]);
        }
        _add(connector, params.addition, balances);
        settingsRegistry.syncAfterOwnerLiquidityChange(
            params.addition.position, params.addition.weights.binIdxs
        );
        _transferProceeds(funded);
        _transferProceeds(balances[DESTINATION_TOKEN0]);
        _transferProceeds(balances[DESTINATION_TOKEN1]);
    }

    function executeBridgeWithdrawal(
        MetricBridgeWithdrawal calldata params,
        address feeStrategy
    ) external payable {
        IMetricLiquidityConnector connector = settingsRegistry.connector();
        MetricPoolImmutables memory source =
            connector.poolInfo(params.removal.position.pool);
        AssetBalance memory source0 = _snapshot(source.token0);
        AssetBalance memory source1 = _snapshot(source.token1);
        AssetBalance memory output = _snapshot(
            params.bridgeToken == address(0)
                ? address(wrappedNative)
                : params.bridgeToken
        );
        _remove(connector, params.removal);
        _swapInto(params.swaps, source0, source1, output);
        _charge(feeStrategy, output, BRIDGE_WITHDRAW_FEE);
        uint256 available = _proceeds(output);
        if (params.bridgeAmount == 0 || params.bridgeAmount > available) {
            revert InsufficientSwapBudget(output.token);
        }
        _delegateToConnector(
            address(bridgeLib),
            abi.encodeCall(
                IBridgeLib.bridge,
                (
                    params.bridge,
                    params.bridgeCalldata,
                    params.bridgeToken,
                    params.bridgeAmount
                )
            )
        );
        settingsRegistry.syncAfterOwnerLiquidityChange(
            params.removal.position, new int256[](0)
        );
        _transferProceeds(output);
        _transferProceeds(source0);
        _transferProceeds(source1);
    }

    function _add(
        IMetricLiquidityConnector connector,
        MetricAddLiquidity memory addition,
        AssetBalance[4] memory balances
    ) private {
        addition.amount0Max = Math.min(
            addition.amount0Max, _proceeds(balances[DESTINATION_TOKEN0])
        );
        addition.amount1Max = Math.min(
            addition.amount1Max, _proceeds(balances[DESTINATION_TOKEN1])
        );
        _delegateToConnector(
            address(connector),
            abi.encodeCall(IMetricLiquidityConnector.addLiquidity, addition)
        );
    }

    function _removeAll(
        IMetricLiquidityConnector connector,
        MetricRemoveLiquidity calldata removal
    ) private {
        for (uint256 i; i < removal.deltas.shares.length; ++i) {
            if (removal.deltas.shares[i] != type(uint256).max) {
                revert FullWithdrawalRequired();
            }
        }
        _remove(connector, removal);
    }

    function _remove(
        IMetricLiquidityConnector connector,
        MetricRemoveLiquidity calldata removal
    ) private {
        _delegateToConnector(
            address(connector),
            abi.encodeCall(IMetricLiquidityConnector.removeLiquidity, removal)
        );
    }

    function _charge(
        address feeStrategy,
        AssetBalance memory asset,
        bytes4 fee
    ) private {
        uint256 amount = _proceeds(asset);
        if (amount == 0) return;
        _delegateToConnector(
            address(feesLib),
            abi.encodeCall(
                IFeesLib.chargeFee, (feeStrategy, fee, asset.token, amount)
            )
        );
    }

    function _swapInto(
        SwapParams[] calldata swaps,
        AssetBalance memory source0,
        AssetBalance memory source1,
        AssetBalance memory output
    ) private {
        AssetBalance[4] memory balances = [source0, source1, output, output];
        for (uint256 i; i < swaps.length; ++i) {
            if (swaps[i].tokenOut != output.token) {
                revert InvalidSwapAsset(swaps[i].tokenOut);
            }
            _swap(balances, swaps[i]);
        }
    }

    function _swap(
        AssetBalance[4] memory balances,
        SwapParams calldata swap
    ) private {
        if (swap.tokenIn == swap.tokenOut) {
            revert InvalidSwapAsset(swap.tokenIn);
        }
        uint256 amount = _proceeds(_findAsset(balances, swap.tokenIn));
        AssetBalance memory output = _findAsset(balances, swap.tokenOut);
        SwapParams memory step = swap;
        if (step.amountIn == 0) step.amountIn = amount;
        if (step.amountIn == 0 || step.amountIn > amount) {
            revert InsufficientSwapBudget(step.tokenIn);
        }

        uint256 outputBefore = _proceeds(output);
        _delegateToConnector(
            address(swapLib), abi.encodeCall(ISwapLib.swap, step)
        );
        if (_proceeds(output) < outputBefore + step.minAmountOut) {
            revert InsufficientSwapBudget(step.tokenOut);
        }
    }

    function _findAsset(
        AssetBalance[4] memory balances,
        address token
    ) private pure returns (AssetBalance memory) {
        for (uint256 i; i < balances.length; ++i) {
            if (balances[i].token == token) return balances[i];
        }
        revert InvalidSwapAsset(token);
    }

    function _snapshot(
        address token
    ) private view returns (AssetBalance memory) {
        return AssetBalance(token, IERC20(token).balanceOf(address(this)));
    }

    function _proceeds(
        AssetBalance memory asset
    ) private view returns (uint256) {
        uint256 current = IERC20(asset.token).balanceOf(address(this));
        if (current < asset.startingBalance) {
            revert ExistingBalanceConsumed(asset.token);
        }
        return current - asset.startingBalance;
    }

    function _transferProceeds(
        AssetBalance memory asset
    ) private {
        uint256 amount = _proceeds(asset);
        if (amount != 0) _transferToken(asset.token, amount);
    }

    function _transferToken(
        address token,
        uint256 amount
    ) private {
        SafeTransferLib.safeTransfer(
            token, Sickle(payable(address(this))).owner(), amount
        );
    }
}
