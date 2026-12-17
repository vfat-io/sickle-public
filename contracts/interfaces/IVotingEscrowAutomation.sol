// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { Farm, HarvestParams } from "contracts/structs/FarmStrategyStructs.sol";
import {
    VotingEscrowCompoundParams
} from "contracts/structs/VotingEscrowStructs.sol";

/// @title IVotingEscrowAutomation
/// @notice Keeper actions on a Sickle's voting-escrow locks, dispatched
/// through `Automation.executeFor`. Each takes the Sickle first (executeFor
/// binds it to the calldata's leading argument). `voteFor` is bound to the
/// VE_VOTE permission bit, `harvestFor` and `claimRemoteFor` to FARM_HARVEST,
/// `compoundFor` to FARM_COMPOUND. Every action checks the settings of each
/// lock it names.
/// @dev `messageFee` pays messages to other chains from the Sickle's
/// MessageFeeAccount balance; zero for actions on the escrow's own chain
/// only.
interface IVotingEscrowAutomation {
    /// @notice Set the gauge votes of locks held by `sickle`, as the owner's
    /// `vote` would. Each lock must have vote automation on, and its message
    /// fees must be within its own limit.
    /// @param messageFee The sum of every entry's message fees.
    function voteFor(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 messageFee
    ) external;

    /// @notice Claim rewards of locks held by `sickle` on other chains, paid
    /// to the owner's recipients there. Each lock must have reward automation
    /// on, and its message fees must be within its own limit.
    /// @param messageFee The sum of every entry's message fees.
    function claimRemoteFor(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 messageFee
    ) external;

    /// @notice Claim the rewards of locks set to harvest and pay them to the
    /// owner. Every claimed lock must be set to harvest into the same token,
    /// and every swap must produce that token (no swaps when it is unset).
    function harvestFor(
        Sickle sickle,
        Farm calldata farm,
        HarvestParams calldata params,
        address[] calldata sweepTokens
    ) external;

    /// @notice Claim the rewards of locks set to compound, swap them into the
    /// escrow token and add it to `params.target`. Every claimed lock must
    /// name `params.target` as its compound target.
    function compoundFor(
        Sickle sickle,
        Farm calldata farm,
        VotingEscrowCompoundParams calldata params,
        address[] calldata sweepTokens
    ) external;
}
