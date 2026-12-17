// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Nami's MerkleClaimFactory, the entry point for the daily
/// trading-fee payouts of Genesis farm positions. Each paid day is a
/// MerkleClaim clone created by the factory. A payout is owed to the holder of
/// the position NFT, and the claim paths treat the caller as that holder.
interface INamiMerkleClaimFactory {
    struct TokenClaim {
        address token;
        /// @dev Cumulative amount owed in this clone, not the unclaimed part.
        uint256 amount;
        bytes32[] proof;
    }

    struct ClaimRequest {
        /// @dev A clone created by the factory; anything else reverts.
        address claim;
        TokenClaim[] claims;
    }

    /// @notice Claims every request for the caller (or the owner of a calling
    /// Nami Batcher account) and pays `to`. A token already claimed pays 0.
    function claim(
        ClaimRequest[] calldata requests,
        address to
    ) external returns (uint256[][] memory paid);

    function isMerkleClaim(
        address claim
    ) external view returns (bool);
}
