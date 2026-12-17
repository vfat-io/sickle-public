// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SickleFactory } from "contracts/SickleFactory.sol";
import { ISettingsModule } from "contracts/interfaces/ISettingsModule.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import { NftKey } from "contracts/structs/NftSettingsStructs.sol";

/// @title NamiFeeOptionRegistry
/// @notice Records, for each Nami position a Sickle holds, the Genesis fee
/// option its owner chose: the split between Genesis points kept and trading
/// fees received. Nami applies a choice per position, and a position opened
/// later, including the new `tokenId` a rebalance mints, earns under the
/// default until a choice names it. Registered as an `ISettingsModule` with
/// `NftSettingsRegistry`, whose rebalance hook moves the choice to the new
/// `tokenId`.
/// @dev ADVISORY: Nami does not read this contract. vfat's server reads it
/// and sends each position's choice to Nami's integrator API, which accepts
/// the factory-recorded owner of a Sickle in place of a signature. Writing
/// here is the owner's authorisation for that request.
/// A position moved by `NftFarmStrategy.move` keeps no choice; its owner sets
/// it again on the new position.
contract NamiFeeOptionRegistry is ISettingsModule {
    /// @notice The Genesis tiers, as points kept / fees received in percent.
    /// `MaxFees` (15/90) is Nami's default, so it is also what a position
    /// without a choice reads back as.
    enum FeeOption {
        MaxFees,
        Balanced,
        MaxPoints
    }

    /// ERRORS ///
    error InvalidConstructorArgument();
    error NotSickleOwner();
    error NotNamiPosition();
    error PositionNotHeld();
    error OnlyNftSettingsRegistry();

    /// EVENTS ///
    event FeeOptionSet(
        address indexed sickle, uint256 indexed tokenId, FeeOption option
    );

    /// STORAGE ///

    /// @notice Resolves a Sickle's owner, who alone may set its choices.
    SickleFactory public immutable factory;
    /// @notice The core registry permitted to drive `onRebalance`.
    address public immutable nftSettingsRegistry;
    /// @notice Nami's position manager on this chain.
    INonfungiblePositionManager public immutable nftManager;

    mapping(address => mapping(uint256 => FeeOption)) private feeOptions;

    constructor(
        SickleFactory factory_,
        address nftSettingsRegistry_,
        INonfungiblePositionManager nftManager_
    ) {
        if (
            address(factory_).code.length == 0
                || nftSettingsRegistry_.code.length == 0
                || address(nftManager_).code.length == 0
        ) revert InvalidConstructorArgument();
        factory = factory_;
        nftSettingsRegistry = nftSettingsRegistry_;
        nftManager = nftManager_;
    }

    /// @notice Choose the fee option of a Nami position the Sickle holds.
    /// `MaxFees` returns it to Nami's default.
    /// @dev A write mined after a rebalance names the replaced `tokenId`,
    /// which the Sickle no longer holds, and reverts.
    /// @custom:access Restricted to the Sickle owner.
    function setFeeOption(
        NftKey calldata key,
        FeeOption option
    ) external {
        if (factory.admins(address(key.sickle)) != msg.sender) {
            revert NotSickleOwner();
        }
        if (key.nftManager != nftManager) revert NotNamiPosition();
        if (nftManager.ownerOf(key.tokenId) != address(key.sickle)) {
            revert PositionNotHeld();
        }
        _setFeeOption(address(key.sickle), key.tokenId, option);
    }

    /// @notice The fee option chosen for a position, `MaxFees` when none was
    /// chosen or the key is not a Nami position.
    function getFeeOption(
        NftKey calldata key
    ) external view returns (FeeOption) {
        if (key.nftManager != nftManager) return FeeOption.MaxFees;
        return feeOptions[address(key.sickle)][key.tokenId];
    }

    /// @notice Move a position's choice when a rebalance changes its
    /// `tokenId`. A no-op for other position managers and for a position on
    /// the default.
    /// @custom:access Restricted to `NftSettingsRegistry`, which calls this
    /// from `transferNftSettings`.
    function onRebalance(
        NftKey calldata oldKey,
        NftKey calldata newKey
    ) external {
        if (msg.sender != nftSettingsRegistry) {
            revert OnlyNftSettingsRegistry();
        }
        if (oldKey.nftManager != nftManager) return;
        FeeOption option = feeOptions[address(oldKey.sickle)][oldKey.tokenId];
        if (option == FeeOption.MaxFees) return;
        _setFeeOption(address(oldKey.sickle), oldKey.tokenId, FeeOption.MaxFees);
        _setFeeOption(address(newKey.sickle), newKey.tokenId, option);
    }

    function _setFeeOption(
        address sickle,
        uint256 tokenId,
        FeeOption option
    ) private {
        feeOptions[sickle][tokenId] = option;
        emit FeeOptionSet(sickle, tokenId, option);
    }
}
