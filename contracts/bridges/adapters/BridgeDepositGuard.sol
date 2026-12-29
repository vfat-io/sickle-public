// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {
    BridgeDepositStrategy
} from "contracts/strategies/BridgeDepositStrategy.sol";
import {
    BridgeOogGuardLib
} from "contracts/bridges/libraries/BridgeOogGuardLib.sol";

/// @title BridgeDepositGuard
/// @notice Runs a `BridgeDepositStrategy` deposit so that a delivery relayed
/// with too little gas reverts instead of being refunded.
/// @dev `executeDeposit` catches a failed deposit, consumes the signed intent
/// and refunds the owner. It cannot tell a deposit that ran out of gas from
/// one that cannot succeed, so whoever picks the gas of the delivery could
/// turn a good deposit into a refund and spend the bridge message for good.
///
/// For adapters whose bridge rolls the delivery back when the handler
/// reverts: the message then stays redeemable and `ComposeOutOfGas()` asks
/// for more gas. Do not use it where the bridge keeps the tokens on the
/// adapter after a revert (Stargate and Omnibridge have their own guards).
///
/// Out of gas is recognised from what the call left unspent (see
/// `BridgeOogGuardLib`), and only matters when the deposit was refunded:
///   - The owner had no Sickle: a refund leaves it undeployed.
///   - A gas drop came along: a deposit pays it to the owner in native, a
///     refund returns it wrapped.
///   - Otherwise a refund credits the owner with `token`, which a deposit
///     never does unless `token` is in `sweepTokens`. If it is, the deposit
///     runs through `executeDepositStrict` first, which reverts instead of
///     refunding. When that fails with gas to spare the deposit cannot
///     succeed, and `executeDeposit` refunds it.
abstract contract BridgeDepositGuard {
    /// @dev Gas kept back from the strategy call for the checks after it.
    uint256 internal constant STRATEGY_POST_CHECK_RESERVE = 35_000;

    /// @param gasToken The wrapped native token delivered for a gas drop, or
    /// zero when the bridge delivered only `token`.
    struct GuardedDeposit {
        address token;
        uint256 amount;
        address gasToken;
        uint256 gasAmount;
        address sickleOwner;
        BridgeDepositStrategy.DepositParams params;
        bytes32 intentId;
        uint256 deadline;
        bytes signature;
    }

    struct OwnerState {
        bool intentUsed;
        bool hasSickle;
        uint256 tokenBalance;
        uint256 nativeBalance;
    }

    /// @dev Deposits tokens already transferred to `strategy`.
    function _executeDepositGuarded(
        BridgeDepositStrategy strategy,
        GuardedDeposit memory d
    ) internal {
        OwnerState memory before = _ownerState(strategy, d);

        if (d.gasToken == address(0) && before.hasSickle && _isSwept(d)) {
            (bool deposited,,) = BridgeOogGuardLib.callWithGasAccounting(
                address(strategy),
                _strictDepositCall(strategy, d),
                STRATEGY_POST_CHECK_RESERVE
            );
            if (deposited) return;
        }

        (bool ok, bool exhausted, bytes memory reason) = BridgeOogGuardLib.callWithGasAccounting(
            address(strategy),
            _depositCall(strategy, d),
            STRATEGY_POST_CHECK_RESERVE
        );
        if (!ok) {
            assembly {
                revert(add(reason, 32), mload(reason))
            }
        }
        if (exhausted && _mayBeRefund(d, before, _ownerState(strategy, d))) {
            revert BridgeOogGuardLib.ComposeOutOfGas();
        }
    }

    /// @dev Whether the strategy may have refunded a deposit it tried. False
    /// when it tried none: a bad signature, a used intent or an amount below
    /// the minimum is refunded whatever the gas, without using the intent.
    function _mayBeRefund(
        GuardedDeposit memory d,
        OwnerState memory before,
        OwnerState memory current
    ) private pure returns (bool) {
        if (before.intentUsed || !current.intentUsed) return false;
        if (!before.hasSickle) return !current.hasSickle;
        if (d.gasAmount != 0) {
            return current.nativeBalance <= before.nativeBalance;
        }
        return _isSwept(d) || current.tokenBalance > before.tokenBalance;
    }

    function _ownerState(
        BridgeDepositStrategy strategy,
        GuardedDeposit memory d
    ) private view returns (OwnerState memory state) {
        state.intentUsed = strategy.usedIntentIds(d.sickleOwner, d.intentId);
        state.hasSickle =
            strategy.factory().sickles(d.sickleOwner) != address(0);
        state.tokenBalance = IERC20(d.token).balanceOf(d.sickleOwner);
        state.nativeBalance = d.sickleOwner.balance;
    }

    /// @dev Whether a deposit may itself pay `token` to the owner.
    function _isSwept(
        GuardedDeposit memory d
    ) private pure returns (bool) {
        for (uint256 i; i < d.params.sweepTokens.length; ++i) {
            if (d.params.sweepTokens[i] == d.token) return true;
        }
        return false;
    }

    function _strictDepositCall(
        BridgeDepositStrategy strategy,
        GuardedDeposit memory d
    ) private pure returns (bytes memory) {
        return abi.encodeCall(
            strategy.executeDepositStrict,
            (
                d.token,
                d.amount,
                d.sickleOwner,
                d.params,
                d.intentId,
                d.deadline,
                d.signature
            )
        );
    }

    function _depositCall(
        BridgeDepositStrategy strategy,
        GuardedDeposit memory d
    ) private pure returns (bytes memory) {
        if (d.gasToken == address(0)) {
            return abi.encodeCall(
                strategy.executeDeposit,
                (
                    d.token,
                    d.amount,
                    d.sickleOwner,
                    d.params,
                    d.intentId,
                    d.deadline,
                    d.signature
                )
            );
        }
        return abi.encodeCall(
            strategy.executeDepositWithNativeGasDropToken,
            (
                d.token,
                d.amount,
                d.gasToken,
                d.gasAmount,
                d.sickleOwner,
                d.params,
                d.intentId,
                d.deadline,
                d.signature
            )
        );
    }
}
