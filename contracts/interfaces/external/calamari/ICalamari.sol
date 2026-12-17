// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {
    IPoolManager
} from "contracts/interfaces/external/uniswap/v4/IPoolManager.sol";
import {
    PoolId
} from "contracts/interfaces/external/uniswap/v4/types/PoolId.sol";

/// @dev Calamari's AegisHook on Ink (57073): swap-only callbacks
/// (afterInitialize, beforeSwap, afterSwap and their return deltas) with a
/// dynamic LP fee from its DynamicFeeManager. It has no liquidity callbacks.
interface ICalamariHook {
    function poolManager() external view returns (IPoolManager);
    function DYNAMIC_FEE_MANAGER()
        external
        view
        returns (ICalamariDynamicFeeManager);
}

interface ICalamariDynamicFeeManager {
    struct SwapQuote {
        uint24 activeFee;
        uint24 baseFee;
        uint24 surgeFee;
        uint24 maxTicksPerBlock;
        bool manualOverride;
        bool perSwapMode;
        bool inCapEvent;
    }

    function feeQuote(
        PoolId poolId
    ) external view returns (SwapQuote memory);
}
