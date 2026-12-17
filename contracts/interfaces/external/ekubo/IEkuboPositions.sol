// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Ekubo v3 pool key, as `src/types/poolKey.sol` defines it.
/// `config` packs extension (bits 96-255), fee (u64, bits 32-95) and the pool
/// type (bits 0-31: bit 31 set = concentrated, bits 0-30 = tick spacing).
/// Ekubo encodes native ETH as token0 = address(0).
struct EkuboPoolKey {
    address token0;
    address token1;
    bytes32 config;
}

/// @notice The subset of Ekubo v3 `Positions` (`src/Positions.sol`,
/// `src/base/BasePositions.sol`, `src/base/BaseNonfungibleToken.sol`,
/// `src/base/PayableMulticallable.sol`) that the Sickle integration uses. The
/// signatures match the Etherscan-verified source of
/// 0x02D9876A21AF7545f8632C3af76eC90b5ad4b66D, which is the same address on
/// every Ekubo chain.
interface IEkuboPositions {
    function mintAndDepositWithSalt(
        bytes32 salt,
        EkuboPoolKey memory poolKey,
        int32 tickLower,
        int32 tickUpper,
        uint128 maxAmount0,
        uint128 maxAmount1,
        uint128 minLiquidity
    )
        external
        payable
        returns (
            uint256 id,
            uint128 liquidity,
            uint128 amount0,
            uint128 amount1
        );

    function deposit(
        uint256 id,
        EkuboPoolKey memory poolKey,
        int32 tickLower,
        int32 tickUpper,
        uint128 maxAmount0,
        uint128 maxAmount1,
        uint128 minLiquidity
    )
        external
        payable
        returns (uint128 liquidity, uint128 amount0, uint128 amount1);

    function withdraw(
        uint256 id,
        EkuboPoolKey memory poolKey,
        int32 tickLower,
        int32 tickUpper,
        uint128 liquidity,
        address recipient,
        bool withFees
    ) external payable returns (uint128 amount0, uint128 amount1);

    function collectFees(
        uint256 id,
        EkuboPoolKey memory poolKey,
        int32 tickLower,
        int32 tickUpper,
        address recipient
    ) external payable returns (uint128 amount0, uint128 amount1);

    function getPositionFeesAndLiquidity(
        uint256 id,
        EkuboPoolKey memory poolKey,
        int32 tickLower,
        int32 tickUpper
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

    function burn(
        uint256 id
    ) external payable;

    function saltToId(
        address minter,
        bytes32 salt
    ) external view returns (uint256 id);

    function ownerOf(
        uint256 id
    ) external view returns (address owner);

    function multicall(
        bytes[] calldata data
    ) external payable returns (bytes[] memory results);

    function refundNativeToken() external payable;

    /// @notice Share of collected swap fees Positions keeps, as a fraction of
    /// 2^64 (immutable).
    function SWAP_PROTOCOL_FEE_X64() external view returns (uint64);
}
