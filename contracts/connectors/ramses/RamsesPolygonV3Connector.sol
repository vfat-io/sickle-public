// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {
    UniswapV3Connector
} from "contracts/connectors/uniswap/UniswapV3Connector.sol";
import {
    ShadowAddLiquidityExtraData
} from "contracts/connectors/shadow/ShadowV3Connector.sol";
import {
    IEtherexClPool
} from "contracts/connectors/ramses/RamsesRobinhoodV3Connector.sol";
import {
    ICLPoolFactory
} from "contracts/interfaces/external/aerodrome/ICLPoolFactory.sol";
import {
    IShadowNonfungiblePositionManager
} from "contracts/interfaces/external/shadow/IShadowNonfungiblePositionManager.sol";
import {
    IUniswapV3Pool
} from "contracts/interfaces/external/uniswap/IUniswapV3Pool.sol";
import {
    NftAddLiquidity,
    NftPoolKey
} from "contracts/interfaces/INftLiquidityConnector.sol";
import { NftPoolInfo } from "contracts/structs/NftLiquidityStructs.sol";

/// @notice Ramses V3 (CL) NFTs on a deployment without a voter. Polygon's
/// AccessHub has `voter() == address(0)`, so no pool has a gauge and positions
/// stay unstaked in the Sickle, earning swap fees only. The inherited claim
/// collects fees, `earned` reports zero rewards and `isStaked` is false.
/// @dev The NonfungiblePositionManager keys positions by tick spacing, as on
/// Robinhood, and pool slot0 reports `feeProtocol` as uint24 (Polygon pools
/// return 50000), which UniswapV3Connector's uint8 decode rejects. Pool
/// identity comes from the factory: `positionPoolKey` derives the pool with
/// `getPool(token0, token1, tickSpacing)`.
contract RamsesPolygonV3Connector is UniswapV3Connector {
    function positionLiquidity(
        address nftManager,
        uint256 tokenId
    )
        public
        view
        override
        returns (int24 tickLower, int24 tickUpper, uint128 liquidity)
    {
        (,,, tickLower, tickUpper, liquidity,,,,) = IShadowNonfungiblePositionManager(
                nftManager
            ).positions(tokenId);
    }

    function positionPoolKey(
        address poolFactory,
        address nftManager,
        uint256 tokenId
    ) external view override returns (NftPoolKey memory) {
        (address token0, address token1, int24 tickSpacing,,,,,,,) =
            IShadowNonfungiblePositionManager(nftManager).positions(tokenId);
        return NftPoolKey({
            poolAddress: ICLPoolFactory(poolFactory)
                .getPool(token0, token1, tickSpacing),
            poolId: bytes32(0) // Uniswap V4 only
        });
    }

    function poolInfo(
        address pool,
        bytes32 // poolId
    ) external view override returns (NftPoolInfo memory) {
        (uint160 sqrtPriceX96, int24 tick,,,,,) = IEtherexClPool(pool).slot0();
        return NftPoolInfo({
            token0: IUniswapV3Pool(pool).token0(),
            token1: IUniswapV3Pool(pool).token1(),
            fee: IUniswapV3Pool(pool).fee(),
            tickSpacing: uint24(IUniswapV3Pool(pool).tickSpacing()),
            sqrtPriceX96: sqrtPriceX96,
            tick: tick,
            liquidity: IUniswapV3Pool(pool).liquidity(),
            feeGrowthGlobal0X128: IUniswapV3Pool(pool).feeGrowthGlobal0X128(),
            feeGrowthGlobal1X128: IUniswapV3Pool(pool).feeGrowthGlobal1X128()
        });
    }

    function _mint(
        NftAddLiquidity memory addLiquidityParams
    ) internal override {
        ShadowAddLiquidityExtraData memory extra = abi.decode(
            addLiquidityParams.extraData, (ShadowAddLiquidityExtraData)
        );
        IShadowNonfungiblePositionManager(address(addLiquidityParams.nft))
            .mint(
                IShadowNonfungiblePositionManager.MintParams({
                token0: addLiquidityParams.pool.token0,
                token1: addLiquidityParams.pool.token1,
                tickSpacing: extra.tickSpacing,
                tickLower: addLiquidityParams.tickLower,
                tickUpper: addLiquidityParams.tickUpper,
                amount0Desired: addLiquidityParams.amount0Desired,
                amount1Desired: addLiquidityParams.amount1Desired,
                amount0Min: addLiquidityParams.amount0Min,
                amount1Min: addLiquidityParams.amount1Min,
                recipient: address(this),
                deadline: block.timestamp
            })
            );
    }

    function _get_current_tick(
        address pool
    ) internal view override returns (int24 tickCurrent) {
        (, tickCurrent,,,,,) = IEtherexClPool(pool).slot0();
    }

    function _get_fee_params(
        address positionManager,
        uint256 tokenId
    ) internal view override returns (FeeParams memory) {
        (
            ,,,
            int24 tickLower,
            int24 tickUpper,
            uint128 liquidity,
            uint256 positionFeeGrowthInside0LastX128,
            uint256 positionFeeGrowthInside1LastX128,
            uint256 tokensOwed0,
            uint256 tokensOwed1
        ) = IShadowNonfungiblePositionManager(positionManager)
            .positions(tokenId);
        return FeeParams({
            tickLower: tickLower,
            tickUpper: tickUpper,
            liquidity: liquidity,
            positionFeeGrowthInside0LastX128: positionFeeGrowthInside0LastX128,
            positionFeeGrowthInside1LastX128: positionFeeGrowthInside1LastX128,
            tokensOwed0: tokensOwed0,
            tokensOwed1: tokensOwed1
        });
    }
}
