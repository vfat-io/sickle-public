// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Farm } from "contracts/interfaces/IFarmConnector.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import { NftSettings } from "contracts/interfaces/INftSettingsRegistry.sol";
import { NftZapIn } from "contracts/structs/NftZapStructs.sol";
import { ZapIn } from "contracts/structs/ZapStructs.sol";

/// @notice The signed deposit ABI deployed with the legacy OP Stack and
/// Etherlink source senders and keeper router.
/// @dev Keep the original enum bounds and tuple encoding. New strategy modes
/// belong to the strategy and its adopting transports.
interface ILegacyBridgeDeposit {
    enum DepositMode {
        FarmDeposit,
        FarmIncrease,
        NftDeposit,
        NftIncrease
    }

    struct DepositParams {
        DepositMode mode;
        uint256 minAmount;
        uint256 nativeGasDrop;
        Farm farm;
        ZapIn zap;
        bytes extraData;
        address[] sweepTokens;
        NftDepositParams nftParams;
    }

    struct NftDepositParams {
        INonfungiblePositionManager nft;
        uint256 tokenId;
        NftZapIn nftZap;
        NftSettings settings;
        bool inPlace;
        bytes nftExtraData;
    }

    function depositFromSickleWithSignature(
        address owner,
        address token,
        uint256 amount,
        DepositParams calldata params,
        bytes32 intentId,
        uint256 deadline,
        bytes calldata signature
    ) external;
}
