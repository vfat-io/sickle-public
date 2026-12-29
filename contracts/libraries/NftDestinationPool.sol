// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    INftLiquidityConnector
} from "contracts/interfaces/INftLiquidityConnector.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import { NftPoolKey } from "contracts/structs/NftLiquidityStructs.sol";

/// @title NftDestinationPool
/// @notice The V3-style pool an NFT provides liquidity to, read on-chain so a
/// multi-compound destination is not taken on its declared pool alone. Under
/// one position manager a source in pool A that consolidates into pool B
/// declares the same farm and the same pool as the destination itself, so
/// only the NFT's own pool tells the two apart.
library NftDestinationPool {
    /// @param declared The owner-declared pool. It supplies the factory when
    /// the manager exposes none (Shadow-style managers).
    /// @return pool Zero when neither factory resolves the NFT's pool.
    function derive(
        INftLiquidityConnector connector,
        INonfungiblePositionManager nft,
        uint256 tokenId,
        address declared
    ) internal view returns (address pool) {
        address poolFactory = _factoryOf(address(nft));
        if (poolFactory != address(0)) {
            pool = _poolOf(connector, poolFactory, address(nft), tokenId);
        }
        if (pool != address(0)) return pool;
        poolFactory = _factoryOf(declared);
        if (poolFactory != address(0)) {
            pool = _poolOf(connector, poolFactory, address(nft), tokenId);
        }
    }

    function _poolOf(
        INftLiquidityConnector connector,
        address poolFactory,
        address nft,
        uint256 tokenId
    ) private view returns (address) {
        try connector.positionPoolKey(poolFactory, nft, tokenId) returns (
            NftPoolKey memory key
        ) {
            return key.poolAddress;
        } catch {
            return address(0);
        }
    }

    /// @dev `factory()` as a raw call: a manager or pool without it may
    /// answer through a fallback, which a typed `try` cannot catch.
    function _factoryOf(
        address target
    ) private view returns (address) {
        (bool ok, bytes memory result) = target.staticcall(
            abi.encodeCall(INonfungiblePositionManager.factory, ())
        );
        if (!ok || result.length != 32) return address(0);
        return address(uint160(uint256(bytes32(result))));
    }
}
