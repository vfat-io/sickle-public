// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";

enum FarmFamily {
    Farm,
    Nft,
    Erc6909,
    Ekubo,
    Bin
}

struct StrategyBatchBindings {
    address farm;
    address nft;
    address erc6909;
    address ekubo;
    address bin;
    address metric;
}

function isNativeDepositToken(address token) pure returns (bool) {
    return token == address(0) || token == 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
}

/// @dev Delegatecall preserves the full batch value. Forward only the native
/// input of this leg. TransferLib validates the arrays and native sentinels.
function legValue(
    address strategyAddress,
    address[] calldata tokensIn,
    uint256[] calldata amountsIn
) view returns (uint256) {
    address executingAddress;
    assembly ("memory-safe") { executingAddress := address() }
    if (executingAddress == strategyAddress) return msg.value;
    if (tokensIn.length != amountsIn.length) {
        revert ITransferLib.ArrayLengthMismatch();
    }
    for (uint256 i; i < tokensIn.length; ++i) {
        if (isNativeDepositToken(tokensIn[i])) return amountsIn[i];
    }
    return 0;
}
