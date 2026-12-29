// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import {
    IUniswapV3Pool
} from "contracts/interfaces/external/uniswap/IUniswapV3Pool.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    INftSettingsRegistry
} from "contracts/interfaces/INftSettingsRegistry.sol";
import {
    NftFarmStrategy,
    NftFarmStrategyFees
} from "contracts/strategies/NftFarmStrategy.sol";
import { Sickle } from "contracts/Sickle.sol";
import { Erc6909ShiftMath } from "contracts/libraries/Erc6909ShiftMath.sol";
import {
    NftRebalance,
    RebalancePriceBounds
} from "contracts/structs/NftFarmStrategyStructs.sol";

/// @notice NftFarmStrategy deployment lane for owner-accounted ERC-6909 LP
/// positions. Its ABI and settings model intentionally match NftFarmStrategy;
/// the isolated deployment is bound to Erc6909ShiftMath rather than mutating
/// an existing NftFarmStrategy's ShiftMath immutable.
contract Erc6909FarmStrategy is NftFarmStrategy {
    /// @dev The rebalance minted a range other than the one checked, which
    /// means it moved to a different pool. That is what `move` is for.
    error RebalanceTargetMismatch();

    INftSettingsRegistry private immutable rangeSettingsRegistry;
    Erc6909ShiftMath private immutable rangeMath;

    constructor(
        SickleFactory factory,
        ConnectorRegistry connectorRegistry,
        INftSettingsRegistry nftSettingsRegistry,
        NftFarmStrategy.Libraries memory libraries
    )
        NftFarmStrategy(
            factory, connectorRegistry, nftSettingsRegistry, libraries
        )
    {
        rangeSettingsRegistry = nftSettingsRegistry;
        rangeMath = Erc6909ShiftMath(address(libraries.shiftMath));
    }

    /// @dev Same steps as the parent. The check results stay encoded because
    /// decoding NftSettings here would not fit under EIP-170.
    function _rebalanceFor(
        Sickle sickle,
        NftRebalance calldata params,
        address[] calldata sweepTokens,
        RebalancePriceBounds memory bounds
    ) internal override {
        bytes memory checks = rangeMath.beforeRebalanceFor(
            rangeSettingsRegistry, sickle, params, bounds, connectorRegistry
        );
        uint256 newTokenId = _rebalance(
            sickle, params, sweepTokens, NftFarmStrategyFees.HarvestFor
        );
        rangeMath.afterRebalanceFor(checks, newTokenId);
    }

    /// @dev Every rebalance, manual or automated, runs through here.
    function _rebalance(
        Sickle sickle,
        NftRebalance calldata params,
        address[] calldata sweepTokens,
        bytes4 harvestFee
    ) internal override returns (uint256 newTokenId) {
        uint256 targetId =
            rangeMath.checkRebalanceTarget(sickle, params, connectorRegistry);
        newTokenId = super._rebalance(sickle, params, sweepTokens, harvestFee);
        if (newTokenId != targetId) revert RebalanceTargetMismatch();
    }

    /// @dev An ERC-6909 range id is only meaningful to the ledger that issued
    /// it (for Fables, the hook), so the fee is read from `nft`. `pool` stays
    /// the V4 PoolManager that NftSettings.pool stores and Erc6909ShiftMath
    /// binds rebalanceFor to, and is not a ledger.
    function _getRebalanceFee(
        INonfungiblePositionManager nft,
        IUniswapV3Pool, // pool
        uint256 tokenId
    ) internal view override returns (bytes4) {
        return
            super._getRebalanceFee(nft, IUniswapV3Pool(address(nft)), tokenId);
    }

    function _usesERC6909() internal pure override returns (bool) {
        return true;
    }
}
