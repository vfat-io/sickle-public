// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { BridgeAdapterBase } from "./BridgeAdapterBase.sol";
import { BridgeDepositGuard } from "./BridgeDepositGuard.sol";
import {
    IWormholeCircleIntegration
} from "contracts/bridges/interfaces/IWormholeCircleIntegration.sol";
import {
    BridgeDepositStrategy
} from "contracts/strategies/BridgeDepositStrategy.sol";

/// @title WormholeCctpDepositAdapter
/// @notice Redeems Wormhole Circle Integration transfers and deposits native
/// USDC into a farm position via BridgeDepositStrategy.
/// @dev Uses the same permissionless relay model as the Wormhole token bridge
/// adapters. Wormhole's Circle Integration contract verifies the paired
/// Wormhole and Circle messages, enforces replay protection, and requires this
/// adapter to be the encoded mint recipient before USDC is minted here.
/// @dev The caller picks the gas. A redemption whose deposit runs out of gas
/// reverts `ComposeOutOfGas()`, so both messages stay redeemable; see
/// `BridgeDepositGuard`.
contract WormholeCctpDepositAdapter is BridgeAdapterBase, BridgeDepositGuard {
    BridgeDepositStrategy public immutable strategy;
    IWormholeCircleIntegration public immutable circleIntegration;

    constructor(
        address strategy_,
        address circleIntegration_,
        address admin_,
        address guardian_
    ) BridgeAdapterBase(admin_, guardian_) {
        strategy = BridgeDepositStrategy(strategy_);
        circleIntegration = IWormholeCircleIntegration(circleIntegration_);
    }

    /// @notice Redeem a Wormhole CCTP transfer-with-payload and deposit into a
    /// farm position.
    /// @param redeemParams Wormhole message plus paired Circle message and
    /// attestation.
    function redeemTokensWithPayload(
        IWormholeCircleIntegration.RedeemParameters calldata redeemParams
    ) external payable {
        IWormholeCircleIntegration.DepositWithPayload memory deposit =
            circleIntegration.redeemTokensWithPayload(redeemParams);

        GuardedDeposit memory d;
        (d.sickleOwner, d.params, d.intentId, d.deadline, d.signature) =
            abi.decode(
                deposit.payload,
                (
                    address,
                    BridgeDepositStrategy.DepositParams,
                    bytes32,
                    uint256,
                    bytes
                )
            );

        d.token = address(uint160(uint256(deposit.token)));
        d.amount = deposit.amount;
        if (msg.value > 0) {
            SafeTransferLib.safeTransferETH(d.sickleOwner, msg.value);
        }
        SafeTransferLib.safeTransfer(d.token, address(strategy), d.amount);
        _executeDepositGuarded(strategy, d);
    }
}
