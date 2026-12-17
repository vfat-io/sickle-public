// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @title IGasCostAdapter
/// @notice Per-chain adapter for converting measured L2 gas into native cost.
interface IGasCostAdapter {
    /// @notice Returns the gas-account charge for one automation operation.
    /// @dev Batched executors must pass the per-operation payload, not
    /// `msg.data`.
    /// @param batchSize How many operations share the enclosing transaction.
    /// Components the chain levies once per transaction rather than per
    /// operation are divided by this, so a batch of N does not charge N
    /// Sickles the whole of a cost the keeper paid once. Callers must pass at
    /// least 1.
    ///
    /// @dev This selector is `0x8a563399`; the previous two-argument
    /// `txCost(uint256,bytes)` used `0x302bf43f`. Consumers and adapters must
    /// expose the same signature. A consumer using this interface cannot
    /// charge through a two-argument adapter; replace that incompatible
    /// dependency before wiring it to the consumer.
    function txCost(
        uint256 l2GasUsed,
        bytes calldata data,
        uint256 batchSize
    ) external view returns (uint256);
}
