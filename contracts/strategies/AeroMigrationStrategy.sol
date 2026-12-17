// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { DelegateModule } from "contracts/modules/DelegateModule.sol";
import {
    CrossFarmMoveStrategy
} from "contracts/strategies/CrossFarmMoveStrategy.sol";
import {
    AeroMigrationSettingsLib
} from "contracts/libraries/AeroMigrationSettingsLib.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import {
    IAeroFactoryRegistry
} from "contracts/interfaces/external/aero/IAeroFactoryRegistry.sol";
import { MoveToNft } from "contracts/structs/CrossFarmMoveStructs.sol";
import { NftKey, NftSettings } from "contracts/structs/NftSettingsStructs.sol";
import { NftAddLiquidity } from "contracts/structs/NftLiquidityStructs.sol";
import {
    CompoundMember,
    AeroMigrationSource,
    AeroMigrationDestination
} from "contracts/structs/AeroMigrationSettingsStructs.sol";

/// @notice Migrate one source per new Aero NFT, preserving the owner's Sickle.
/// @dev Each leg supplies its sweep list and slippage bounds. This contract is
/// the Sickle caller and emitter. Move's immutable address remains the fee key.
contract AeroMigrationStrategy is DelegateModule {
    struct Migration {
        MoveToNft move;
        NftSettings settings;
        address[] sweepTokens;
    }

    CrossFarmMoveStrategy public immutable moveStrategy;
    INonfungiblePositionManager public immutable aeroNftManager;
    IAeroFactoryRegistry public immutable aeroFactoryRegistry;
    AeroMigrationSettingsLib public immutable settingsLib;

    error InvalidConfiguration();
    error InvalidBatchSize();
    error InvalidSource();
    error InvalidDestination();
    error SettingsMigrationRequired();

    event PositionMigrated(
        address indexed owner,
        address indexed sickle,
        bytes32 indexed sourceKey,
        address pool,
        uint256 tokenId
    );

    constructor(
        CrossFarmMoveStrategy move_,
        INonfungiblePositionManager nft_,
        IAeroFactoryRegistry registry_,
        AeroMigrationSettingsLib settings_
    ) {
        if (
            address(move_).code.length == 0 || address(nft_).code.length == 0
                || address(registry_).code.length == 0
                || (address(settings_) != address(0)
                    && (address(settings_).code.length == 0
                        || settings_.moveStrategy() != move_))
        ) revert InvalidConfiguration();
        moveStrategy = move_;
        aeroNftManager = nft_;
        aeroFactoryRegistry = registry_;
        settingsLib = settings_;
    }

    function migrate(
        Migration[] calldata migrations
    ) external returns (uint256[] memory) {
        if (address(settingsLib) != address(0)) {
            revert SettingsMigrationRequired();
        }
        return _migrate(moveStrategy.getSickle(msg.sender), migrations);
    }

    function migrateWithSettings(
        Migration[] calldata migrations,
        uint256[] calldata compoundTargetLegs,
        CompoundMember[] calldata compoundMembers
    ) external returns (uint256[] memory tokenIds) {
        Sickle sickle = moveStrategy.getSickle(msg.sender);
        AeroMigrationSource[] memory sources = settingsLib.prepare(
            sickle, migrations, compoundTargetLegs, compoundMembers
        );
        tokenIds = _migrate(sickle, migrations);
        AeroMigrationDestination[] memory destinations =
            new AeroMigrationDestination[](tokenIds.length);
        for (uint256 i; i < tokenIds.length; ++i) {
            destinations[i] = AeroMigrationDestination(
                NftKey(sickle, aeroNftManager, tokenIds[i]),
                migrations[i].move.deposit.farm,
                address(migrations[i].settings.pool)
            );
        }
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = address(settingsLib);
        data[0] = abi.encodeCall(
            AeroMigrationSettingsLib.applySettings,
            (sources, destinations, compoundTargetLegs, compoundMembers)
        );
        sickle.multicall(targets, data);
    }

    function _migrate(
        Sickle sickle,
        Migration[] calldata migrations
    ) private returns (uint256[] memory tokenIds) {
        uint256 length = migrations.length;
        if (length == 0) revert InvalidBatchSize();
        tokenIds = new uint256[](length);
        for (uint256 i; i < length; ++i) {
            Migration calldata leg = migrations[i];
            bytes32 sourceKey = _sourceKey(leg.move);
            NftAddLiquidity calldata mint =
            leg.move.deposit.increase.zap.addLiquidityParams;
            address farm = leg.move.deposit.farm.stakingContract;
            address pool = address(leg.settings.pool);
            if (
                leg.move.deposit.nft != aeroNftManager
                    || mint.nft != aeroNftManager || mint.tokenId != 0
                    || leg.settings.poolId != bytes32(0) || pool == address(0)
                    || leg.move.deposit.farm.poolIndex != 0
                    || (farm != address(aeroNftManager)
                        && aeroFactoryRegistry.gaugeToTarget(farm) != pool)
            ) revert InvalidDestination();

            uint256 tokenId = abi.decode(
                _delegateTo(
                    address(moveStrategy),
                    abi.encodeCall(
                        CrossFarmMoveStrategy.moveToNft,
                        (leg.move, leg.settings, leg.sweepTokens)
                    )
                ),
                (uint256)
            );
            tokenIds[i] = tokenId;
            emit PositionMigrated(
                msg.sender, address(sickle), sourceKey, pool, tokenId
            );
        }
    }

    function _sourceKey(
        MoveToNft calldata move
    ) private view returns (bytes32) {
        if (move.farmSources.length + move.nftSources.length != 1) {
            revert InvalidSource();
        }
        if (move.farmSources.length == 1) {
            return keccak256(abi.encode(uint8(0), move.farmSources[0].farm));
        }
        INonfungiblePositionManager nft = move.nftSources[0].position.nft;
        uint256 tokenId = move.nftSources[0].position.tokenId;
        if (
            nft == aeroNftManager
                || move.nftSources[0].withdraw.zap.removeLiquidityParams.nft
                    != nft
                || move.nftSources[0].withdraw.zap.removeLiquidityParams.tokenId
                    != tokenId
        ) revert InvalidSource();
        return keccak256(abi.encode(uint8(1), nft, tokenId));
    }
}
