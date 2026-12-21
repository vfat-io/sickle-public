// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { ICustomConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IGaugeRegistryVoter } from "contracts/connectors/GaugeRegistry.sol";
import { ICLPoolFactory } from
    "contracts/interfaces/external/aerodrome/ICLPoolFactory.sol";
import { INFPG } from "contracts/interfaces/external/equalizer/INFPG.sol";

interface IEqualizerCustomGaugeVoter {
    function customGauges(
        address gauge
    ) external view returns (address);
}

/// @title Registry for Equalizer NFPG (Non-Fungible Position Gauge) connectors
/// @notice Authenticates an NFPG through the voter's governed
/// `customGauges(gauge)` mapping and verifies its Thick pool reference against
/// the Thick factory. `voter.poolForGauge(gauge)` points to the gauge's wrapper
/// stake pair rather than the Thick pool, so it is not compared to `pool()`.
contract EqualizerNfpgGaugeRegistry is ICustomConnectorRegistry {
    IGaugeRegistryVoter public immutable voter;
    ICLPoolFactory public immutable factory;
    address public immutable connector;

    constructor(
        IGaugeRegistryVoter voter_,
        ICLPoolFactory factory_,
        address connector_
    ) {
        voter = voter_;
        factory = factory_;
        connector = connector_;
    }

    function connectorOf(
        address target
    ) external view override returns (address) {
        if (
            target == address(0) || address(voter) == address(0)
                || address(factory) == address(0)
        ) {
            return address(0);
        }

        (bool okGauge, address gauge) =
            _readAddress(target, INFPG.gauge.selector);
        if (!okGauge || gauge == address(0)) {
            return address(0);
        }

        if (!voter.isGauge(gauge)) {
            return address(0);
        }
        if (
            IEqualizerCustomGaugeVoter(address(voter)).customGauges(gauge)
                != target
        ) {
            return address(0);
        }

        (bool okPool, address pool) = _readAddress(target, INFPG.pool.selector);
        (bool okToken0, address token0) =
            _readAddress(target, INFPG.token0.selector);
        (bool okToken1, address token1) =
            _readAddress(target, INFPG.token1.selector);
        (bool okTickSpacing, int24 tickSpacing) =
            _readInt24(target, INFPG.tickSpacing.selector);

        if (
            !okPool || !okToken0 || !okToken1 || !okTickSpacing
                || pool == address(0)
        ) {
            return address(0);
        }

        if (factory.getPool(token0, token1, tickSpacing) != pool) {
            return address(0);
        }

        return connector;
    }

    function _readAddress(
        address target,
        bytes4 selector
    ) private view returns (bool ok, address value) {
        (bool success, bytes memory data) =
            target.staticcall(abi.encodeWithSelector(selector));
        if (!success || data.length != 32) {
            return (false, address(0));
        }
        uint256 raw = abi.decode(data, (uint256));
        if (raw > type(uint160).max) {
            return (false, address(0));
        }
        return (true, address(uint160(raw)));
    }

    function _readInt24(
        address target,
        bytes4 selector
    ) private view returns (bool ok, int24 value) {
        (bool success, bytes memory data) =
            target.staticcall(abi.encodeWithSelector(selector));
        if (!success || data.length != 32) {
            return (false, int24(0));
        }
        int256 raw = abi.decode(data, (int256));
        if (raw < type(int24).min || raw > type(int24).max) {
            return (false, int24(0));
        }
        return (true, int24(raw));
    }
}
