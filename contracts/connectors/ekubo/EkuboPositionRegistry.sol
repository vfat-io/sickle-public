// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    EkuboPoolKey,
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";

/// @notice The Ekubo v3 range a Positions NFT holds: one (poolKey, ticks)
/// pair, in Ekubo's own int32 tick units.
struct EkuboPosition {
    EkuboPoolKey poolKey;
    int32 tickLower;
    int32 tickUpper;
}

/// @title EkuboPositionRegistry
/// @notice Position metadata that Ekubo v3 Positions NFTs do not store.
/// @dev An Ekubo NFT carries no pool or range: a position is (id, poolKey,
/// tickLower, tickUpper), and one id may hold several of them. Its ids are
/// salt hashes, and the NFT is neither enumerable nor counted. The Sickle
/// interfaces, however, address a position by NFT id alone and detect mints
/// through a supply counter.
///
/// This registry fills that gap. It is called normally, never
/// delegatecalled: EkuboV3Connector, running inside a Sickle, calls
/// `record` right after minting, so `msg.sender` is the Sickle that owns
/// the NFT. Every record is checked against the protocol, not taken on the
/// caller's word: the caller must own the NFT, and Core must hold nonzero
/// liquidity for exactly that (id, poolKey, range).
///
/// Records are write-once, so an id never moves to another range. Keeping
/// them outside the connector lets a connector redeploy reuse them.
///
/// Only NFTs minted through the connector are recorded. An Ekubo NFT minted
/// elsewhere has no record, and the connector's views revert for it.
contract EkuboPositionRegistry {
    error PositionAlreadyRecorded(uint256 tokenId);
    error PositionNotRecorded(uint256 tokenId);
    error PoolNotRegistered(bytes32 poolId);
    error PoolNotInitialized(bytes32 poolId);
    error NotPositionOwner(uint256 tokenId, address owner, address caller);
    error PositionHasNoLiquidity(uint256 tokenId);

    /// @notice A pool key became resolvable from its id.
    event PoolRegistered(
        bytes32 indexed poolId, address token0, address token1, bytes32 config
    );

    /// @notice An NFT was bound to its pool and range. `mintIndex` is the
    /// value of `mintCount` after this record.
    event PositionRecorded(
        uint256 indexed tokenId,
        address indexed owner,
        bytes32 indexed poolId,
        int32 tickLower,
        int32 tickUpper,
        uint256 mintIndex
    );

    IEkuboPositions public immutable positions;
    address public immutable core;

    /// @notice Number of positions recorded. Never decreases; the Sickle
    /// strategies read it as the NFT supply.
    uint256 public mintCount;

    /// @notice The last NFT each owner recorded.
    mapping(address => uint256) public lastTokenId;

    /// @dev Presence is token1 != 0: Ekubo requires token0 < token1, so a
    /// real key never has a zero token1, whereas config 0 is a valid
    /// (full-range, fee-free, extensionless) pool.
    mapping(uint256 => EkuboPosition) private _positions;
    mapping(bytes32 => EkuboPoolKey) private _poolKeys;

    constructor(
        IEkuboPositions positions_,
        address core_
    ) {
        positions = positions_;
        core = core_;
    }

    /// @notice Salt for the next connector mint. Each salt is used by at most
    /// one recorded mint, so with Positions' id = keccak(minter, salt,
    /// chainId, Positions) the id is unique and known before the mint.
    function nextSalt() external view returns (bytes32) {
        return bytes32(mintCount + 1);
    }

    /// @notice Bind `tokenId`, owned by the caller, to its pool and range.
    function record(
        uint256 tokenId,
        EkuboPoolKey calldata poolKey,
        int32 tickLower,
        int32 tickUpper
    ) external returns (uint256 mintIndex) {
        if (_positions[tokenId].poolKey.token1 != address(0)) {
            revert PositionAlreadyRecorded(tokenId);
        }
        address owner = positions.ownerOf(tokenId);
        if (owner != msg.sender) {
            revert NotPositionOwner(tokenId, owner, msg.sender);
        }
        (uint128 liquidity,,,,) = positions.getPositionFeesAndLiquidity(
            tokenId, poolKey, tickLower, tickUpper
        );
        if (liquidity == 0) {
            revert PositionHasNoLiquidity(tokenId);
        }
        bytes32 id = _registerPool(poolKey);

        _positions[tokenId] = EkuboPosition({
            poolKey: poolKey, tickLower: tickLower, tickUpper: tickUpper
        });
        mintIndex = ++mintCount;
        lastTokenId[msg.sender] = tokenId;

        emit PositionRecorded(
            tokenId, msg.sender, id, tickLower, tickUpper, mintIndex
        );
    }

    /// @notice Make an initialized pool resolvable from its id. The id is the
    /// key's hash, so anyone may register any initialized pool.
    function registerPool(
        EkuboPoolKey calldata poolKey
    ) external returns (bytes32) {
        return _registerPool(poolKey);
    }

    function getPosition(
        uint256 tokenId
    ) external view returns (EkuboPosition memory position) {
        position = _positions[tokenId];
        if (position.poolKey.token1 == address(0)) {
            revert PositionNotRecorded(tokenId);
        }
    }

    function isRecorded(
        uint256 tokenId
    ) external view returns (bool) {
        return _positions[tokenId].poolKey.token1 != address(0);
    }

    function getPoolKey(
        bytes32 poolId
    ) external view returns (EkuboPoolKey memory poolKey) {
        poolKey = _poolKeys[poolId];
        if (poolKey.token1 == address(0)) {
            revert PoolNotRegistered(poolId);
        }
    }

    function _registerPool(
        EkuboPoolKey memory poolKey
    ) private returns (bytes32 id) {
        id = EkuboLib.poolId(poolKey);
        if (_poolKeys[id].token1 != address(0)) {
            return id;
        }
        if (!EkuboLib.isInitialized(core, id)) {
            revert PoolNotInitialized(id);
        }
        _poolKeys[id] = poolKey;
        emit PoolRegistered(id, poolKey.token0, poolKey.token1, poolKey.config);
    }
}
