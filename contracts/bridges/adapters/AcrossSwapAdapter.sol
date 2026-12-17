// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { SwapStep } from "contracts/dex/SwapTypes.sol";

import { BridgeAdapterBase } from "./BridgeAdapterBase.sol";
import {
    IBridgeSwapExecutor
} from "contracts/bridges/interfaces/IBridgeSwapExecutor.sol";
import {
    IAcrossMessageHandler
} from "contracts/bridges/interfaces/IAcrossMessageHandler.sol";

/// @notice Across fills must complete the swap: a graceful token fallback
/// lets eth_estimateGas converge on a successful but underfunded delivery.
/// SpokePool propagates handler reverts, leaving the fill retryable instead.
contract AcrossSwapAdapter is BridgeAdapterBase, IAcrossMessageHandler {
    IBridgeSwapExecutor public immutable receiver;

    constructor(
        address receiver_,
        address admin_,
        address guardian_
    ) BridgeAdapterBase(admin_, guardian_) {
        receiver = IBridgeSwapExecutor(receiver_);
    }

    function handleV3AcrossMessage(
        address tokenSent,
        uint256 amount,
        address, // relayer
        bytes memory message
    ) external override {
        _onlyWhitelistedEndpoint();
        // Payload format extended with a trailing `uint256 swapDeadline`.
        // Source-side encoders MUST set this; `type(uint256).max` opts out.
        (
            address recipient,
            SwapStep[] memory swapSteps,
            uint256 minAmountOut,
            uint256 nativeGasDrop,
            uint256 swapDeadline
        ) = abi.decode(
            message, (address, SwapStep[], uint256, uint256, uint256)
        );
        uint256 forwarded =
            _forwardAvailable(tokenSent, address(receiver), amount);
        receiver.executeSwapStrict(
            tokenSent,
            forwarded,
            recipient,
            swapSteps,
            minAmountOut,
            nativeGasDrop,
            swapDeadline
        );
    }
}
