// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {
    IERC721
} from "lib/openzeppelin-contracts/contracts/interfaces/IERC721.sol";
import { Farm } from "contracts/interfaces/IFarmConnector.sol";
import {
    IKatanaAvKatVault
} from "contracts/interfaces/external/katana/IKatanaAvKatVault.sol";
import {
    IKatanaCampaignPayout
} from "contracts/interfaces/external/katana/IKatanaCampaignPayout.sol";
import {
    IKatanaVotingEscrow
} from "contracts/interfaces/external/katana/IKatanaVotingEscrow.sol";

/// @title IKatanaVKatConnector
/// @notice Interface for KatanaVKatConnector's strategy-only conversion
/// entrypoint and immutable protocol bindings.
/// @dev Conversions are reached only through `KatanaVKatStrategy.harvest` so
/// fees and payouts are strictly scoped to the newly minted avKAT delta rather
/// than sweeping pre-existing avKAT vault principal held by the Sickle.
interface IKatanaVKatConnector {
    function votingEscrow() external view returns (IKatanaVotingEscrow);

    function avKatVault() external view returns (IKatanaAvKatVault);

    function campaignPayout() external view returns (IKatanaCampaignPayout);

    function vKatLockNft() external view returns (IERC721);

    function convert(
        Farm calldata farm,
        bytes memory extraData
    ) external returns (uint256 sharesMinted);
}
