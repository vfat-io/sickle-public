// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {
    IAvrHook,
    IAvrHookFactory,
    IAvrLens
} from "contracts/interfaces/external/uniswap/v4/IAvr.sol";
import {
    IPoolManager
} from "contracts/interfaces/external/uniswap/v4/IPoolManager.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";
import {
    PoolId
} from "contracts/interfaces/external/uniswap/v4/types/PoolId.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";

/// @dev The factory is the provenance root. Its upgrade authority remains a
/// trust dependency: the lens reads the implementation slot through the hook.
abstract contract AvrPoolIdentity {
    error InvalidAvrDeployment();
    error InvalidAvrPool();
    error UnsupportedAvrImplementation();
    error UnsupportedAvrFeePolicy();

    uint24 internal constant AVR_FEE_FLAG = 0x800000;
    IAvrHookFactory public immutable avrFactory;
    IAvrLens public immutable avrLens;
    IPoolManager public immutable avrPoolManager;
    address public immutable avrImplementation;
    address public immutable avrAuthority;

    constructor(
        IAvrHookFactory factory_,
        IAvrLens lens_,
        address implementation_
    ) {
        if (
            address(factory_).code.length == 0
                || address(lens_).code.length == 0
                || implementation_.code.length == 0
        ) revert InvalidAvrDeployment();
        avrFactory = factory_;
        avrLens = lens_;
        avrImplementation = implementation_;
        avrPoolManager = factory_.poolManager();
        avrAuthority = factory_.registrationManager();
        if (
            address(avrPoolManager).code.length == 0
                || avrAuthority.code.length == 0
        ) {
            revert InvalidAvrDeployment();
        }
    }

    function _requireFactoryPool(
        PoolKey memory key
    ) internal view {
        address hook = address(key.hooks);
        if (
            Currency.unwrap(key.currency0) == address(0)
                || Currency.unwrap(key.currency0)
                    >= Currency.unwrap(key.currency1) || key.fee != AVR_FEE_FLAG
                || uint160(hook) & 0x3fff != 0x3de3
                || avrFactory.poolIdOf(hook) != PoolId.unwrap(key.toId())
        ) revert InvalidAvrPool();
    }

    function _requireCurrentPool(
        PoolKey memory key
    ) internal view {
        _requireFactoryPool(key);
        address hook = address(key.hooks);
        if (
            avrLens.implementation(hook) != avrImplementation
                || IAvrHook(hook).authority() != avrAuthority
        ) revert UnsupportedAvrImplementation();
    }
}
