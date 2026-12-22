// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { UniswapV4Router231Adapter } from "./UniswapV4Router231Adapter.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";
import {
    PoolId
} from "contracts/interfaces/external/uniswap/v4/types/PoolId.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";
import {
    IFablesPoolRegistry
} from "contracts/interfaces/external/fables/IFablesPoolRegistry.sol";

/// @title FablesV4Adapter
/// @notice Robinhood's isolated Uniswap V4 adapter for Fables registry-backed
/// hooks. The generic V4 adapter still requires every non-zero hook to be in
/// `RouterAllowlist`; this adapter only adds an exact-active-pool fallback for
/// the immutable Fables registry supplied at deployment.
/// @dev Authorize and encode the same reconstructed key, including when
/// the router uses the extended exact-input tuple.
contract FablesV4Adapter is UniswapV4Router231Adapter {
    /// @notice The sole Fables registry trusted for the fallback hook path.
    IFablesPoolRegistry public immutable fablesPoolRegistry;

    error InvalidFablesPoolRegistry(address registry);

    constructor(
        address admin_,
        address allowlist_,
        address legacyRouter_,
        IFablesPoolRegistry fablesPoolRegistry_
    ) UniswapV4Router231Adapter(admin_, allowlist_, legacyRouter_) {
        if (address(fablesPoolRegistry_).code.length == 0) {
            revert InvalidFablesPoolRegistry(address(fablesPoolRegistry_));
        }
        fablesPoolRegistry = fablesPoolRegistry_;
    }

    /// @notice Version distinct from generic V4 adapter version 1.
    function version() external pure override returns (uint16) {
        return 2;
    }

    /// @notice Whether `poolKey` exactly matches an active entry in the
    /// immutable Fables registry. This is intentionally stronger than a hook
    /// membership check: the currencies, fee, tick spacing, hook, and stored
    /// PoolId must all match `poolById(poolKey.toId())`.
    function isActiveFablesPool(
        PoolKey calldata poolKey
    ) external view returns (bool) {
        PoolKey memory key = poolKey;
        return _isActiveFablesPool(key);
    }

    function _requireAllowedHook(
        PoolKey memory poolKey
    ) internal view override {
        address hook = address(poolKey.hooks);

        // Preserve the normal allowlist path for hooks explicitly approved by
        // governance. Calling requireAllowedHook keeps this path semantically
        // identical to UniswapV4Adapter.
        if (allowlist.isAllowedHook(hook)) {
            allowlist.requireAllowedHook(hook);
            return;
        }

        if (!_isActiveFablesPool(poolKey)) {
            // Reuse the generic adapter's fail-closed error surface.
            allowlist.requireAllowedHook(hook);
        }
    }

    function _isActiveFablesPool(
        PoolKey memory poolKey
    ) internal view returns (bool) {
        PoolId poolId = poolKey.toId();
        IFablesPoolRegistry.PoolInfo memory info =
            fablesPoolRegistry.poolById(poolId);

        return info.active && PoolId.unwrap(info.id) == PoolId.unwrap(poolId)
            && _samePoolKey(poolKey, info.key);
    }

    function _samePoolKey(
        PoolKey memory a,
        PoolKey memory b
    ) private pure returns (bool) {
        return Currency.unwrap(a.currency0) == Currency.unwrap(b.currency0)
            && Currency.unwrap(a.currency1) == Currency.unwrap(b.currency1)
            && a.fee == b.fee && a.tickSpacing == b.tickSpacing
            && address(a.hooks) == address(b.hooks);
    }
}
