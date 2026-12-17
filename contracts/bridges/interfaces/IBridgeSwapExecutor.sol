// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SwapStep } from "contracts/dex/SwapTypes.sol";

/// @notice Stable strict execution boundary. The caller owns delivery,
/// authentication, replay and recovery policy; failures propagate unchanged.
interface IBridgeSwapExecutor {
    function whitelistedAdapters(
        address adapter
    ) external view returns (bool);

    function executeSwapStrict(
        address token,
        uint256 amount,
        address recipient,
        SwapStep[] calldata swapSteps,
        uint256 minAmountOut,
        uint256 nativeGasDrop,
        uint256 swapDeadline
    ) external;
}

/// @notice Compatibility surface for adapters deployed with receiver-side
/// graceful recovery. Retain these wire entrypoints for in-flight deliveries.
interface ILegacyBridgeSwapReceiver {
    function executeSwap(
        address token,
        uint256 amount,
        address recipient,
        SwapStep[] calldata swapSteps,
        uint256 minAmountOut,
        uint256 nativeGasDrop,
        uint256 swapDeadline
    ) external;

    function executeSwapWithNativeGasDropToken(
        address token,
        uint256 amount,
        address nativeGasDropToken,
        uint256 nativeGasDrop,
        address recipient,
        SwapStep[] calldata swapSteps,
        uint256 minAmountOut,
        uint256 swapDeadline
    ) external;
}
