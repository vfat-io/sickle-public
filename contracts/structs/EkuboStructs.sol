// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import {
    EkuboPoolKey,
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";

/// @notice One Ekubo v3 liquidity position, as Ekubo defines it: a range of
/// one pool held by one Positions NFT. An NFT can hold any number of ranges,
/// in any pools. Core keys each range by (locker = `positions`, salt = the
/// low 192 bits of `tokenId`, pool id, ticks), so the full tuple, not the
/// token id, identifies a position.
/// @param positions The Positions NFT contract. Ekubo runs more than one; the
/// strategy accepts those ConnectorRegistry maps to the Ekubo connector.
/// @param tokenId The NFT. Zero only in a mint target (EkuboAddLiquidity).
/// @param poolKey (token0, token1, config); token0 = address(0) is native ETH.
/// @param tickLower Native Ekubo tick: a power of 1.000001, never a Uniswap
/// 1.0001 tick and never scaled by the tick spacing.
/// @param tickUpper Native Ekubo tick.
struct EkuboPosition {
    IEkuboPositions positions;
    uint256 tokenId;
    EkuboPoolKey poolKey;
    int32 tickLower;
    int32 tickUpper;
}

/// @notice A range inside an NFT the caller already names.
struct EkuboRange {
    EkuboPoolKey poolKey;
    int32 tickLower;
    int32 tickUpper;
}

/// @notice Settings key: one position of one Sickle.
struct EkuboKey {
    Sickle sickle;
    EkuboPosition position;
}

/// @param position Target range. `tokenId == 0` mints a new NFT with `salt`;
/// otherwise the range is added to that NFT, which the Sickle must own.
/// @param salt Mint only. The new id is `positions.saltToId(sickle, salt)`,
/// known before the transaction. A salt the Sickle already used reverts.
/// @param amount0Desired Maximum token0 to deposit; zero uses the Sickle's
/// whole balance (the NftZapLib convention).
/// @param amount0Min Minimum token0 actually spent, measured on the Sickle's
/// balance.
struct EkuboAddLiquidity {
    EkuboPosition position;
    bytes32 salt;
    uint256 amount0Desired;
    uint256 amount1Desired;
    uint256 amount0Min;
    uint256 amount1Min;
}

/// @param liquidity Liquidity to remove; `type(uint128).max` removes the
/// whole range. Fees owed to the range are always collected with it.
/// @param amount0Min Minimum token0 the Sickle actually receives (principal
/// plus fees, net of Positions' protocol fee).
struct EkuboRemoveLiquidity {
    EkuboPosition position;
    uint128 liquidity;
    uint256 amount0Min;
    uint256 amount1Min;
}

struct EkuboZapIn {
    SwapParams[] swaps;
    EkuboAddLiquidity addLiquidityParams;
}

struct EkuboZapOut {
    EkuboRemoveLiquidity removeLiquidityParams;
    SwapParams[] swaps;
}

struct EkuboIncrease {
    address[] tokensIn;
    uint256[] amountsIn;
    EkuboZapIn zap;
}

struct EkuboWithdraw {
    EkuboZapOut zap;
    /// @dev Fee tokens after swaps; without swaps the pool tokens are used.
    address[] tokensOut;
}

/// @notice Swap-fee collection. Without swaps the fee is charged on the
/// position's token0 and token1; with swaps, on `outputTokens`.
struct EkuboHarvest {
    SwapParams[] swaps;
    address[] outputTokens;
    address[] sweepTokens;
}

struct EkuboCompound {
    EkuboZapIn zap;
}

/// @notice Withdraw a range in full and re-deposit into another range of the
/// same pool and Positions contract.
struct EkuboRebalance {
    EkuboPosition position;
    EkuboHarvest harvest;
    EkuboWithdraw withdraw;
    EkuboIncrease increase;
}

/// @notice Withdraw a range in full and deposit into any pool.
struct EkuboMove {
    EkuboPosition position;
    EkuboHarvest harvest;
    EkuboWithdraw withdraw;
    EkuboIncrease deposit;
}

/// @notice The inclusive pool price window a keeper rebalance was built for,
/// as Ekubo's sqrt ratio in 64.128 fixed point. Both zero declares none.
struct EkuboPriceBounds {
    uint256 minSqrtRatioX128;
    uint256 maxSqrtRatioX128;
}
