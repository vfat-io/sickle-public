// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @notice A position of any kind. `position` is the ABI encoding of the
/// kind's native identity struct (Farm, NftPosition, BinPosition,
/// EkuboPosition, ...); only the kind's module interprets it.
struct PositionRef {
    bytes32 kind;
    bytes position;
}

/// @notice One Sickle.multicall leg: a delegatecall from the Sickle.
struct Step {
    address target;
    bytes data;
}

/// @notice A typed event a core emits for a module. topics[0] is the event
/// signature and topics[1] the Sickle, as every existing action event has.
struct Log {
    bytes32[] topics;
    bytes data;
}

/// @notice A position's multi-compound opt-in, with its destination
/// resolved. `binding` pins anything the position key does not carry (an
/// NFT source's reward farm); zero when the kind needs none.
struct PositionLink {
    bool enabled;
    bytes32 targetId;
    bytes32 binding;
}

/// @notice A source of a multi-position harvest or compound, with the
/// kind-specific claim parameters.
struct SourceClaim {
    PositionRef ref;
    bytes claim;
}

/// @notice A module's plan for adding consolidated rewards to a destination.
/// The core runs: `pre`, then preLogs, then [fee leg, `add`, sweep leg] in
/// one multicall, then `post`, then postLogs.
struct CompoundPlan {
    Step[] pre;
    Log[] preLogs;
    Step[] add;
    Step[] post;
    Log[] postLogs;
}
