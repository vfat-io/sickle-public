// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

error InvalidEntry();

/// @notice Owner-fixed condition and minimum newly-created position output.
struct EntryBounds {
    int256 trigger;
    bool atOrAbove;
    uint8 baseTokenIndex;
    uint8 quoteTokenIndex;
    uint256[] minOutput;
    uint256 receiptId;
}
