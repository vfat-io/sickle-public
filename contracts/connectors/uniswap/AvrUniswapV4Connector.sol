// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {
    UniswapV4Connector,
    UniswapV4MintExtraData,
    UniswapV4RemoveExtraData,
    PERMIT_2,
    UNISWAP_ETH
} from "./UniswapV4Connector.sol";
import { AvrPoolIdentity } from "./AvrPoolIdentity.sol";
import {
    IAvrHookFactory,
    IAvrLens
} from "contracts/interfaces/external/uniswap/v4/IAvr.sol";
import {
    IAllowanceTransfer
} from "contracts/interfaces/external/IAllowanceTransfer.sol";
import {
    IPositionManager
} from "contracts/interfaces/external/uniswap/v4/IPositionManager.sol";
import {
    IStateView
} from "contracts/interfaces/external/uniswap/v4/IStateView.sol";
import {
    Actions
} from "contracts/interfaces/external/uniswap/v4/libraries/Actions.sol";
import {
    FixedPoint128
} from "contracts/interfaces/external/uniswap/v4/libraries/FixedPoint128.sol";
import {
    FullMath
} from "contracts/interfaces/external/uniswap/v4/libraries/FullMath.sol";
import {
    Position
} from "contracts/interfaces/external/uniswap/v4/libraries/Position.sol";
import {
    PositionInfo
} from "contracts/interfaces/external/uniswap/v4/libraries/PositionInfoLibrary.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";
import {
    PoolId
} from "contracts/interfaces/external/uniswap/v4/types/PoolId.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";
import {
    NftAddLiquidity,
    NftRemoveLiquidity
} from "contracts/structs/NftLiquidityStructs.sol";
import { NftPosition } from "contracts/structs/NftFarmStrategyStructs.sol";

/// @notice Standard V4 NFTs on the PositionManager that the ConnectorRegistry
/// maps here. Pools with an AVR factory hook pay AVR's collection levy before
/// changing principal. Hookless pools (`hooks == address(0)`) run the standard
/// UniswapV4Connector path: the canonical PoolManager is their only identity,
/// and no third-party code executes on them. Every other hook is rejected by
/// the AVR identity checks, so unknown hooks fail closed.
/// @dev Mutations execute by delegatecall from the Sickle that holds the NFT.
/// The route is chosen from the PositionManager's recorded pool key for
/// existing NFTs, never from caller-supplied hooks.
contract AvrUniswapV4Connector is UniswapV4Connector, AvrPoolIdentity {
    constructor(
        IPositionManager positionManager_,
        IStateView stateView_,
        IAvrHookFactory factory_,
        IAvrLens lens_,
        address implementation_
    )
        UniswapV4Connector(positionManager_, stateView_)
        AvrPoolIdentity(factory_, lens_, implementation_)
    {
        if (
            positionManager_.poolManager() != avrPoolManager
                || stateView_.poolManager() != avrPoolManager
        ) {
            revert InvalidAvrDeployment();
        }
    }

    function _addLiquidityInternal(
        NftAddLiquidity memory params
    ) internal override {
        _requireManager(address(params.nft));
        UniswapV4MintExtraData memory extra =
            abi.decode(params.extraData, (UniswapV4MintExtraData));
        PoolKey memory key = PoolKey(
            Currency.wrap(params.pool.token0),
            Currency.wrap(params.pool.token1),
            params.pool.fee,
            int24(extra.tickSpacing),
            extra.hooks
        );
        if (_isHookless(key)) {
            // An increase must target the same hookless pool the NFT is in,
            // so an AVR position cannot skip its levy by claiming no hook.
            if (params.tokenId != 0) _requirePositionPool(params.tokenId, key);
        } else {
            _requireCurrentPool(key);
            if (extra.hookData.length != 0) revert InvalidParameters();
            if (params.tokenId != 0) {
                PositionInfo info = _requirePositionPool(params.tokenId, key);
                _collectAvr(key, info, params.tokenId);
            }
        }
        super._addLiquidityInternal(params);
        // AVR pools never hold native currency0; hookless pools may.
        if (params.pool.token0 != UNISWAP_ETH) {
            IAllowanceTransfer(PERMIT_2)
                .approve(params.pool.token0, address(positionManager), 0, 0);
        }
        IAllowanceTransfer(PERMIT_2)
            .approve(params.pool.token1, address(positionManager), 0, 0);
    }

    function removeLiquidity(
        NftRemoveLiquidity memory params
    ) public override {
        _requireManager(address(params.nft));
        (PoolKey memory key, PositionInfo info) =
            positionManager.getPoolAndPositionInfo(params.tokenId);
        if (_isHookless(key)) {
            super.removeLiquidity(params);
            return;
        }
        _requireCurrentPool(key);
        UniswapV4RemoveExtraData memory extra =
            abi.decode(params.extraData, (UniswapV4RemoveExtraData));
        if (
            Currency.unwrap(extra.currency0) != Currency.unwrap(key.currency0)
                || Currency.unwrap(extra.currency1)
                    != Currency.unwrap(key.currency1)
                || extra.hookData.length != 0
        ) revert InvalidParameters();
        _collectAvr(key, info, params.tokenId);
        super.removeLiquidity(params);
    }

    function depositExistingNft(
        NftPosition calldata position,
        bytes calldata
    ) external view override {
        PoolKey memory key = _positionKey(position);
        if (_isHookless(key)) return;
        _requireCurrentPool(key);
    }

    /// @dev Raw NFT return remains reachable if AVR upgrades a hook.
    function withdrawNft(
        NftPosition calldata position,
        bytes calldata
    ) external view override {
        PoolKey memory key = _positionKey(position);
        if (_isHookless(key)) return;
        _requireFactoryPool(key);
    }

    function claim(
        NftPosition calldata position,
        address[] memory,
        uint128,
        uint128,
        bytes calldata
    ) external override {
        _requireNftFarm(position);
        (PoolKey memory key, PositionInfo info) =
            positionManager.getPoolAndPositionInfo(position.tokenId);
        if (_isHookless(key)) {
            // Standard zero-liquidity decrease, taking the position's
            // recorded currencies rather than caller-supplied ones.
            _collect(
                positionManager,
                position.tokenId,
                abi.encode(
                    UniswapV4RemoveExtraData(key.currency0, key.currency1, "")
                )
            );
            return;
        }
        _requireCurrentPool(key);
        _collectAvr(key, info, position.tokenId);
    }

    function fee(
        address,
        uint256 tokenId
    ) external view override returns (uint24) {
        (PoolKey memory key,) = positionManager.getPoolAndPositionInfo(tokenId);
        if (_isHookless(key)) {
            (,,, uint24 lpFee) = stateView.getSlot0(key.toId());
            return lpFee;
        }
        _requireCurrentPool(key);
        address hook = address(key.hooks);
        IAvrLens.Status memory status = avrLens.status(hook);
        (,, uint24 protocolFee,) = stateView.getSlot0(key.toId());
        if (status.v2Enabled || status.swapPaused || protocolFee != 0) {
            revert UnsupportedAvrFeePolicy();
        }
        // The hook overrides the swap fee per trade, leaving slot0's LP fee
        // at zero. Use the configured V1 base fee for the rebalance fee tier.
        return avrLens.feeConfig(hook).baseFee;
    }

    function earnedFees(
        address nft,
        address,
        uint256 tokenId
    ) external view override returns (uint256 fees0, uint256 fees1) {
        // Some V4 readers pass zero for the immutable manager.
        if (nft != address(0)) _requireManager(nft);
        (PoolKey memory key, PositionInfo info) =
            positionManager.getPoolAndPositionInfo(tokenId);
        if (_isHookless(key)) return _standardEarnedFees(key, info, tokenId);
        _requireCurrentPool(key);
        IAvrLens.FeePreview memory fees = _feePreview(key, info, tokenId);
        return (fees.lp0, fees.lp1);
    }

    function _collectAvr(
        PoolKey memory key,
        PositionInfo info,
        uint256 tokenId
    ) private {
        IAvrLens.FeePreview memory fees = _feePreview(key, info, tokenId);
        if (fees.gross0 == 0 && fees.gross1 == 0) return;

        // Zero increase reaches AVR's fee callback but applies
        // PositionManager's max-in check, which can accommodate the levy.
        // TAKE_PAIR accepts only
        // positive currency deltas and cannot spend the Sickle's tokens.
        bytes memory actions = abi.encodePacked(
            uint8(Actions.INCREASE_LIQUIDITY), uint8(Actions.TAKE_PAIR)
        );
        bytes[] memory params = new bytes[](2);
        params[0] =
            abi.encode(tokenId, uint256(0), fees.levy0, fees.levy1, bytes(""));
        params[1] = abi.encode(key.currency0, key.currency1, address(this));
        positionManager.modifyLiquidities(
            abi.encode(actions, params), block.timestamp
        );
    }

    function _feePreview(
        PoolKey memory key,
        PositionInfo info,
        uint256 tokenId
    ) private view returns (IAvrLens.FeePreview memory) {
        return avrLens.previewFees(
            address(key.hooks),
            address(positionManager),
            info.tickLower(),
            info.tickUpper(),
            bytes32(tokenId)
        );
    }

    /// @dev UniswapV4Connector.earnedFees for a hookless pool. The base
    /// function is external, so the arithmetic is repeated here.
    function _standardEarnedFees(
        PoolKey memory key,
        PositionInfo info,
        uint256 tokenId
    ) private view returns (uint256 fees0, uint256 fees1) {
        PoolId poolId = key.toId();
        (uint256 inside0X128, uint256 inside1X128) = stateView.getFeeGrowthInside(
            poolId, info.tickLower(), info.tickUpper()
        );
        (, uint256 last0X128, uint256 last1X128) = stateView.getPositionInfo(
            poolId, _positionStateKey(info, tokenId)
        );
        uint128 liquidity = positionManager.getPositionLiquidity(tokenId);
        unchecked {
            fees0 = FullMath.mulDiv(
                inside0X128 - last0X128, liquidity, FixedPoint128.Q128
            );
            fees1 = FullMath.mulDiv(
                inside1X128 - last1X128, liquidity, FixedPoint128.Q128
            );
        }
    }

    function _positionStateKey(
        PositionInfo info,
        uint256 tokenId
    ) private view returns (bytes32) {
        return Position.calculatePositionKey(
            address(positionManager),
            info.tickLower(),
            info.tickUpper(),
            bytes32(tokenId)
        );
    }

    function _requirePositionPool(
        uint256 tokenId,
        PoolKey memory key
    ) private view returns (PositionInfo info) {
        PoolKey memory actual;
        (actual, info) = positionManager.getPoolAndPositionInfo(tokenId);
        if (PoolId.unwrap(actual.toId()) != PoolId.unwrap(key.toId())) {
            revert InvalidAvrPool();
        }
    }

    function _positionKey(
        NftPosition calldata position
    ) private view returns (PoolKey memory key) {
        _requireNftFarm(position);
        (key,) = positionManager.getPoolAndPositionInfo(position.tokenId);
    }

    function _requireNftFarm(
        NftPosition calldata position
    ) private view {
        _requireManager(address(position.nft));
        if (
            position.farm.stakingContract != address(positionManager)
                || position.farm.poolIndex != 0
        ) {
            revert InvalidParameters();
        }
    }

    function _requireManager(
        address nft
    ) private view {
        if (nft != address(positionManager)) revert InvalidParameters();
    }

    function _isHookless(
        PoolKey memory key
    ) private pure returns (bool) {
        return address(key.hooks) == address(0);
    }
}
