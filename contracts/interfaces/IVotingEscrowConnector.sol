// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Farm } from "contracts/structs/FarmStrategyStructs.sol";

/// @notice Connector surface for a voting escrow whose NFTs (locks) the
/// Sickle holds. The farm is the escrow (`stakingContract`). Only
/// VotingEscrowStrategy uses it, so it can check each lock's settings: the
/// connector's `IFarmConnector.claim` and `deposit` refuse, which keeps
/// strategies that know nothing of locks from claiming or funding them.
/// @dev The mutators are delegatecalled by the Sickle. `vote` and
/// `claimRemote` may carry message fees for other chains as `msg.value`;
/// whatever is not spent or is refunded goes back to the Sickle's
/// MessageFeeAccount balance. The views decode the protocol's extraData so the
/// strategy learns which locks a call touches without knowing its encoding.
interface IVotingEscrowConnector {
    /// @notice Set the gauge votes of Sickle-held locks. The locks and their
    /// allocations are protocol-specific and encoded in `extraData`.
    function vote(
        Farm calldata farm,
        bytes calldata extraData
    ) external payable;

    /// @notice Claim rewards of Sickle-held locks on other chains, paid there
    /// to the owner's recipient for each chain.
    function claimRemote(
        Farm calldata farm,
        bytes calldata extraData
    ) external payable;

    /// @notice Claim rewards of Sickle-held locks on the escrow's own chain
    /// to the Sickle.
    function claimRewards(
        Farm calldata farm,
        bytes calldata extraData
    ) external;

    /// @notice Add the Sickle's escrow token above `retained` to the stake of
    /// lock `tokenId`, keeping its end and mode.
    /// @param retained Balance the Sickle held before the operation, which
    /// stays where it is.
    function stake(
        Farm calldata farm,
        uint256 tokenId,
        uint256 retained
    ) external;

    /// @return The token a lock's stake is made of.
    function stakeToken(
        Farm calldata farm
    ) external view returns (address);

    /// @return Whether lock `tokenId` can take more stake now (for example, a
    /// fixed lock that has ended cannot).
    function canStake(
        Farm calldata farm,
        uint256 tokenId
    ) external view returns (bool);

    /// @return tokenIds The locks a `claimRewards` extraData claims, in order.
    function claimedLocks(
        Farm calldata farm,
        bytes calldata extraData
    ) external view returns (uint256[] memory tokenIds);

    /// @return tokenIds The locks a `vote` extraData votes, in order.
    /// @return messageFees Each entry's message fees to other chains.
    function votedLocks(
        Farm calldata farm,
        bytes calldata extraData
    )
        external
        view
        returns (uint256[] memory tokenIds, uint256[] memory messageFees);

    /// @return tokenIds The locks a `claimRemote` extraData claims, in order.
    /// @return messageFees Each entry's message fees to other chains.
    function remoteClaimedLocks(
        Farm calldata farm,
        bytes calldata extraData
    )
        external
        view
        returns (uint256[] memory tokenIds, uint256[] memory messageFees);
}
