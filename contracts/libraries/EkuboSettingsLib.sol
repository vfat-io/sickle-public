// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { EkuboSettingsRegistry } from "contracts/EkuboSettingsRegistry.sol";
import {
    IEkuboSettingsLib
} from "contracts/interfaces/libraries/IEkuboSettingsLib.sol";
import {
    IPositionLifecycleRelay
} from "contracts/interfaces/IPositionLifecycleRelay.sol";
import { EkuboKey, EkuboPosition } from "contracts/structs/EkuboStructs.sol";
import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";
import { PositionRef } from "contracts/structs/PositionModuleStructs.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";

/// @notice The NFT settings-library pattern for full Ekubo range keys.
/// Delegated by the Sickle: the registry sees that Sickle as its caller and
/// retains the existing owner/Sickle authority, without pinning a strategy.
/// A range's identity changes on every rebalance and move, so the library
/// also relays moves and closes to the position-module registry, which keeps
/// the range's multi-compound link and exit delay with it. The relay is a
/// no-op until a policy registry is configured; a zero relay disables it.
/// Its dependencies are immutable; the library writes no Sickle storage.
contract EkuboSettingsLib is IEkuboSettingsLib {
    EkuboSettingsRegistry public immutable settingsRegistry;
    IPositionLifecycleRelay public immutable lifecycleRelay;

    constructor(
        EkuboSettingsRegistry settings_,
        IPositionLifecycleRelay lifecycleRelay_
    ) {
        settingsRegistry = settings_;
        lifecycleRelay = lifecycleRelay_;
    }

    function setAfterDeposit(
        EkuboPosition calldata position,
        EkuboSettings calldata settings
    ) external override {
        settingsRegistry.setAfterDeposit(_key(position), settings);
    }

    function clearAfterExit(
        EkuboPosition calldata position
    ) external override {
        settingsRegistry.clearAfterExit(_key(position));
        if (address(lifecycleRelay) != address(0)) {
            lifecycleRelay.relayClosed(_ref(position));
        }
    }

    function transferAfterRebalance(
        EkuboPosition calldata from,
        EkuboPosition calldata to
    ) external override {
        settingsRegistry.transferAfterRebalance(_key(from), _key(to));
        if (address(lifecycleRelay) != address(0)) {
            lifecycleRelay.relayMoved(
                _ref(from), _ref(to), _targetId(from), _targetId(to)
            );
        }
    }

    function _key(
        EkuboPosition memory position
    ) private view returns (EkuboKey memory) {
        return EkuboKey(Sickle(payable(address(this))), position);
    }

    function _ref(
        EkuboPosition memory position
    ) private pure returns (PositionRef memory) {
        return PositionRef(PositionKinds.EKUBO, abi.encode(position));
    }

    /// @dev EkuboPositionModule.targetIdOf: the exact range.
    function _targetId(
        EkuboPosition memory position
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(PositionKinds.EKUBO_TARGET, position));
    }
}
