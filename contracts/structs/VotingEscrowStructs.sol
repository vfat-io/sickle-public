// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { RewardConfig } from "contracts/structs/PositionSettingsStructs.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";

/// @notice Where rewards claimed on another chain are paid.
struct RemoteRecipient {
    uint256 chainId;
    address recipient;
}

/// @notice Account-wide options for a voting-escrow farm, ABI-encoded in the
/// farm's `PositionSettings.extraData`. Empty extraData means the defaults:
/// no fee reserve, remote rewards paid to the owner when the owner is an
/// externally owned account, and no paid keeper actions for locks without
/// settings of their own.
/// @param maxMessageFee The message-fee limit of locks that have no settings
/// of their own (see `VotingEscrowLockSettings.maxMessageFee`). A lock with
/// its own settings uses its own limit.
/// @param feeReserveTarget Native amount the Sickle's fee balance is topped
/// up to from claimed native rewards. Zero disables the top-up. Per account,
/// as the balance it fills is.
/// @param remoteRecipients Per-chain recipients for remote rewards, required
/// on any chain where the owner is a contract. Per account: they name the
/// owner's own address on each chain, as the Sickle owner is on this one.
struct VotingEscrowOptions {
    uint256 maxMessageFee;
    uint256 feeReserveTarget;
    RemoteRecipient[] remoteRecipients;
}

/// @notice One lock's automation, set by its owner through
/// VotingEscrowStrategy and enforced on every keeper action that names it.
/// @param rewardConfig What the keeper does with the lock's rewards: nothing
/// (`None`), claim and pay them to the owner, swapped only into
/// `harvestTokenOut` when it is set (`Harvest`), or claim them, swap them into
/// the escrow token and add them to `compoundTarget` (`Compound`).
/// @param compoundTarget The lock that receives this lock's compounded
/// rewards. Zero means the lock itself. It must be held by the same Sickle
/// and able to take more stake (a fixed lock that has ended cannot). Zero
/// unless `rewardConfig` is `Compound`.
/// @param automateVotes Whether the keeper may vote the lock. The account's
/// VE_VOTE consent is also required, as for every automation category.
/// @param maxMessageFee Most native the keeper may spend from the Sickle's
/// fee balance on this lock's messages to other chains in one vote or one
/// remote claim. Zero keeps the keeper on the escrow's own chain for it.
struct VotingEscrowLockSettings {
    RewardConfig rewardConfig;
    uint256 compoundTarget;
    bool automateVotes;
    uint256 maxMessageFee;
}

/// @notice The lock-specific part of a lock's settings, ABI-encoded in its
/// `NftSettings.extraData` in the NftSettingsRegistry, under
/// `NftKey(sickle, escrow, tokenId)`. The reward choice is the record's own
/// `automateRewards` and `rewardConfig`. A record whose extraData is empty is
/// not the lock's own: the lock then follows its account's settings.
struct VotingEscrowLockOptions {
    uint256 compoundTarget;
    bool automateVotes;
    uint256 maxMessageFee;
}

/// @notice A compound of the rewards of the locks claimed in
/// `claimExtraData` into one lock.
/// @param claimExtraData The connector's claim list (for Aero,
/// `AeroRewardsClaim[]`).
/// @param rewardTokens Tokens the compound fee is charged on.
/// @param swaps Swaps of the claimed rewards into the escrow token.
/// @param target The lock that receives the escrow token. On the keeper's
/// path every claimed lock must name it as its compound target.
struct VotingEscrowCompoundParams {
    bytes claimExtraData;
    address[] rewardTokens;
    SwapParams[] swaps;
    uint256 target;
}

/// @notice An owner top-up of one lock.
/// @param tokenId The lock that receives the escrow token.
/// @param tokensIn The tokens taken from the owner's wallet, native ETH as
/// TransferLib's ETH address with its amount sent as value.
/// @param amountsIn The amount of each.
/// @param swaps Swaps into the escrow token, each with its minimum output.
/// A top-up without swaps is free.
struct VotingEscrowIncreaseParams {
    uint256 tokenId;
    address[] tokensIn;
    uint256[] amountsIn;
    SwapParams[] swaps;
}
