// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { SwapStep } from "contracts/dex/SwapTypes.sol";

import { StargateAdapterBase } from "./StargateAdapterBase.sol";
import {
    IBridgeSwapExecutor
} from "contracts/bridges/interfaces/IBridgeSwapExecutor.sol";
import {
    BridgeOogGuardLib
} from "contracts/bridges/libraries/BridgeOogGuardLib.sol";
import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";

/// @title StargateSwapAdapter
/// @notice Receives Stargate V2 compose callbacks and swaps tokens via
/// BridgeSwapReceiver. This path is permissionless-by-design for funds that
/// arrive through authenticated Stargate compose callbacks, subject to the
/// endpoint/pool/source-EID checks. Any whitelisted Stargate sender on a
/// whitelisted source EID may choose `recipient`, `swapSteps`, and
/// `minAmountOut` for its own bridged funds.
/// Stargate delivers assets to this contract before lzCompose() is called, and
/// the adapter requires the local balance of the compose token to be at least
/// `amountLD` before forwarding. Any extra dust is left behind on the adapter
/// instead of being mixed into the current compose delivery. For native ETH
/// pools, the adapter wraps exactly `amountLD` to WETH.
contract StargateSwapAdapter is StargateAdapterBase {
    error ReceiverAdapterDisabled();

    // Same event ABI as historical receiver fallbacks. New generations emit
    // fallback here; successful executions continue to emit on the receiver.
    event BridgeSwapFallback(
        address indexed recipient, address token, uint256 amount
    );

    /// @dev Outer gas reserve kept back from `executeSwapExternal` so OOG
    /// detection and fallback token refunds always succeed.
    uint256 private constant SWAP_OUTER_GAS_RESERVE = 85_000;

    IBridgeSwapExecutor public immutable receiver;

    constructor(
        address receiver_,
        address admin_,
        address guardian_,
        address weth_
    ) StargateAdapterBase(admin_, guardian_, weth_) {
        receiver = IBridgeSwapExecutor(receiver_);
    }

    function _isAuthorizedSelfExecutor(
        address executor,
        bytes calldata userPayload,
        uint32,
        bytes32
    ) internal pure override returns (bool) {
        // userPayload = abi.encode(recipient, swapSteps, minAmountOut, nativeGasDrop, swapDeadline).
        if (executor == address(0) || userPayload.length < 160) return false;
        (bool ok, address recipient) = _tryDecodeAddressWord(userPayload, 0);
        return ok && executor == recipient;
    }

    function _processCompose(
        address token,
        uint256 amountLD,
        bytes calldata userPayload,
        uint32,
        bytes32
    ) internal override {
        token = _prepareInboundToken(token, amountLD);

        (
            address recipient,
            SwapStep[] memory swapSteps,
            uint256 minAmountOut,
            uint256 nativeGasDrop,
            uint256 swapDeadline
        ) = abi.decode(
            userPayload, (address, SwapStep[], uint256, uint256, uint256)
        );

        // A governance pause must park funds for recovery, not refund them.
        // Keep this outside the refund boundary, as on the legacy receiver.
        if (!receiver.whitelistedAdapters(address(this))) {
            revert ReceiverAdapterDisabled();
        }

        // Roll forwarding AND execution back together. Guard the self-call
        // against OOG so an under-gassed swap reverts `ComposeOutOfGas()`
        // instead of entering fallback and burning the compose GUID.
        (bool ok,) = BridgeOogGuardLib.callSelfWithOogGuard(
            abi.encodeCall(
                this.executeSwapExternal,
                (
                    token,
                    amountLD,
                    recipient,
                    swapSteps,
                    minAmountOut,
                    nativeGasDrop,
                    swapDeadline
                )
            ),
            0,
            SWAP_OUTER_GAS_RESERVE
        );
        if (!ok) {
            SafeTransferLib.safeTransfer(token, recipient, amountLD);
            emit BridgeSwapFallback(recipient, token, amountLD);
        }
    }

    /// @dev Only the authenticated processing self-call can reach this leg.
    /// Reverting it restores the exact inbound amount to the adapter before
    /// refunding; receiver dust and later deliveries are never the refund pot.
    function executeSwapExternal(
        address token,
        uint256 amount,
        address recipient,
        SwapStep[] calldata swapSteps,
        uint256 minAmountOut,
        uint256 nativeGasDrop,
        uint256 swapDeadline
    ) external {
        if (msg.sender != address(this)) revert OnlySelf();
        SafeTransferLib.safeTransfer(token, address(receiver), amount);
        receiver.executeSwapStrict(
            token,
            amount,
            recipient,
            swapSteps,
            minAmountOut,
            nativeGasDrop,
            swapDeadline
        );
    }
}
