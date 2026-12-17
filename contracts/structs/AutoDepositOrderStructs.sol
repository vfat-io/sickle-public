// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { EntryBounds } from "contracts/structs/AutoDepositStructs.sol";
import { Farm } from "contracts/structs/FarmStrategyStructs.sol";
import { EkuboPosition } from "contracts/structs/EkuboStructs.sol";
import {
    BalancerPosition
} from "contracts/structs/BalancerStrategyStructs.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import { ILBPair } from "contracts/interfaces/external/lfj/ILBPair.sol";
import { MetricPosition } from "contracts/structs/MetricStrategyStructs.sol";
import {
    MetricLiquidityDelta
} from "contracts/interfaces/external/metric/IMetricOmm.sol";

/// @notice Owner budget and conditions, independent of any execution quote.
struct DepositBudget {
    address[] tokensIn;
    uint256[] amountsIn;
    address[] sweepTokens;
    EntryBounds bounds;
}

struct FarmDepositTarget {
    Farm farm;
    bytes farmData;
}

struct NftDepositTarget {
    Farm farm;
    INonfungiblePositionManager nft;
    int24 tickLower;
    int24 tickUpper;
    bytes farmData;
}

struct BinDepositTarget {
    Farm farm;
    ILBPair lbPair;
    uint256 idSlippage;
    int256[] deltaIds;
    uint256[] distributionX;
    uint256[] distributionY;
    bytes farmData;
}

struct EkuboDepositTarget {
    EkuboPosition position;
    bytes32 salt;
}

struct BalancerDepositTarget {
    BalancerPosition position;
    bytes gaugeData;
}

struct MetricDepositTarget {
    MetricPosition position;
    MetricLiquidityDelta weights;
    bytes extensionData;
}
