// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    EkuboPoolKey
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";

/// @notice Ekubo v3 encodings shared by EkuboPositionRegistry and
/// EkuboV3Connector. Each helper restates one definition from
/// EkuboProtocol/evm-contracts (pinned at acf5e95, the source verified for
/// the deployed Core and Positions); the file cited is the authority.
library EkuboLib {
    /// @dev `math/constants.sol` MIN_TICK / MAX_TICK. Ticks are powers of
    /// 1.000001, unlike Uniswap's 1.0001.
    int256 internal constant MIN_TICK = -88_722_835;
    int256 internal constant MAX_TICK = 88_722_835;

    /// @dev The smallest concentrated tick spacing whose scaled ticks fit the
    /// Sickle structs' int24 fields: MAX_TICK / 11 = 8_065_712 <= 2^23 - 1,
    /// while MAX_TICK / 10 = 8_872_283 does not fit.
    uint32 internal constant MIN_SUPPORTED_TICK_SPACING = 11;

    /// @dev `IExposedStorage.sload()`: Core reads raw 32-byte slots appended
    /// to the selector and returns them unencoded (`base/ExposedStorage.sol`).
    bytes4 internal constant SLOAD_SELECTOR = 0x380eb4e0;

    /// @dev `libraries/CoreStorageLayout.sol` FPL_OFFSET: the pool's global
    /// fees per liquidity live at poolId + FPL_OFFSET and the next slot.
    uint256 internal constant FPL_OFFSET =
        0xb09b03866d96933565a9435bfb511c8ac5b2be454285ca331201452704799f72;

    /// @dev `types/sqrtRatio.sol` BIT_MASK: the two exponent bits of the
    /// 96-bit float.
    uint256 internal constant SQRT_RATIO_BIT_MASK = 0xc00000000000000000000000;

    error CoreReadFailed();
    error StableswapPoolNotSupported(bytes32 config);
    error TickSpacingNotSupported(uint32 tickSpacing);
    error TickOutOfRange(int256 tick);
    error SqrtPriceX96Overflow(uint256 sqrtRatioFixed);

    /// @dev `types/poolKey.sol` toPoolId: keccak256 of the 96-byte key.
    function poolId(
        EkuboPoolKey memory key
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(key.token0, key.token1, key.config));
    }

    /// @dev `types/poolConfig.sol` fee(): bits 32-95, a fraction of 2^64.
    function fee(
        bytes32 config
    ) internal pure returns (uint64) {
        return uint64(uint256(config) >> 32);
    }

    /// @dev Converts the 2^64-based pool fee to the Uniswap uint24 convention
    /// (1e6 = 100%) that `INftLiquidityConnector.fee` reports. Rounds down.
    function feeToUniswapUnits(
        bytes32 config
    ) internal pure returns (uint24) {
        return uint24((uint256(fee(config)) * 1e6) >> 64);
    }

    /// @dev `types/poolConfig.sol`: bit 31 set marks a concentrated pool and
    /// bits 0-30 hold its tick spacing. Rejects stableswap/full-range configs
    /// and spacings whose scaled ticks would overflow int24.
    function supportedTickSpacing(
        bytes32 config
    ) internal pure returns (uint32 spacing) {
        if (uint256(config) & 0x80000000 == 0) {
            revert StableswapPoolNotSupported(config);
        }
        spacing = uint32(uint256(config) & 0x7fffffff);
        if (spacing < MIN_SUPPORTED_TICK_SPACING) {
            revert TickSpacingNotSupported(spacing);
        }
    }

    /// @dev A Sickle tick is an Ekubo tick in tick-spacing units:
    /// ekuboTick = sickleTick * spacing. Ekubo validates alignment itself;
    /// this checks the protocol bounds so int32 cannot wrap.
    function toEkuboTick(
        int24 sickleTick,
        uint32 spacing
    ) internal pure returns (int32) {
        int256 tick = int256(sickleTick) * int256(uint256(spacing));
        if (tick < MIN_TICK || tick > MAX_TICK) {
            revert TickOutOfRange(tick);
        }
        return int32(tick);
    }

    /// @dev floor(ekuboTick / spacing). For a position bound (always a
    /// multiple of the spacing) this is exact. For the pool tick it keeps
    /// range membership: with aligned bounds a * s <= t < b * s holds exactly
    /// when a <= floor(t / s) < b. Fits int24 for every supported spacing.
    function toSickleTick(
        int32 ekuboTick,
        uint32 spacing
    ) internal pure returns (int24) {
        int256 s = int256(uint256(spacing));
        int256 q = int256(ekuboTick) / s;
        if (ekuboTick < 0 && int256(ekuboTick) % s != 0) {
            q -= 1;
        }
        return int24(q);
    }

    /// @dev `types/sqrtRatio.sol` toFixed: the 96-bit float as a 64.128
    /// fixed point number, i.e. sqrt(token1 / token0) * 2^128.
    function sqrtRatioToFixed(
        uint96 sqrtRatio
    ) internal pure returns (uint256) {
        uint256 raw = uint256(sqrtRatio);
        uint256 shift = 2 + ((raw & SQRT_RATIO_BIT_MASK) >> 89);
        return (raw & ~SQRT_RATIO_BIT_MASK) << shift;
    }

    /// @dev Uniswap's sqrtPriceX96 is the 64.128 value shifted down by 32.
    /// Near Ekubo's MAX_SQRT_RATIO it needs more than 160 bits; revert rather
    /// than truncate a price bound into a wrong one.
    function sqrtRatioToX96(
        uint96 sqrtRatio
    ) internal pure returns (uint160) {
        uint256 fixed128 = sqrtRatioToFixed(sqrtRatio);
        uint256 x96 = fixed128 >> 32;
        if (x96 > type(uint160).max) {
            revert SqrtPriceX96Overflow(fixed128);
        }
        return uint160(x96);
    }

    /// @dev `math/fee.sol` computeFee: amount * fee / 2^64, rounded up. This
    /// is how Positions takes SWAP_PROTOCOL_FEE_X64 from collected fees.
    function computeFee(
        uint128 amount,
        uint64 feeX64
    ) internal pure returns (uint128) {
        return uint128(
            (uint256(amount) * uint256(feeX64) + 0xffffffffffffffff) >> 64
        );
    }

    function sload(
        address core,
        uint256 slot
    ) internal view returns (bytes32 value) {
        (bool ok, bytes memory data) =
            core.staticcall(abi.encodePacked(SLOAD_SELECTOR, slot));
        if (!ok || data.length != 32) revert CoreReadFailed();
        value = bytes32(data);
    }

    /// @dev `types/poolState.sol`: sqrtRatio (96 bits) | tick (int32) |
    /// liquidity (128 bits), stored at slot = poolId. Zero means the pool
    /// was never initialized.
    function poolState(
        address core,
        bytes32 id
    ) internal view returns (uint96 sqrtRatio, int32 tick, uint128 liquidity) {
        uint256 state = uint256(sload(core, uint256(id)));
        sqrtRatio = uint96(state >> 160);
        tick = int32(uint32(state >> 128));
        liquidity = uint128(state);
    }

    function isInitialized(
        address core,
        bytes32 id
    ) internal view returns (bool) {
        return sload(core, uint256(id)) != bytes32(0);
    }

    /// @dev `libraries/CoreLib.sol` getPoolFeesPerLiquidity: Q128 fees per
    /// unit of liquidity, Uniswap's feeGrowthGlobalX128 equivalent.
    function feesPerLiquidity(
        address core,
        bytes32 id
    ) internal view returns (uint256 value0, uint256 value1) {
        uint256 slot;
        unchecked {
            slot = uint256(id) + FPL_OFFSET;
            value0 = uint256(sload(core, slot));
            value1 = uint256(sload(core, slot + 1));
        }
    }
}
