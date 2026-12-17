// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    EkuboPoolKey,
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import { EkuboPosition } from "contracts/structs/EkuboStructs.sol";

/// @notice Ekubo v3 pool-config and position helpers for the Ekubo strategy
/// family. Each helper restates one definition from EkuboProtocol/
/// evm-contracts at acf5e95 (the file cited is the authority). EkuboLib is
/// imported unchanged: the superseded EkuboV3Connector, whose verification
/// needs its exact source, imports it too.
library EkuboPositionLib {
    /// @dev `math/constants.sol` MIN_TICK / MAX_TICK.
    int32 internal constant MIN_TICK = -88_722_835;
    int32 internal constant MAX_TICK = 88_722_835;

    /// @dev `types/poolConfig.sol` isStableswap: bit 31 clear. Full-range
    /// pools are the stableswap case with amplification 0 and center 0.
    function isStableswap(
        bytes32 config
    ) internal pure returns (bool) {
        return uint256(config) & 0x80000000 == 0;
    }

    /// @dev `types/poolConfig.sol` concentratedTickSpacing: bits 0-30.
    function tickSpacing(
        bytes32 config
    ) internal pure returns (int32) {
        return int32(uint32(uint256(config) & 0x7fffffff));
    }

    /// @dev `types/poolConfig.sol` stableswapActiveLiquidityTickRange. Core
    /// (`types/positionId.sol` validate) accepts only this range on a
    /// stableswap pool.
    function stableswapRange(
        bytes32 config
    ) internal pure returns (int32 lower, int32 upper) {
        uint256 raw = uint256(config);
        uint256 amplification = (raw >> 24) & 0x7f;
        int256 center = int256(int24(uint24(raw & 0xffffff))) * 16;
        int256 width = int256(uint256(uint32(MAX_TICK)) >> amplification);
        int256 low = center - width;
        int256 high = center + width;
        lower = low < MIN_TICK ? MIN_TICK : int32(low);
        upper = high > MAX_TICK ? MAX_TICK : int32(high);
    }

    /// @dev Pool fee in millionths, the unit NftFarmStrategy's rebalance fee
    /// tiers compare against. Rounds down.
    function feePpm(
        bytes32 config
    ) internal pure returns (uint256) {
        return (uint256(EkuboLib.fee(config)) * 1e6) >> 64;
    }

    /// @dev Floor toward negative infinity onto the spacing grid.
    function floorToSpacing(
        int32 tick,
        int32 spacing
    ) internal pure returns (int256) {
        int256 t = int256(tick);
        int256 s = int256(spacing);
        int256 q = t / s;
        if (t < 0 && t % s != 0) --q;
        return q * s;
    }

    function samePoolKey(
        EkuboPoolKey memory a,
        EkuboPoolKey memory b
    ) internal pure returns (bool) {
        return
            a.token0 == b.token0 && a.token1 == b.token1 && a.config == b.config;
    }

    /// @dev Same NFT, pool and range.
    function samePosition(
        EkuboPosition memory a,
        EkuboPosition memory b
    ) internal pure returns (bool) {
        return a.positions == b.positions && a.tokenId == b.tokenId
            && samePoolKey(a.poolKey, b.poolKey) && a.tickLower == b.tickLower
            && a.tickUpper == b.tickUpper;
    }

    /// @dev Core's liquidity for the range and the swap fees owed to it,
    /// before Positions' protocol fee (`base/BasePositions.sol`
    /// getPositionFeesAndLiquidity). A wrong pool key or range reads zero.
    function liquidityAndFees(
        EkuboPosition memory p
    )
        internal
        view
        returns (uint128 rangeLiquidity, uint128 fees0, uint128 fees1)
    {
        (rangeLiquidity,,, fees0, fees1) =
            p.positions
                .getPositionFeesAndLiquidity(
                    p.tokenId, p.poolKey, p.tickLower, p.tickUpper
                );
    }

    function liquidity(
        EkuboPosition memory p
    ) internal view returns (uint128 value) {
        (value,,) = liquidityAndFees(p);
    }

    /// @dev Fees the owner receives when Positions collects `owed`: Positions
    /// keeps `computeFee(owed, SWAP_PROTOCOL_FEE_X64)` (`Positions.sol`
    /// _computeSwapProtocolFees).
    function netOfProtocolFee(
        uint128 owed,
        uint64 protocolFeeX64
    ) internal pure returns (uint128) {
        return owed - EkuboLib.computeFee(owed, protocolFeeX64);
    }
}
