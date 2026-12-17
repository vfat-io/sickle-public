// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import {
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { EkuboPosition } from "contracts/structs/EkuboStructs.sol";

/// @notice Events of EkuboFarmStrategy. `poolId` is Ekubo's
/// keccak256(abi.encode(token0, token1, config)) of the position's pool key.
contract EkuboFarmStrategyEvents {
    event EkuboDeposited(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    event EkuboIncreased(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    event EkuboDecreased(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    event EkuboHarvested(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    event EkuboCompounded(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    /// @notice The range was fully withdrawn (exit, withdraw or a decrease to
    /// zero). The NFT stays in the Sickle.
    event EkuboExited(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition position
    );
    event EkuboRebalanced(
        Sickle indexed sickle,
        bytes32 indexed poolId,
        uint256 indexed tokenId,
        EkuboPosition from,
        EkuboPosition to
    );
    event EkuboMoved(
        Sickle indexed sickle,
        bytes32 indexed fromPoolId,
        bytes32 indexed toPoolId,
        EkuboPosition from,
        EkuboPosition to
    );
    event EkuboNftDeposited(
        Sickle indexed sickle,
        IEkuboPositions indexed positions,
        uint256 indexed tokenId
    );
    event EkuboNftWithdrawn(
        Sickle indexed sickle,
        IEkuboPositions indexed positions,
        uint256 indexed tokenId
    );
}
