// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @notice Kind tags and settings namespaces shared by the position modules,
/// the policy registry and the family libraries that relay lifecycle events.
library PositionKinds {
    bytes32 internal constant FARM = keccak256("sickle.position.farm.v1");
    bytes32 internal constant NFT = keccak256("sickle.position.nft.v1");
    bytes32 internal constant ERC6909 = keccak256("sickle.position.erc6909.v1");
    bytes32 internal constant BIN = keccak256("sickle.position.bin.v1");
    bytes32 internal constant EKUBO = keccak256("sickle.position.ekubo.v1");

    /// @dev Settings namespaces. NFT and ERC-6909 positions share one, so a
    /// position has one consent slot whatever kind tag reaches it.
    bytes32 internal constant FARM_NS = keccak256("sickle.policy.farm");
    bytes32 internal constant NFT_NS = keccak256("sickle.policy.nft");
    bytes32 internal constant BIN_NS = keccak256("sickle.policy.bin");
    bytes32 internal constant EKUBO_NS = keccak256("sickle.policy.ekubo");

    /// @dev Destination identities. Farm and NFT destinations keep the
    /// legacy CompoundTarget shape, so legacy opt-ins read through modules
    /// name the same destination; an Ekubo destination is its exact range.
    bytes32 internal constant LEGACY_TARGET =
        keccak256("sickle.target.compound-target");
    bytes32 internal constant EKUBO_TARGET = keccak256("sickle.target.ekubo");
}
