// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

/// @notice Keeper policy for one Sickle/pool/salt position.
/// @dev Prices are the pool's native Q64.64 ratio. A zero price disables the
/// corresponding bound. Slippage, price impact and delay use the standard
/// keeper settings and are consumed during off-chain preparation.
struct MetricRebalanceConfig {
    uint16 bufferBinsBelow;
    uint16 bufferBinsAbove;
    uint16 targetBinsBelow;
    uint128 minPriceX64;
    uint128 maxPriceX64;
    uint16 slippageBps;
    uint16 priceImpactBps;
    uint8 delayMin;
}

struct MetricExitConfig {
    uint128 priceLowX64;
    uint128 priceHighX64;
    address tokenOutLow;
    address tokenOutHigh;
    uint16 slippageBps;
    uint16 priceImpactBps;
}

struct MetricSettings {
    bool autoRebalance;
    MetricRebalanceConfig rebalanceConfig;
    bool autoExit;
    MetricExitConfig exitConfig;
}
