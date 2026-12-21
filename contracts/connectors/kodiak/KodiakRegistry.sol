// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { ICustomConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IKodiakIslandPoolFactory } from
    "contracts/interfaces/external/kodiak/IKodiakIslandPoolFactory.sol";
import { IKodiakRewardVaultFactory } from
    "contracts/interfaces/external/kodiak/IKodiakRewardVaultFactory.sol";
import { KodiakIslandConnector } from
    "contracts/connectors/kodiak/KodiakIslandConnector.sol";
import { KodiakGaugeConnector } from
    "contracts/connectors/kodiak/KodiakGaugeConnector.sol";
import { IKodiakRewardVault } from
    "contracts/interfaces/external/kodiak/IKodiakRewardVault.sol";

/// @notice Resolves Kodiak reward vaults via the factory's O(1) lookup and
/// Kodiak Islands via a permissionless O(1) cache populated from
/// `islandPoolFactory.getIslands(manager)`. `connectorOf` never scans the
/// factory's island list.
contract KodiakRegistry is ICustomConnectorRegistry {
    error IslandFactoryNotSet();
    error IndexOutOfBounds();
    error InvalidIsland();

    event IslandRegistered(
        address indexed manager, uint256 indexed index, address indexed island
    );

    IKodiakIslandPoolFactory public immutable islandPoolFactory;
    IKodiakRewardVaultFactory public immutable kodiakRewardVaultFactory;
    KodiakIslandConnector public immutable kodiakIslandConnector;
    KodiakGaugeConnector public immutable kodiakGaugeConnector;

    mapping(address island => bool registered) public isRegisteredIsland;

    constructor(
        IKodiakIslandPoolFactory _islandPoolFactory,
        IKodiakRewardVaultFactory _kodiakRewardVaultFactory,
        KodiakIslandConnector _kodiakIslandConnector,
        KodiakGaugeConnector _kodiakGaugeConnector
    ) {
        islandPoolFactory = _islandPoolFactory;
        kodiakRewardVaultFactory = _kodiakRewardVaultFactory;
        kodiakIslandConnector = _kodiakIslandConnector;
        kodiakGaugeConnector = _kodiakGaugeConnector;
    }

    /// @notice Permissionlessly records a factory-deployed Island so
    /// `connectorOf` resolves it in O(1) without scanning `getIslands`.
    function registerIsland(
        address manager,
        uint256 index
    ) external returns (address island) {
        if (address(islandPoolFactory) == address(0)) {
            revert IslandFactoryNotSet();
        }
        address[] memory islands = islandPoolFactory.getIslands(manager);
        if (index >= islands.length) {
            revert IndexOutOfBounds();
        }
        island = islands[index];
        if (island == address(0) || island.code.length == 0) {
            revert InvalidIsland();
        }
        if (!isRegisteredIsland[island]) {
            isRegisteredIsland[island] = true;
            emit IslandRegistered(manager, index, island);
        }
    }

    function connectorOf(
        address target
    ) external view override returns (address) {
        if (target == address(0)) {
            return address(0);
        }
        if (isRegisteredIsland[target]) {
            return address(kodiakIslandConnector);
        }
        if (address(kodiakRewardVaultFactory) == address(0)) {
            return address(0);
        }
        (bool success, bytes memory result) = target.staticcall(
            abi.encodeWithSelector(IKodiakRewardVault.stakeToken.selector)
        );
        if (success && result.length == 32) {
            uint256 raw = abi.decode(result, (uint256));
            if (raw <= type(uint160).max) {
                address stakeToken = address(uint160(raw));
                if (
                    stakeToken != address(0)
                        && kodiakRewardVaultFactory.getVault(stakeToken)
                            == target
                ) {
                    return address(kodiakGaugeConnector);
                }
            }
        }
        return address(0);
    }
}
