// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @title IBridgeOriginatorAdapter
/// @notice Source-side bridge adapter interface for hub-routed continuations
/// that must carry a hub-authenticated source originator alongside the runtime
/// bridge amount. Both `amount` and `originator` are top-level static ABI
/// arguments so callers (e.g. `BridgeRouteReceiver`) can invoke the adapter
/// via typed `abi.encodeCall` instead of raw calldata byte-offset patching.
interface IBridgeOriginatorAdapter {
    function bridgeExactAmountWithOriginator(
        address bridgeToken,
        uint256 amount,
        bytes32 originator,
        bytes calldata params
    ) external payable returns (bytes memory result);
}
