// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { BridgeDepositGuard } from "./BridgeDepositGuard.sol";
import { CcipAdapterBase } from "./CcipAdapterBase.sol";
import {
    BridgeDepositStrategy
} from "contracts/strategies/BridgeDepositStrategy.sol";
import {
    CcipClient
} from "contracts/interfaces/external/chainlink/ICCIPRouterClient.sol";

/// @title CcipDepositAdapter
/// @notice Receives Chainlink CCIP token + deposit messages and forwards them
/// into `BridgeDepositStrategy`.
/// @dev The source message fixes the callback gas. A deposit that runs out of
/// it reverts `ComposeOutOfGas()`: CCIP then takes the tokens back and marks
/// the message failed, and it can be executed manually with a higher gas
/// limit. See `BridgeDepositGuard`.
contract CcipDepositAdapter is CcipAdapterBase, BridgeDepositGuard {
    error ZeroAddress();

    event CcipDepositReceived(
        bytes32 indexed messageId,
        uint64 indexed sourceChainSelector,
        address indexed sender,
        address token,
        uint256 amount,
        address sickleOwner,
        bytes32 intentId
    );

    BridgeDepositStrategy public immutable strategy;

    constructor(
        address strategy_,
        address admin_,
        address guardian_
    ) CcipAdapterBase(admin_, guardian_) {
        if (strategy_ == address(0)) revert ZeroAddress();
        strategy = BridgeDepositStrategy(strategy_);
    }

    function ccipReceive(
        CcipClient.Any2EVMMessage calldata message
    ) external override {
        address sender = _authorizeMessage(message);
        uint256 count = message.destTokenAmounts.length;
        if (count != 1 && count != 2) {
            revert InvalidTokenAmountCount(count);
        }
        CcipClient.EVMTokenAmount calldata tokenAmount =
            message.destTokenAmounts[0];

        GuardedDeposit memory d;
        (d.sickleOwner, d.params, d.intentId, d.deadline, d.signature) =
            abi.decode(
                message.data,
                (
                    address,
                    BridgeDepositStrategy.DepositParams,
                    bytes32,
                    uint256,
                    bytes
                )
            );

        d.token = tokenAmount.token;
        d.amount =
            _forwardDelivered(d.token, tokenAmount.amount, address(strategy));
        if (count == 2) {
            CcipClient.EVMTokenAmount calldata gasAmount =
                message.destTokenAmounts[1];
            _requireDistinctTokens(d.token, gasAmount.token);
            d.gasToken = gasAmount.token;
            d.gasAmount = _forwardDelivered(
                d.gasToken, gasAmount.amount, address(strategy)
            );
        }
        _executeDepositGuarded(strategy, d);

        emit CcipDepositReceived(
            message.messageId,
            message.sourceChainSelector,
            sender,
            d.token,
            d.amount,
            d.sickleOwner,
            d.intentId
        );
    }
}
