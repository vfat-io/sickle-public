// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {
    EkuboPoolKey,
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboPosition,
    EkuboPositionRegistry
} from "contracts/connectors/ekubo/EkuboPositionRegistry.sol";
import { INftFarmConnector } from "contracts/interfaces/INftFarmConnector.sol";
import {
    INftLiquidityConnector,
    NftPoolInfo,
    NftPoolKey,
    NftPositionInfo
} from "contracts/interfaces/INftLiquidityConnector.sol";
import {
    NftAddLiquidity,
    NftRemoveLiquidity
} from "contracts/structs/NftLiquidityStructs.sol";
import { NftPosition } from "contracts/structs/NftFarmStrategyStructs.sol";

/// @notice `NftAddLiquidity.extraData` for a mint (`tokenId == 0`). The pool
/// key is (pool.token0, pool.token1, config) and must hash to `poolId`.
/// Increases ignore extraData: they reuse the recorded key and range.
struct EkuboAddLiquidityExtraData {
    bytes32 poolId;
    bytes32 config;
}

/// @title EkuboV3Connector
/// @notice NFT liquidity and farm connector for Ekubo v3 concentrated
/// liquidity positions (Core 0x00000000000014aA86C5d3c41765bb24e11bd701,
/// Positions 0x02D9876A21AF7545f8632C3af76eC90b5ad4b66D).
///
/// Tick units. Ekubo ticks are int32 powers of 1.000001 (±88,722,835), wider
/// than the int24 tick fields in the Sickle structs, settings and
/// automation. At this boundary every tick is expressed in TICK-SPACING
/// UNITS: ekuboTick = sickleTick * tickSpacing. `poolInfo` reports
/// tickSpacing = 1 and tick = floor(ekuboTick / tickSpacing); position ticks
/// are divided by the spacing and NftAddLiquidity ticks multiplied by it.
/// Range membership and spacing arithmetic, the only tick operations
/// ShiftMath and NftSettingsRegistry perform, are preserved exactly.
/// Uniswap tick-to-price math does not apply to these ticks: do not wire
/// Ekubo positions into consumers of it (NftLiquidityAmountsResolver /
/// NftFarmVault).
///
/// Position metadata. Ekubo NFTs store neither pool nor range, so mints
/// record them in EkuboPositionRegistry and every later action reads them
/// from there, never from caller-supplied data. `totalSupply` is the
/// registry's mint counter and `getTokenId` the caller's last recorded mint.
///
/// Farm role. Positions is its own staking contract: `depositExistingNft`
/// and `withdrawNft` are no-ops and `claim` collects swap fees.
///
/// Execution context. Mutators run under DELEGATECALL from a Sickle:
/// address(this) is the Sickle, which pays, owns the NFT and receives every
/// withdrawal. Only immutables are read; the registry is called normally.
contract EkuboV3Connector is INftLiquidityConnector, INftFarmConnector {
    error InvalidNftManager(address nft);
    error InvalidDesiredAmount();
    error InvalidParameters();
    error InvalidTokenOwner();
    error PoolIdMismatch(bytes32 expected, bytes32 actual);
    error PoolNotInitialized(bytes32 poolId);
    error PoolTokensMismatch(
        address token0, address token1, address expected0, address expected1
    );
    error PositionRangeMismatch(
        int32 tickLower,
        int32 tickUpper,
        int32 recordedLower,
        int32 recordedUpper
    );
    error LiquidityExceedsPosition(uint128 requested, uint128 current);
    error AmountBelowMinimum(uint256 index, uint256 amount, uint256 minimum);

    EkuboPositionRegistry public immutable registry;
    IEkuboPositions public immutable positions;
    address public immutable core;

    constructor(
        EkuboPositionRegistry registry_
    ) {
        registry = registry_;
        positions = registry_.positions();
        core = registry_.core();
    }

    /* INftLiquidityConnector mutators (delegatecalled by a Sickle) */

    function addLiquidity(
        NftAddLiquidity memory params
    ) external override {
        _requirePositions(address(params.nft));
        if (
            params.amount0Desired > type(uint128).max
                || params.amount1Desired > type(uint128).max
        ) {
            revert InvalidDesiredAmount();
        }

        EkuboPoolKey memory key;
        int32 tickLower;
        int32 tickUpper;
        if (params.tokenId == 0) {
            (key, tickLower, tickUpper) = _mintTarget(params);
        } else {
            (key, tickLower, tickUpper) = _increaseTarget(params);
        }

        bool native = key.token0 == address(0);
        uint256 before0 = _balance(key.token0);
        uint256 before1 = _balance(key.token1);

        bytes[] memory calls = new bytes[](native ? 2 : 1);
        bytes32 salt;
        if (params.tokenId == 0) {
            salt = registry.nextSalt();
            calls[0] = abi.encodeCall(
                IEkuboPositions.mintAndDepositWithSalt,
                (
                    salt,
                    key,
                    tickLower,
                    tickUpper,
                    uint128(params.amount0Desired),
                    uint128(params.amount1Desired),
                    0
                )
            );
        } else {
            calls[0] = abi.encodeCall(
                IEkuboPositions.deposit,
                (
                    params.tokenId,
                    key,
                    tickLower,
                    tickUpper,
                    uint128(params.amount0Desired),
                    uint128(params.amount1Desired),
                    0
                )
            );
        }
        if (native) {
            // Positions pays native token0 from its own balance and returns
            // what the deposit left unused in the same call.
            calls[1] = abi.encodeCall(IEkuboPositions.refundNativeToken, ());
        }
        positions.multicall{ value: native ? params.amount0Desired : 0 }(calls);

        _requireMinimum(0, _spent(key.token0, before0), params.amount0Min);
        _requireMinimum(1, _spent(key.token1, before1), params.amount1Min);

        if (params.tokenId == 0) {
            registry.record(
                positions.saltToId(address(this), salt),
                key,
                tickLower,
                tickUpper
            );
        }
    }

    /// @dev Ekubo's withdraw takes no minimum amounts, so they are enforced
    /// here on the balances the Sickle actually received. Fees are always
    /// collected with the liquidity (withFees), as a Uniswap v4 decrease
    /// does; the minimums apply to the total. Removing all liquidity burns
    /// the NFT.
    function removeLiquidity(
        NftRemoveLiquidity memory params
    ) external override {
        _requirePositions(address(params.nft));
        EkuboPosition memory p = registry.getPosition(params.tokenId);
        (uint128 current,,,,) = positions.getPositionFeesAndLiquidity(
            params.tokenId, p.poolKey, p.tickLower, p.tickUpper
        );
        uint128 liquidity =
            params.liquidity == type(uint128).max ? current : params.liquidity;
        if (liquidity == 0) {
            revert InvalidParameters();
        }
        if (liquidity > current) {
            revert LiquidityExceedsPosition(liquidity, current);
        }

        uint256 before0 = _balance(p.poolKey.token0);
        uint256 before1 = _balance(p.poolKey.token1);

        bool burn = liquidity == current;
        bytes[] memory calls = new bytes[](burn ? 2 : 1);
        calls[0] = abi.encodeCall(
            IEkuboPositions.withdraw,
            (
                params.tokenId,
                p.poolKey,
                p.tickLower,
                p.tickUpper,
                liquidity,
                address(this),
                true
            )
        );
        if (burn) {
            calls[1] = abi.encodeCall(IEkuboPositions.burn, (params.tokenId));
        }
        positions.multicall(calls);

        _requireMinimum(
            0, _received(p.poolKey.token0, before0), params.amount0Min
        );
        _requireMinimum(
            1, _received(p.poolKey.token1, before1), params.amount1Min
        );
    }

    /* INftFarmConnector (delegatecalled by a Sickle) */

    function depositExistingNft(
        NftPosition calldata, // position
        bytes calldata // extraData
    ) external override { }

    function withdrawNft(
        NftPosition calldata, // position
        bytes calldata // extraData
    ) external override { }

    /// @dev Collects the position's swap fees to the Sickle. Positions keeps
    /// SWAP_PROTOCOL_FEE_X64 of them.
    function claim(
        NftPosition calldata position,
        address[] memory, // rewardTokens
        uint128, // amount0Max
        uint128, // amount1Max
        bytes calldata // extraData
    ) external override {
        _requirePositions(address(position.nft));
        EkuboPosition memory p = registry.getPosition(position.tokenId);
        positions.collectFees(
            position.tokenId, p.poolKey, p.tickLower, p.tickUpper, address(this)
        );
    }

    function isStaked(
        address, // user
        NftPosition calldata // position
    ) external pure override returns (bool) {
        return false;
    }

    /// @dev Ekubo pays no incentive tokens through Positions.
    function earned(
        address, // user
        NftPosition calldata, // position
        address[] memory rewardTokens
    ) external pure override returns (uint256[] memory) {
        return new uint256[](rewardTokens.length);
    }

    /* Views */

    function fee(
        address, // pool
        uint256 tokenId
    ) external view override returns (uint24) {
        return EkuboLib.feeToUniswapUnits(
            registry.getPosition(tokenId).poolKey.config
        );
    }

    /// @dev `pool` is unused: Core is the only Ekubo pool contract.
    function poolInfo(
        address, // pool
        bytes32 poolId
    ) external view override returns (NftPoolInfo memory info) {
        EkuboPoolKey memory key = registry.getPoolKey(poolId);
        uint32 spacing = EkuboLib.supportedTickSpacing(key.config);
        (uint96 sqrtRatio, int32 tick, uint128 liquidity) =
            EkuboLib.poolState(core, poolId);
        (uint256 fees0, uint256 fees1) = EkuboLib.feesPerLiquidity(core, poolId);
        info = NftPoolInfo({
            token0: key.token0,
            token1: key.token1,
            fee: EkuboLib.feeToUniswapUnits(key.config),
            tickSpacing: 1,
            sqrtPriceX96: EkuboLib.sqrtRatioToX96(sqrtRatio),
            tick: EkuboLib.toSickleTick(tick, spacing),
            liquidity: liquidity,
            feeGrowthGlobal0X128: fees0,
            feeGrowthGlobal1X128: fees1
        });
    }

    function positionLiquidity(
        address, // nftManager
        uint256 tokenId
    )
        public
        view
        override
        returns (int24 tickLower, int24 tickUpper, uint128 liquidity)
    {
        EkuboPosition memory p = registry.getPosition(tokenId);
        uint32 spacing = EkuboLib.supportedTickSpacing(p.poolKey.config);
        (liquidity,,,,) = positions.getPositionFeesAndLiquidity(
            tokenId, p.poolKey, p.tickLower, p.tickUpper
        );
        tickLower = EkuboLib.toSickleTick(p.tickLower, spacing);
        tickUpper = EkuboLib.toSickleTick(p.tickUpper, spacing);
    }

    function positionInfo(
        address nftManager,
        uint256 tokenId
    ) external view override returns (NftPositionInfo memory) {
        (int24 tickLower, int24 tickUpper, uint128 liquidity) =
            positionLiquidity(nftManager, tokenId);
        return NftPositionInfo({
            liquidity: liquidity, tickLower: tickLower, tickUpper: tickUpper
        });
    }

    function positionPoolKey(
        address, // poolFactory
        address, // nftManager
        uint256 tokenId
    ) external view override returns (NftPoolKey memory) {
        return NftPoolKey({
            poolAddress: core,
            poolId: EkuboLib.poolId(registry.getPosition(tokenId).poolKey)
        });
    }

    /// @dev Swap fees owed to the position, net of the share Positions keeps
    /// at collection. Excludes fees an extension holds pending and has not
    /// yet donated to the pool: SignedExclusiveSwap donates a timestamp's
    /// fees on the pool's first touch at a later timestamp.
    function earnedFees(
        address, // nftManager
        address, // pool
        uint256 tokenId
    ) external view override returns (uint256 fees0, uint256 fees1) {
        EkuboPosition memory p = registry.getPosition(tokenId);
        (,,, uint128 owed0, uint128 owed1) = positions.getPositionFeesAndLiquidity(
            tokenId, p.poolKey, p.tickLower, p.tickUpper
        );
        uint64 protocolFee = positions.SWAP_PROTOCOL_FEE_X64();
        fees0 = owed0 - EkuboLib.computeFee(owed0, protocolFee);
        fees1 = owed1 - EkuboLib.computeFee(owed1, protocolFee);
    }

    function getTokenId(
        address, // nftManager
        address owner
    ) external view override returns (uint256 tokenId) {
        tokenId = registry.lastTokenId(owner);
        if (tokenId == 0 || positions.ownerOf(tokenId) != owner) {
            revert InvalidTokenOwner();
        }
    }

    /// @dev The registry's mint counter: it rises by one per connector mint
    /// and never falls, like Uniswap v4's nextTokenId() - 1, so deposit's
    /// supply-increase and increase/decrease/compound's supply-unchanged
    /// checks keep their meaning.
    function totalSupply(
        address // nftManager
    ) external view override returns (uint256) {
        return registry.mintCount();
    }

    /* Internal */

    function _mintTarget(
        NftAddLiquidity memory params
    )
        private
        view
        returns (EkuboPoolKey memory key, int32 tickLower, int32 tickUpper)
    {
        EkuboAddLiquidityExtraData memory
            extra = abi.decode(params.extraData, (EkuboAddLiquidityExtraData));
        key = EkuboPoolKey({
            token0: params.pool.token0,
            token1: params.pool.token1,
            config: extra.config
        });
        bytes32 id = EkuboLib.poolId(key);
        if (id != extra.poolId) {
            revert PoolIdMismatch(extra.poolId, id);
        }
        uint32 spacing = EkuboLib.supportedTickSpacing(key.config);
        if (!EkuboLib.isInitialized(core, id)) {
            revert PoolNotInitialized(id);
        }
        tickLower = EkuboLib.toEkuboTick(params.tickLower, spacing);
        tickUpper = EkuboLib.toEkuboTick(params.tickUpper, spacing);
    }

    function _increaseTarget(
        NftAddLiquidity memory params
    )
        private
        view
        returns (EkuboPoolKey memory key, int32 tickLower, int32 tickUpper)
    {
        EkuboPosition memory p = registry.getPosition(params.tokenId);
        key = p.poolKey;
        if (
            params.pool.token0 != key.token0 || params.pool.token1 != key.token1
        ) {
            revert PoolTokensMismatch(
                params.pool.token0, params.pool.token1, key.token0, key.token1
            );
        }
        uint32 spacing = EkuboLib.supportedTickSpacing(key.config);
        tickLower = EkuboLib.toEkuboTick(params.tickLower, spacing);
        tickUpper = EkuboLib.toEkuboTick(params.tickUpper, spacing);
        if (tickLower != p.tickLower || tickUpper != p.tickUpper) {
            revert PositionRangeMismatch(
                tickLower, tickUpper, p.tickLower, p.tickUpper
            );
        }
    }

    function _requirePositions(
        address nft
    ) private view {
        if (nft != address(positions)) {
            revert InvalidNftManager(nft);
        }
    }

    function _balance(
        address token
    ) private view returns (uint256) {
        return token == address(0)
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
    }

    function _spent(
        address token,
        uint256 before
    ) private view returns (uint256) {
        uint256 current = _balance(token);
        return before > current ? before - current : 0;
    }

    function _received(
        address token,
        uint256 before
    ) private view returns (uint256) {
        uint256 current = _balance(token);
        return current > before ? current - before : 0;
    }

    function _requireMinimum(
        uint256 index,
        uint256 amount,
        uint256 minimum
    ) private pure {
        if (amount < minimum) {
            revert AmountBelowMinimum(index, amount, minimum);
        }
    }
}
