// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {
    INftFarmConnector,
    NftPosition
} from "contracts/interfaces/INftFarmConnector.sol";
import {
    INamiMerkleClaimFactory
} from "contracts/interfaces/external/nami/INamiMerkleClaimFactory.sol";
import { DelegateModule } from "contracts/modules/DelegateModule.sol";

/// @notice `claim` extraData. Empty extraData claims the farm rewards only.
struct NamiClaimExtraData {
    INamiMerkleClaimFactory.ClaimRequest[] requests;
}

/// @title NamiIncentiveMakerConnector
/// @notice Farm connector for Nami's IncentiveMaker. Nami gauged pools send
/// their whole swap fee to a community vault (communityFee 1000/1000), and
/// Nami pays each farmed position's share of it through MerkleClaim clones.
/// The claim contracts pay whoever calls them, so a position held by a Sickle
/// can only be paid when the Sickle itself claims. `claim` does that before
/// collecting the farm rewards; staking, withdrawal and the reward views are
/// the IncentiveMaker connector's, unchanged.
contract NamiIncentiveMakerConnector is INftFarmConnector, DelegateModule {
    /// @notice A payout token is not among the harvest's reward tokens, so the
    /// strategy would neither charge its fee on it nor pay it out.
    error PayoutTokenNotHarvested(address token);
    error ZeroAddress();

    INamiMerkleClaimFactory public immutable merkleClaimFactory;
    INftFarmConnector public immutable incentiveMakerConnector;

    constructor(
        INamiMerkleClaimFactory merkleClaimFactory_,
        INftFarmConnector incentiveMakerConnector_
    ) {
        if (
            address(merkleClaimFactory_) == address(0)
                || address(incentiveMakerConnector_) == address(0)
        ) {
            revert ZeroAddress();
        }
        merkleClaimFactory = merkleClaimFactory_;
        incentiveMakerConnector = incentiveMakerConnector_;
    }

    function depositExistingNft(
        NftPosition calldata position,
        bytes calldata extraData
    ) external override {
        _delegateToConnector(
            address(incentiveMakerConnector),
            abi.encodeCall(
                INftFarmConnector.depositExistingNft, (position, extraData)
            )
        );
    }

    function withdrawNft(
        NftPosition calldata position,
        bytes calldata extraData
    ) external override {
        _delegateToConnector(
            address(incentiveMakerConnector),
            abi.encodeCall(INftFarmConnector.withdrawNft, (position, extraData))
        );
    }

    /// @dev Runs in the Sickle's context: the factory sees the Sickle as the
    /// user and pays the Sickle, so the strategy's fee charge and sweep that
    /// follow this call handle the payout like any other reward. Every payout
    /// token must therefore be one of `rewardTokens`.
    function claim(
        NftPosition calldata position,
        address[] memory rewardTokens,
        uint128 maxAmount0,
        uint128 maxAmount1,
        bytes calldata extraData
    ) external override {
        if (extraData.length != 0) {
            NamiClaimExtraData memory data =
                abi.decode(extraData, (NamiClaimExtraData));
            _requireHarvested(data.requests, rewardTokens);
            merkleClaimFactory.claim(data.requests, address(this));
        }

        _delegateToConnector(
            address(incentiveMakerConnector),
            abi.encodeCall(
                INftFarmConnector.claim,
                (position, rewardTokens, maxAmount0, maxAmount1, "")
            )
        );
    }

    function earned(
        address user,
        NftPosition calldata position,
        address[] memory rewardTokens
    ) external view override returns (uint256[] memory) {
        return incentiveMakerConnector.earned(user, position, rewardTokens);
    }

    function isStaked(
        address user,
        NftPosition calldata position
    ) external view override returns (bool) {
        return incentiveMakerConnector.isStaked(user, position);
    }

    function _requireHarvested(
        INamiMerkleClaimFactory.ClaimRequest[] memory requests,
        address[] memory rewardTokens
    ) private pure {
        for (uint256 i; i < requests.length; ++i) {
            INamiMerkleClaimFactory.TokenClaim[] memory claims =
            requests[i].claims;
            for (uint256 j; j < claims.length; ++j) {
                if (!_contains(rewardTokens, claims[j].token)) {
                    revert PayoutTokenNotHarvested(claims[j].token);
                }
            }
        }
    }

    function _contains(
        address[] memory tokens,
        address token
    ) private pure returns (bool) {
        for (uint256 i; i < tokens.length; ++i) {
            if (tokens[i] == token) return true;
        }
        return false;
    }
}
