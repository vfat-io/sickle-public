// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {
    EkuboPoolKey
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import {
    EkuboAddLiquidity,
    EkuboPosition,
    EkuboRemoveLiquidity
} from "contracts/structs/EkuboStructs.sol";

/// @title IEkuboConnector
/// @notice Ekubo v3 Positions operations. Mutators run under DELEGATECALL
/// from a Sickle (through EkuboZapLib or as a Sickle multicall target);
/// views are called normally.
interface IEkuboConnector {
    /// @notice Mint an NFT with a range, or add a range or liquidity to an
    /// NFT the Sickle owns.
    function addLiquidity(
        EkuboAddLiquidity memory params
    ) external;

    /// @notice Remove liquidity from one range, with its owed fees. Never
    /// burns the NFT.
    function removeLiquidity(
        EkuboRemoveLiquidity memory params
    ) external;

    /// @notice Collect one range's owed swap fees to the Sickle.
    function collectFees(
        EkuboPosition memory position
    ) external;

    /// @notice Core liquidity of the range, its principal at the current
    /// price, and the fees the owner would receive if collected now (net of
    /// Positions' protocol fee).
    function positionState(
        EkuboPosition memory position
    )
        external
        view
        returns (
            uint128 liquidity,
            uint128 principal0,
            uint128 principal1,
            uint128 fees0,
            uint128 fees1
        );

    /// @notice Core pool state: sqrt ratio as 64.128 fixed point, tick and
    /// active liquidity. All zero for an uninitialized pool.
    function poolState(
        EkuboPoolKey memory poolKey
    )
        external
        view
        returns (uint256 sqrtRatioX128, int32 tick, uint128 liquidity);
}
