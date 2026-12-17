// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { StargateAdapterBase } from "./StargateAdapterBase.sol";
import { BridgeRouteReceiver } from "contracts/bridges/BridgeRouteReceiver.sol";

contract StargateRouteAdapter is StargateAdapterBase {
    error InsufficientNativeForNextHop(uint256 provided, uint256 required);

    BridgeRouteReceiver public immutable receiver;

    constructor(
        address receiver_,
        address admin_,
        address guardian_,
        address weth_
    ) StargateAdapterBase(admin_, guardian_, weth_) {
        receiver = BridgeRouteReceiver(payable(receiver_));
    }

    function _isAuthorizedSelfExecutor(
        address executor,
        bytes calldata userPayload,
        uint32,
        bytes32
    ) internal pure override returns (bool) {
        if (executor == address(0)) return false;
        (bool ok, uint256 structOffset) = _tryRouteParamsOffset(userPayload);
        if (!ok) return false;
        (bool addrOk, address fallbackRecipient) =
            _tryDecodeAddressWord(userPayload, structOffset);
        return addrOk && executor == fallbackRecipient;
    }

    struct _NextHopFunding {
        bool ok;
        address bridgeContract;
        bool hasSelector;
        bytes4 selector;
        address bridgeToken;
        uint256 nativeValue;
    }

    function _beforeConsumeCompose(
        bytes calldata userPayload
    ) internal view override {
        // Guard the native fee before consuming `_guid` against the actual
        // eligible hub-funding allowance and free hub ETH balance, so a
        // caller cannot strip the Executor native drop (or rely on an
        // ineligible / underfunded hub allowance) and force hub fallback.
        _NextHopFunding memory info = _tryDecodeNextHopFunding(userPayload);
        if (!info.ok || msg.value >= info.nativeValue) return;

        uint256 eligibleHubFunding = _eligibleHubNativeFunding(info);
        uint256 requiredMsgValue = info.nativeValue > eligibleHubFunding
            ? info.nativeValue - eligibleHubFunding
            : 0;
        if (msg.value < requiredMsgValue) {
            revert InsufficientNativeForNextHop(msg.value, requiredMsgValue);
        }
    }

    function _eligibleHubNativeFunding(
        _NextHopFunding memory info
    ) internal view returns (uint256) {
        if (
            info.bridgeToken == address(0) || info.bridgeContract == address(0)
                || !info.hasSelector
        ) {
            return 0;
        }

        uint256 cap = receiver.maxHubNativeFeeByAdapter(address(this));
        if (cap == 0) return 0;

        // Decode the 4th word as uint256 so this view remains compatible with
        // both typed (`bool`) and legacy (`uint256`) receiver generations.
        (bool policyOk, bytes memory policyData) = address(receiver).staticcall(
            abi.encodeWithSelector(
                receiver.routeSelectorPolicy.selector,
                info.bridgeContract,
                info.selector
            )
        );
        if (!policyOk || policyData.length < 128) return 0;
        (bool registered,, uint256 refundPolicy,) =
            abi.decode(policyData, (bool, uint256, uint256, uint256));
        if (!registered || refundPolicy != receiver.HUB_REFUND_IMPLICIT()) {
            return 0;
        }

        uint256 receiverBalance = address(receiver).balance;
        uint256 reserved = receiver.reservedRefundEth();
        uint256 freeBalance =
            receiverBalance > reserved ? receiverBalance - reserved : 0;
        return cap < freeBalance ? cap : freeBalance;
    }

    function _tryRouteParamsOffset(
        bytes calldata userPayload
    ) internal pure returns (bool ok, uint256 structOffset) {
        // RouteParams is a dynamic struct with 7 head words (224 bytes) behind
        // a 32-byte top-level offset pointer.
        if (userPayload.length < 256) return (false, 0);
        structOffset = uint256(bytes32(userPayload[0:32]));
        if (structOffset > userPayload.length - 224) return (false, 0);
        return (true, structOffset);
    }

    function _tryDecodeNextHopFunding(
        bytes calldata userPayload
    ) internal pure returns (_NextHopFunding memory info) {
        (bool offsetOk, uint256 structOffset) =
            _tryRouteParamsOffset(userPayload);
        if (!offsetOk) return info;

        // nextHop offset is word 4 (+128) inside RouteParams, relative to
        // structOffset; NextHopParams has 5 head words (160 bytes):
        //   +0: bridgeContract (address)
        //   +32: bridgeCalldata (bytes offset relative to nextHopStart)
        //   +64: bridgeToken (address, may be address(0))
        //   +96: minBridgeAmount (uint256)
        //   +128: nativeValue (uint256)
        uint256 nextHopRel = uint256(
            bytes32(userPayload[structOffset + 128:structOffset + 160])
        );
        if (nextHopRel > userPayload.length - structOffset) return info;
        uint256 nextHopStart = structOffset + nextHopRel;
        if (nextHopStart > userPayload.length - 160) return info;

        uint256 bridgeWord =
            uint256(bytes32(userPayload[nextHopStart:nextHopStart + 32]));
        if ((bridgeWord >> 160) != 0) return info;
        info.bridgeContract = address(uint160(bridgeWord));

        uint256 tokenWord = uint256(
            bytes32(userPayload[nextHopStart + 64:nextHopStart + 96])
        );
        if ((tokenWord >> 160) != 0) return info;
        info.bridgeToken = address(uint160(tokenWord));

        uint256 calldataRel = uint256(
            bytes32(userPayload[nextHopStart + 32:nextHopStart + 64])
        );
        if (calldataRel > userPayload.length - nextHopStart) return info;
        uint256 cdOffset = nextHopStart + calldataRel;
        if (cdOffset > userPayload.length - 32) return info;
        uint256 cdLen = uint256(bytes32(userPayload[cdOffset:cdOffset + 32]));
        uint256 cdStart = cdOffset + 32;
        if (cdLen > userPayload.length - cdStart) return info;
        if (cdLen >= 4) {
            info.hasSelector = true;
            info.selector = bytes4(userPayload[cdStart:cdStart + 4]);
        }

        info.nativeValue = uint256(
            bytes32(userPayload[nextHopStart + 128:nextHopStart + 160])
        );
        info.ok = true;
    }

    function _processCompose(
        address token,
        uint256 amountLD,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) internal override {
        token = _prepareInboundToken(token, amountLD);

        BridgeRouteReceiver.RouteParams memory params =
            abi.decode(userPayload, (BridgeRouteReceiver.RouteParams));

        uint256 forwarded =
            _forwardAvailable(token, address(receiver), amountLD);
        // Bind originator to the Stargate-authenticated (srcEid,
        // composeFrom) pair.
        bytes32 originator = keccak256(abi.encode(srcEid, composeFrom));
        receiver.executeRoute{ value: msg.value }(
            token, forwarded, address(0), 0, originator, params
        );
    }
}
