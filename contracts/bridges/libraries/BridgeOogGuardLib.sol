// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @title BridgeOogGuardLib
/// @notice Explicit-gas self-call wrapper that distinguishes genuine
/// deterministic reverts (which may safely enter a fallback/refund path) from
/// out-of-gas failures (which must revert `ComposeOutOfGas` so bridge replay
/// ledgers and LayerZero `EndpointV2.composeQueue` stay retriable).
library BridgeOogGuardLib {
    /// @dev Must keep the exact selector of `StargateAdapterBase.ComposeOutOfGas()`.
    error ComposeOutOfGas();

    /// @dev Minimum gas forwarded to the guarded self-call so every call has
    /// enough budget to distinguish early non-OOG reverts from actual OOG.
    uint256 internal constant MIN_CHILD_GAS = 50_000;

    /// @dev If a failed self-call leaves less than `childGas / 8` (12.5%) of
    /// its forwarded gas unspent — or propagates `ComposeOutOfGas()` from a
    /// nested guarded fallback boundary — treat it as out-of-gas and revert
    /// `ComposeOutOfGas()` instead of entering fallback.
    uint256 internal constant OOG_REMAINING_DENOMINATOR = 8;

    function callSelfWithOogGuard(
        bytes memory callData,
        uint256 value,
        uint256 outerReserve
    ) internal returns (bool ok, bytes memory retData) {
        uint256 postOverhead;
        {
            uint256 callOverhead = value > 0 ? 9_500 : 500;
            uint256 availableGas = gasleft();
            if (availableGas < outerReserve + callOverhead + MIN_CHILD_GAS) {
                revert ComposeOutOfGas();
            }
            postOverhead = availableGas - callOverhead;
        }

        uint256 childGas;
        {
            uint256 eip150Cap = postOverhead - (postOverhead >> 6);
            uint256 reserveCap = postOverhead - outerReserve;
            childGas = eip150Cap < reserveCap ? eip150Cap : reserveCap;
        }
        uint256 expectedParentKept = postOverhead - childGas;

        uint256 gasAfter;
        bool propagatedOog;
        bytes4 oogSelector = ComposeOutOfGas.selector;
        assembly {
            ok := call(
                childGas,
                address(),
                value,
                add(callData, 32),
                mload(callData),
                0,
                0
            )
            gasAfter := gas()
            if iszero(ok) {
                if eq(returndatasize(), 4) {
                    returndatacopy(0, 0, 4)
                    propagatedOog := eq(
                        and(
                            mload(0),
                            0xffffffff00000000000000000000000000000000000000000000000000000000
                        ),
                        oogSelector
                    )
                }
            }
        }

        if (!ok) {
            if (propagatedOog) revert ComposeOutOfGas();
            uint256 unspentChildGas = gasAfter > expectedParentKept
                ? gasAfter - expectedParentKept
                : 0;
            if (unspentChildGas < childGas / OOG_REMAINING_DENOMINATOR) {
                revert ComposeOutOfGas();
            }
        }

        assembly {
            let size := returndatasize()
            if gt(size, 0) {
                retData := mload(0x40)
                mstore(retData, size)
                returndatacopy(add(retData, 32), 0, size)
                mstore(
                    0x40,
                    add(add(retData, 32), and(add(size, 31), not(31)))
                )
            }
        }
    }

    /// @notice Execute an external call with explicit gas accounting so a
    /// Stargate compose adapter can detect both direct OOG reverts and inner
    /// OOG-triggered fallbacks in an unchanged downstream contract (such as
    /// `BridgeDepositStrategy.executeStargateDeposit`), without modifying that
    /// downstream contract for unrelated bridge providers (e.g. Omnibridge).
    function _computeChildGas(
        uint256 outerReserve,
        uint256 callOverhead
    ) private view returns (uint256 childGas, uint256 expectedParentKept) {
        uint256 availableGas = gasleft();
        if (availableGas < outerReserve + callOverhead + MIN_CHILD_GAS) {
            revert ComposeOutOfGas();
        }
        uint256 postOverhead = availableGas - callOverhead;
        uint256 eip150Cap = postOverhead - (postOverhead >> 6);
        uint256 reserveCap = postOverhead - outerReserve;
        childGas = eip150Cap < reserveCap ? eip150Cap : reserveCap;
        expectedParentKept = postOverhead - childGas;
    }

    function callWithGasAccounting(
        address target,
        bytes memory callData,
        uint256 outerReserve
    ) internal returns (bool ok, bool exhausted, bytes memory retData) {
        (uint256 childGas, uint256 expectedParentKept) =
            _computeChildGas(outerReserve, 500);

        uint256 gasAfter;
        bool propagatedOog;
        {
            bytes4 oogSelector = ComposeOutOfGas.selector;
            assembly {
                ok := call(
                    childGas,
                    target,
                    0,
                    add(callData, 32),
                    mload(callData),
                    0,
                    0
                )
                gasAfter := gas()
                if iszero(ok) {
                    if eq(returndatasize(), 4) {
                        returndatacopy(0, 0, 4)
                        propagatedOog := eq(
                            and(
                                mload(0),
                                0xffffffff00000000000000000000000000000000000000000000000000000000
                            ),
                            oogSelector
                        )
                    }
                }
            }
        }

        uint256 unspentChildGas =
            gasAfter > expectedParentKept ? gasAfter - expectedParentKept : 0;
        exhausted = unspentChildGas < childGas / OOG_REMAINING_DENOMINATOR;

        if (!ok && (propagatedOog || exhausted)) {
            revert ComposeOutOfGas();
        }

        assembly {
            let size := returndatasize()
            if gt(size, 0) {
                retData := mload(0x40)
                mstore(retData, size)
                returndatacopy(add(retData, 32), 0, size)
                mstore(
                    0x40,
                    add(add(retData, 32), and(add(size, 31), not(31)))
                )
            }
        }
    }
}
