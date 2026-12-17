// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { PositionRef } from "contracts/structs/PositionModuleStructs.sol";

/// @notice PositionModuleRegistry's lifecycle relay, called by a recognized
/// Sickle (from a family settings library it delegatecalls).
interface IPositionLifecycleRelay {
    function relayMoved(
        PositionRef calldata from,
        PositionRef calldata to,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external;

    function relayClosed(
        PositionRef calldata ref
    ) external;

    function relayRetarget(
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external;
}
