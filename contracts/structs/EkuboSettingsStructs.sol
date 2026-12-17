// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { RewardConfig } from "contracts/structs/PositionSettingsStructs.sol";

/// @notice Keeper rebalance policy for one Ekubo range. Ticks are native
/// Ekubo ticks (base 1.000001).
/// @param tickSpacesBelow / tickSpacesAbove The range width the owner
/// consents to: below + above + 1 tick spacings. A keeper rebalance must keep
/// it.
/// @param bufferTicksBelow Rebalance once tick < tickLower - bufferTicksBelow.
/// Negative values trigger before the range is left.
/// @param bufferTicksAbove Rebalance once tick >= tickUpper + bufferTicksAbove.
/// @param cutoffTickLow / cutoffTickHigh Never rebalance at or beyond these.
/// @param shiftEnabled Bind the keeper to one exact target: shifted up,
/// newLower = floor(tick) - entryTickSpacesUp * spacing; shifted down,
/// newUpper = floor(tick) + (entryTickSpacesDown + 1) * spacing; width kept.
/// Without it, the new range must contain the current tick.
/// @param dustBP / priceImpactBP / slippageBP / delayMin ADVISORY, NOT
/// ENFORCED ON-CHAIN, as for NftSettings: range-checked when stored, honoured
/// by the keeper off chain. The executed minimums are the keeper's calldata.
struct EkuboRebalanceConfig {
    uint32 tickSpacesBelow;
    uint32 tickSpacesAbove;
    int32 bufferTicksBelow;
    int32 bufferTicksAbove;
    int32 cutoffTickLow;
    int32 cutoffTickHigh;
    bool shiftEnabled;
    int32 entryTickSpacesUp;
    int32 entryTickSpacesDown;
    uint256 dustBP;
    uint256 priceImpactBP;
    uint256 slippageBP;
    uint8 delayMin;
    RewardConfig rewardConfig;
}

/// @notice Keeper exit once the pool tick leaves [triggerTickLow,
/// triggerTickHigh). `exitTokenOut*`, `priceImpactBP` and `slippageBP` are
/// advisory, as for NftSettings.
struct EkuboExitConfig {
    int32 triggerTickLow;
    int32 triggerTickHigh;
    address exitTokenOutLow;
    address exitTokenOutHigh;
    uint256 priceImpactBP;
    uint256 slippageBP;
}

/// @notice Owner consent for keeper actions on one Ekubo range, keyed by the
/// full EkuboKey. `rewardConfig` covers the range's swap fees: Harvest sends
/// them to the owner, Compound adds them back to the same range.
struct EkuboSettings {
    bool autoRebalance;
    EkuboRebalanceConfig rebalanceConfig;
    bool automateRewards;
    RewardConfig rewardConfig;
    bool autoExit;
    EkuboExitConfig exitConfig;
    /// @dev Retired top-up flag; retained for registry wire/storage
    /// compatibility.
    bool autoDeposit;
}
