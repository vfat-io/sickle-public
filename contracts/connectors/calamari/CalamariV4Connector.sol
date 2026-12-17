// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {
    UniswapV4Connector,
    UniswapV4MintExtraData,
    UniswapV4RemoveExtraData,
    PERMIT_2,
    UNISWAP_ETH
} from "contracts/connectors/uniswap/UniswapV4Connector.sol";
import {
    ICalamariHook
} from "contracts/interfaces/external/calamari/ICalamari.sol";
import {
    IAllowanceTransfer
} from "contracts/interfaces/external/IAllowanceTransfer.sol";
import {
    IPoolManager
} from "contracts/interfaces/external/uniswap/v4/IPoolManager.sol";
import {
    IPositionManager
} from "contracts/interfaces/external/uniswap/v4/IPositionManager.sol";
import {
    IStateView
} from "contracts/interfaces/external/uniswap/v4/IStateView.sol";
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

/// @notice Calamari (The Deep) V4 positions on Ink. Calamari runs its own
/// Uniswap V4 PoolManager and PositionManager. Its pools carry Calamari's
/// AegisHook, which only acts on swaps (dynamic fee and a hook fee in the
/// input currency), so liquidity changes follow the standard
/// UniswapV4Connector path. Hookless pools on the same PoolManager run no
/// third-party code and are served too.
/// @dev Pool identity: the PositionManager, StateView and hook are bound to
/// one PoolManager at construction, and every mutation requires the pool's
/// recorded hook to be the Calamari hook or none. Every other hook on the
/// same PoolManager (launchpad hooks and third-party code) fails closed.
/// Existing NFTs are routed by the PositionManager's recorded pool key, never
/// by caller-supplied keys. Mutations run by delegatecall from the
/// Sickle that holds the NFT, so `address(this)` is that Sickle.
contract CalamariV4Connector is UniswapV4Connector {
    error InvalidCalamariDeployment();
    error InvalidCalamariPool();

    uint24 internal constant DYNAMIC_FEE_FLAG = 0x800000;

    IPoolManager public immutable calamariPoolManager;
    address public immutable calamariHook;

    constructor(
        IPositionManager positionManager_,
        IStateView stateView_,
        address hook_
    ) UniswapV4Connector(positionManager_, stateView_) {
        if (
            address(positionManager_).code.length == 0
                || address(stateView_).code.length == 0
                || hook_.code.length == 0
        ) revert InvalidCalamariDeployment();
        IPoolManager poolManager_ = positionManager_.poolManager();
        if (
            address(poolManager_).code.length == 0
                || stateView_.poolManager() != poolManager_
                || ICalamariHook(hook_).poolManager() != poolManager_
        ) revert InvalidCalamariDeployment();
        calamariPoolManager = poolManager_;
        calamariHook = hook_;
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
        _requireCalamariPool(key);
        if (extra.hookData.length != 0) revert InvalidParameters();
        if (params.tokenId != 0) {
            (PoolKey memory recorded,) =
                positionManager.getPoolAndPositionInfo(params.tokenId);
            if (PoolId.unwrap(recorded.toId()) != PoolId.unwrap(key.toId())) {
                revert InvalidCalamariPool();
            }
        }
        super._addLiquidityInternal(params);
        // The base path lets Permit2 lapse at this block's timestamp; clear
        // the amounts so no PositionManager allowance outlives the call.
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
        PoolKey memory key = _recordedCalamariPool(params.tokenId);
        UniswapV4RemoveExtraData memory extra =
            abi.decode(params.extraData, (UniswapV4RemoveExtraData));
        if (
            Currency.unwrap(extra.currency0) != Currency.unwrap(key.currency0)
                || Currency.unwrap(extra.currency1)
                    != Currency.unwrap(key.currency1)
                || extra.hookData.length != 0
        ) revert InvalidParameters();
        super.removeLiquidity(params);
    }

    /// @dev Fee collection takes the position's recorded currencies rather
    /// than caller-supplied ones. `position.farm` is not checked: Merkl
    /// claims arrive through MerklConnector with the distributor as farm.
    function claim(
        NftPosition calldata position,
        address[] memory,
        uint128,
        uint128,
        bytes calldata
    ) external override {
        _requireManager(address(position.nft));
        PoolKey memory key = _recordedCalamariPool(position.tokenId);
        _collect(
            positionManager,
            position.tokenId,
            abi.encode(
                UniswapV4RemoveExtraData(key.currency0, key.currency1, "")
            )
        );
    }

    function depositExistingNft(
        NftPosition calldata position,
        bytes calldata
    ) external view override {
        _requireManager(address(position.nft));
        _recordedCalamariPool(position.tokenId);
    }

    /// @dev Returning the raw NFT stays reachable for any position the Sickle
    /// holds on this manager.
    function withdrawNft(
        NftPosition calldata position,
        bytes calldata
    ) external view override {
        _requireManager(address(position.nft));
    }

    /// @dev The hook overrides the swap fee per trade and leaves slot0's LP
    /// fee at zero. The DynamicFeeManager's base fee sets the rebalance tier.
    /// Hookless pools keep their static LP fee in slot0.
    function fee(
        address,
        uint256 tokenId
    ) external view override returns (uint24) {
        PoolKey memory key = _recordedCalamariPool(tokenId);
        if (address(key.hooks) == address(0)) {
            (,,, uint24 lpFee) = stateView.getSlot0(key.toId());
            return lpFee;
        }
        return ICalamariHook(calamariHook)
        .DYNAMIC_FEE_MANAGER()
        .feeQuote(key.toId())
        .baseFee;
    }

    function _recordedCalamariPool(
        uint256 tokenId
    ) internal view returns (PoolKey memory key) {
        (key,) = positionManager.getPoolAndPositionInfo(tokenId);
        _requireCalamariPool(key);
    }

    function _requireCalamariPool(
        PoolKey memory key
    ) internal view {
        address hook = address(key.hooks);
        if (hook == address(0)) return;
        if (hook != calamariHook || key.fee != DYNAMIC_FEE_FLAG) {
            revert InvalidCalamariPool();
        }
    }

    function _requireManager(
        address nft
    ) internal view {
        if (nft != address(positionManager)) revert InvalidParameters();
    }
}
