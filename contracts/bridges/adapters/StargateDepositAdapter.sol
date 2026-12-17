// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { StargateAdapterBase } from "./StargateAdapterBase.sol";
import {
    BridgeOogGuardLib
} from "contracts/bridges/libraries/BridgeOogGuardLib.sol";
import {
    BridgeDepositStrategy
} from "contracts/strategies/BridgeDepositStrategy.sol";

/// @title StargateDepositAdapter
/// @notice Receives Stargate V2 compose callbacks and deposits into farms
/// via BridgeDepositStrategy. Stargate delivers assets to this contract before
/// lzCompose() is called, and the adapter requires the local balance of the
/// compose token to be at least `amountLD` before forwarding. Any extra dust is
/// left behind on the adapter instead of being mixed into the current compose
/// delivery. For native ETH pools (poolTokens == address(0)), the adapter wraps
/// exactly `amountLD` to WETH.
/// @dev The adapter resolves an authenticated `originator` for the signed
/// intent. For direct sends the originator binds to the LZ compose context
/// `(srcEid, composeFrom)`. For sends routed through a registered hub, the
/// originator is taken from a leading `bytes32` field of the user payload
/// (the hub puts its own first-hop-authenticated source there).
contract StargateDepositAdapter is StargateAdapterBase {
    event TrustedHubComposeFromSet(
        uint32 indexed srcEid, bytes32 indexed composeFrom, bool trusted
    );

    /// @dev Gas kept in `StargateDepositAdapter` after calling
    /// `strategy.executeStargateDeposit` so post-call OOG-fallback inspection
    /// (`usedIntentIds` + `balanceOf`) always completes cleanly.
    uint256 internal constant STRATEGY_POST_CHECK_RESERVE = 35_000;

    BridgeDepositStrategy public immutable strategy;

    /// @notice Per-source-EID set of `composeFrom` values that the adapter
    /// treats as trusted hub receivers. When a compose arrives with one of
    /// these, the originator is taken from the user payload rather than from
    /// the (shared) LZ composeFrom.
    mapping(uint32 srcEid => mapping(bytes32 composeFrom => bool))
        public trustedHubComposeFrom;

    constructor(
        address strategy_,
        address admin_,
        address guardian_,
        address weth_
    ) StargateAdapterBase(admin_, guardian_, weth_) {
        strategy = BridgeDepositStrategy(strategy_);
    }

    function setTrustedHubComposeFrom(
        uint32 srcEid,
        bytes32 composeFrom,
        bool trusted
    ) external onlyAdmin {
        trustedHubComposeFrom[srcEid][composeFrom] = trusted;
        emit TrustedHubComposeFromSet(srcEid, composeFrom, trusted);
    }

    function _isAuthorizedSelfExecutor(
        address executor,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) internal view override returns (bool) {
        if (executor == address(0)) return false;
        if (trustedHubComposeFrom[srcEid][composeFrom]) {
            // Hub-routed: userPayload = abi.encode(bytes32 originator, bytes innerPayload).
            if (userPayload.length < 96) return false;
            uint256 innerOffset = uint256(bytes32(userPayload[32:64]));
            if (innerOffset > userPayload.length - 32) return false;
            uint256 innerLen =
                uint256(bytes32(userPayload[innerOffset:innerOffset + 32]));
            uint256 innerStart = innerOffset + 32;
            if (innerLen < 160 || innerLen > userPayload.length - innerStart) {
                return false;
            }
            (bool hubOk, address hubOwner) =
                _tryDecodeAddressWord(userPayload, innerStart);
            return hubOk && executor == hubOwner;
        }
        // Direct send: userPayload = abi.encode(sickleOwner, params, intentId, deadline, sig).
        if (userPayload.length < 160) return false;
        (bool ok, address sickleOwner) = _tryDecodeAddressWord(userPayload, 0);
        return ok && executor == sickleOwner;
    }

    function _processCompose(
        address token,
        uint256 amountLD,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) internal override {
        token = _prepareInboundToken(token, amountLD);
        uint256 forwarded =
            _forwardAvailable(token, address(strategy), amountLD);

        (address sickleOwner, bytes32 intentId, bytes memory callData) =
            _decodeStargateDepositCall(
                token, forwarded, userPayload, srcEid, composeFrom
            );

        _executeStrategyDepositGuarded(
            token, forwarded, sickleOwner, intentId, callData
        );
    }

    function _decodeStargateDepositCall(
        address token,
        uint256 forwarded,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    )
        internal
        view
        returns (address sickleOwner, bytes32 intentId, bytes memory callData)
    {
        bytes32 originator;
        bytes memory innerPayload;
        if (trustedHubComposeFrom[srcEid][composeFrom]) {
            // Hub-routed: hub embedded the authenticated originator at
            // the head of the payload.
            (originator, innerPayload) =
                abi.decode(userPayload, (bytes32, bytes));
        } else {
            // Direct send: bind to the LZ compose context.
            originator = keccak256(abi.encode(srcEid, composeFrom));
            innerPayload = userPayload;
        }

        BridgeDepositStrategy.DepositParams memory params;
        uint256 deadline;
        bytes memory signature;
        (sickleOwner, params, intentId, deadline, signature) = abi.decode(
            innerPayload,
            (
                address,
                BridgeDepositStrategy.DepositParams,
                bytes32,
                uint256,
                bytes
            )
        );

        callData = abi.encodeCall(
            strategy.executeStargateDeposit,
            (
                token,
                forwarded,
                sickleOwner,
                params,
                intentId,
                deadline,
                originator,
                signature
            )
        );
    }

    function _tryUsedIntentId(
        address owner,
        bytes32 intentId
    ) internal view returns (bool ok, bool used) {
        bytes memory ret;
        (ok, ret) = address(strategy).staticcall(
            abi.encodeWithSelector(
                strategy.usedIntentIds.selector, owner, intentId
            )
        );
        if (!ok || ret.length != 32) return (false, false);
        return (true, abi.decode(ret, (bool)));
    }

    function _executeStrategyDepositGuarded(
        address token,
        uint256 forwarded,
        address sickleOwner,
        bytes32 intentId,
        bytes memory callData
    ) internal {
        (bool hasIntentGetter, bool intentWasUsed) =
            _tryUsedIntentId(sickleOwner, intentId);
        uint256 ownerBalBefore =
            hasIntentGetter ? IERC20(token).balanceOf(sickleOwner) : 0;

        (bool ok, bool exhausted, bytes memory retData) = BridgeOogGuardLib
            .callWithGasAccounting(
            address(strategy), callData, STRATEGY_POST_CHECK_RESERVE
        );
        if (!ok) {
            assembly {
                revert(add(retData, 32), mload(retData))
            }
        }
        // Unchanged BridgeDepositStrategy catches inner bridgeDepositExternal
        // OOG inside _bridgeDepositSafe, marks usedIntentIds, refunds the full
        // principal to sickleOwner, and returns ok == true. Detect that exact
        // OOG-fallback shape and revert ComposeOutOfGas() so composeQueue,
        // consumedComposeGuid, and usedIntentIds all roll back for retry while
        // leaving non-Stargate providers (e.g. Omnibridge) untouched.
        if (exhausted && forwarded > 0 && hasIntentGetter && !intentWasUsed) {
            (, bool intentNowUsed) = _tryUsedIntentId(sickleOwner, intentId);
            if (
                intentNowUsed
                    && IERC20(token).balanceOf(sickleOwner)
                        >= ownerBalBefore + forwarded
            ) {
                revert ComposeOutOfGas();
            }
        }
    }
}
