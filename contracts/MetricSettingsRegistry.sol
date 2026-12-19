// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    MetricLiquidityConnector
} from "contracts/connectors/metric/MetricLiquidityConnector.sol";
import {
    IMetricLiquidityConnector
} from "contracts/interfaces/IMetricLiquidityConnector.sol";
import {
    IMetricOmmDataProvider,
    IMetricOmmFactory,
    IMetricOmmPool,
    MetricPoolImmutables
} from "contracts/interfaces/external/metric/IMetricOmm.sol";
import {
    MetricPosition,
    MetricMove,
    MetricRemoveLiquidity
} from "contracts/structs/MetricStrategyStructs.sol";
import {
    MetricSettings,
    MetricRebalanceConfig,
    MetricExitConfig
} from "contracts/structs/MetricSettingsStructs.sol";

contract MetricSettingsRegistry {
    error UnauthorizedSettingsWriter();
    error InvalidSettings();
    error InvalidTrackedBins();
    error RebalanceNotEnabled();
    error ExitNotEnabled();
    error RebalanceNotTriggered();
    error ExitNotTriggered();
    error InvalidDestinationBins();
    error InvalidMetricPrice();
    error InvalidBridgeIntent();
    error InvalidConnector();

    event MetricSettingsSet(
        Sickle indexed sickle,
        address indexed pool,
        uint80 indexed salt,
        MetricSettings settings,
        int256[] bins
    );
    event MetricSettingsCleared(
        Sickle indexed sickle, address indexed pool, uint80 indexed salt
    );

    struct SavedPosition {
        MetricSettings settings;
        int256[] bins;
    }

    SickleFactory public immutable factory;
    ConnectorRegistry public immutable connectorRegistry;
    IMetricOmmFactory public immutable metricFactory;
    mapping(
        Sickle => mapping(address => mapping(uint80 => SavedPosition))
    ) private positions;
    mapping(address => mapping(address => mapping(bytes32 => bool))) public
        usedBridgeIntents;

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        IMetricOmmFactory metricFactory_
    ) {
        if (
            address(factory_).code.length == 0
                || address(connectorRegistry_).code.length == 0
                || address(metricFactory_).code.length == 0
        ) revert InvalidSettings();
        factory = factory_;
        connectorRegistry = connectorRegistry_;
        metricFactory = metricFactory_;
    }

    function connector()
        public
        view
        returns (IMetricLiquidityConnector active)
    {
        active =
            IMetricLiquidityConnector(
                connectorRegistry.connectorOf(address(metricFactory))
            );
        if (active.metricFactory() != metricFactory) revert InvalidConnector();
    }

    function dataProvider() public view returns (IMetricOmmDataProvider) {
        return _dataProvider(connector());
    }

    function getSettings(
        Sickle sickle,
        MetricPosition calldata position
    )
        external
        view
        returns (MetricSettings memory settings, int256[] memory bins)
    {
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        return (saved.settings, saved.bins);
    }

    /// @notice Consumes an intent in the calling strategy's namespace.
    function consumeBridgeIntent(
        address owner,
        bytes32 intentId
    ) external {
        if (usedBridgeIntents[msg.sender][owner][intentId]) {
            revert InvalidBridgeIntent();
        }
        usedBridgeIntents[msg.sender][owner][intentId] = true;
    }

    function setSettings(
        Sickle sickle,
        MetricPosition calldata position,
        MetricSettings calldata config,
        int256[] calldata bins
    ) external {
        _requireOwner(sickle);
        if (!config.autoRebalance && !config.autoExit) {
            _clear(sickle, position);
            return;
        }
        IMetricLiquidityConnector active = connector();
        MetricPoolImmutables memory info = active.poolInfo(position.pool);
        _validateSettings(config);
        _validateTrackedBins(
            _dataProvider(active), sickle, position, info, bins
        );
        if (
            config.autoRebalance
                && int256(uint256(config.rebalanceConfig.targetBinsBelow))
                    > bins[bins.length - 1] - bins[0]
        ) {
            revert InvalidSettings();
        }
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        saved.settings = config;
        saved.bins = bins;
        emit MetricSettingsSet(
            sickle, position.pool, position.salt, config, bins
        );
    }

    function clearSettings(
        Sickle sickle,
        MetricPosition calldata position
    ) external {
        _requireOwner(sickle);
        _clear(sickle, position);
    }

    /// @notice Replaces the tracked bins after the checked Sickle rebalance.
    function syncAfterRebalance(
        MetricPosition calldata position,
        int256[] calldata bins
    ) external {
        Sickle sickle = _callerSickle();
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        if (!saved.settings.autoRebalance) revert RebalanceNotEnabled();
        saved.bins = bins;
        emit MetricSettingsSet(
            sickle, position.pool, position.salt, saved.settings, bins
        );
    }

    /// @notice Clears the keeper opt-in after the Sickle closes its tracked
    /// bins.
    function clearAfterExit(
        MetricPosition calldata position
    ) external {
        _clear(_callerSickle(), position);
    }

    /// @notice Preserves consent across owner edits to a live salt and clears
    /// it when the tracked position closes.
    function syncAfterOwnerLiquidityChange(
        MetricPosition calldata position,
        int256[] calldata additions
    ) external {
        Sickle sickle = _callerSickle();
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        if (saved.bins.length == 0) return;

        IMetricOmmDataProvider provider = dataProvider();
        int256[] memory merged =
            new int256[](saved.bins.length + additions.length);
        uint256 count;
        uint256 i;
        uint256 j;
        while (i < saved.bins.length || j < additions.length) {
            int256 bin;
            if (
                j == additions.length
                    || (i < saved.bins.length && saved.bins[i] < additions[j])
            ) {
                bin = saved.bins[i++];
            } else if (i == saved.bins.length || additions[j] < saved.bins[i]) {
                bin = additions[j++];
            } else {
                bin = saved.bins[i++];
                ++j;
            }
            if (_shares(provider, sickle, position, bin) != 0) {
                merged[count++] = bin;
            }
        }
        if (count == 0) {
            _clear(sickle, position);
            return;
        }
        if (count == saved.bins.length) {
            bool same = true;
            for (uint256 k; k < count; ++k) {
                if (merged[k] != saved.bins[k]) {
                    same = false;
                    break;
                }
            }
            if (same) return;
        }
        int256[] memory updated = new int256[](count);
        for (uint256 k; k < count; ++k) {
            updated[k] = merged[k];
        }
        if (
            saved.settings.autoRebalance
                && int256(uint256(saved.settings.rebalanceConfig.targetBinsBelow))
                    > updated[count - 1] - updated[0]
        ) {
            saved.settings.autoRebalance = false;
            delete saved.settings.rebalanceConfig;
            if (!saved.settings.autoExit) {
                _clear(sickle, position);
                return;
            }
        }
        saved.bins = updated;
        emit MetricSettingsSet(
            sickle, position.pool, position.salt, saved.settings, updated
        );
    }

    function validateRebalance(
        Sickle sickle,
        MetricMove calldata move
    ) external {
        MetricPosition calldata position = move.removal.position;
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        if (!saved.settings.autoRebalance) revert RebalanceNotEnabled();
        IMetricLiquidityConnector active = connector();
        MetricPoolImmutables memory info = active.poolInfo(position.pool);
        IMetricOmmDataProvider provider = _dataProvider(active);
        uint256[] memory held =
            _validateHeldBins(provider, sickle, move.removal, saved.bins);
        MetricRebalanceConfig memory config = saved.settings.rebalanceConfig;
        (, int16 currentBin,,,,,) = provider.slot0(position.pool);
        int256 first = move.removal.deltas.binIdxs[0];
        int256 last = move.removal.deltas.binIdxs[held.length - 1];
        if (int256(uint256(config.targetBinsBelow)) > last - first) {
            revert InvalidSettings();
        }
        if (
            currentBin >= first - int256(uint256(config.bufferBinsBelow))
                && currentBin <= last + int256(uint256(config.bufferBinsAbove))
        ) {
            revert RebalanceNotTriggered();
        }
        if (config.minPriceX64 != 0 || config.maxPriceX64 != 0) {
            uint256 price = _poolPrice(position.pool);
            if (
                (config.minPriceX64 != 0 && price < config.minPriceX64)
                    || (config.maxPriceX64 != 0 && price > config.maxPriceX64)
            ) {
                revert RebalanceNotTriggered();
            }
        }
        _validateDestination(
            move,
            info,
            held,
            int256(currentBin) - int256(uint256(config.targetBinsBelow)) - first
        );
    }

    function validateExit(
        Sickle sickle,
        MetricRemoveLiquidity calldata removal
    ) external returns (address outputToken) {
        MetricPosition calldata position = removal.position;
        SavedPosition storage saved =
            positions[sickle][position.pool][position.salt];
        if (!saved.settings.autoExit) revert ExitNotEnabled();
        IMetricLiquidityConnector active = connector();
        active.poolInfo(position.pool);
        _validateHeldBins(_dataProvider(active), sickle, removal, saved.bins);
        MetricExitConfig memory config = saved.settings.exitConfig;
        uint256 price = _poolPrice(position.pool);
        if (config.priceLowX64 != 0 && price <= config.priceLowX64) {
            return config.tokenOutLow;
        }
        if (config.priceHighX64 != 0 && price >= config.priceHighX64) {
            return config.tokenOutHigh;
        }
        revert ExitNotTriggered();
    }

    function currentPriceX64(
        address pool
    ) external returns (uint256) {
        connector().poolInfo(pool);
        return _poolPrice(pool);
    }

    function _validateSettings(
        MetricSettings calldata config
    ) private pure {
        if (config.autoRebalance) {
            MetricRebalanceConfig calldata rebalance = config.rebalanceConfig;
            if (
                rebalance.slippageBps > 10_000
                    || rebalance.priceImpactBps > 10_000
                    || (rebalance.minPriceX64 != 0
                        && rebalance.maxPriceX64 != 0
                        && rebalance.minPriceX64 >= rebalance.maxPriceX64)
            ) revert InvalidSettings();
        }
        if (config.autoExit) {
            MetricExitConfig calldata exit = config.exitConfig;
            if (
                exit.slippageBps > 10_000 || exit.priceImpactBps > 10_000
                    || (exit.priceLowX64 == 0 && exit.priceHighX64 == 0)
                    || (exit.priceLowX64 != 0
                        && exit.priceHighX64 != 0
                        && exit.priceLowX64 >= exit.priceHighX64)
            ) revert InvalidSettings();
        }
    }

    function _validateTrackedBins(
        IMetricOmmDataProvider provider,
        Sickle sickle,
        MetricPosition calldata position,
        MetricPoolImmutables memory info,
        int256[] calldata bins
    ) private view {
        if (
            bins.length == 0 || bins[0] < info.lowestBin
                || bins[bins.length - 1] > info.highestBin
        ) revert InvalidTrackedBins();
        for (uint256 i; i < bins.length; ++i) {
            if (
                (i != 0 && bins[i] <= bins[i - 1])
                    || _shares(provider, sickle, position, bins[i]) == 0
            ) revert InvalidTrackedBins();
        }
    }

    function _validateHeldBins(
        IMetricOmmDataProvider provider,
        Sickle sickle,
        MetricRemoveLiquidity calldata removal,
        int256[] storage tracked
    ) private view returns (uint256[] memory held) {
        uint256 count = removal.deltas.binIdxs.length;
        if (count == 0 || count != removal.deltas.shares.length) {
            revert InvalidTrackedBins();
        }
        held = new uint256[](count);
        uint256 index;
        for (uint256 i; i < tracked.length; ++i) {
            int256 bin = tracked[i];
            uint256 shares = _shares(provider, sickle, removal.position, bin);
            if (shares == 0) continue;
            if (
                index == count || removal.deltas.binIdxs[index] != bin
                    || removal.deltas.shares[index] != type(uint256).max
            ) revert InvalidTrackedBins();
            held[index] = shares;
            ++index;
        }
        if (index != count) revert InvalidTrackedBins();
    }

    function _validateDestination(
        MetricMove calldata move,
        MetricPoolImmutables memory info,
        uint256[] memory held,
        int256 shift
    ) private pure {
        if (
            shift == 0 || move.addition.weights.binIdxs.length != held.length
                || move.addition.weights.shares.length != held.length
        ) {
            revert InvalidDestinationBins();
        }
        for (uint256 i; i < held.length; ++i) {
            int256 targetBin = move.removal.deltas.binIdxs[i] + shift;
            if (
                targetBin < info.lowestBin || targetBin > info.highestBin
                    || targetBin != move.addition.weights.binIdxs[i]
                    || held[i] != move.addition.weights.shares[i]
            ) {
                revert InvalidDestinationBins();
            }
        }
    }

    function _poolPrice(
        address pool
    ) private returns (uint256) {
        (uint128 sell, uint128 buy) = IMetricOmmPool(pool).getSellAndBuyPrices();
        if (sell == 0 || buy < sell) revert InvalidMetricPrice();
        return (uint256(sell) + buy) / 2;
    }

    function _shares(
        IMetricOmmDataProvider provider,
        Sickle sickle,
        MetricPosition calldata position,
        int256 bin
    ) private view returns (uint256) {
        if (bin < type(int16).min || bin > type(int16).max) {
            revert InvalidTrackedBins();
        }
        return provider.positionBinShares(
            position.pool, address(sickle), position.salt, int16(bin)
        );
    }

    function _requireOwner(
        Sickle sickle
    ) private view {
        address owner = factory.admins(address(sickle));
        if (
            owner == address(0)
                || (msg.sender != owner && msg.sender != address(sickle))
        ) {
            revert UnauthorizedSettingsWriter();
        }
    }

    function _dataProvider(
        IMetricLiquidityConnector active
    ) private view returns (IMetricOmmDataProvider) {
        return MetricLiquidityConnector(address(active)).dataProvider();
    }

    function _callerSickle() private view returns (Sickle) {
        if (factory.admins(msg.sender) == address(0)) {
            revert UnauthorizedSettingsWriter();
        }
        return Sickle(payable(msg.sender));
    }

    function _clear(
        Sickle sickle,
        MetricPosition calldata position
    ) private {
        delete positions[sickle][position.pool][position.salt];
        emit MetricSettingsCleared(sickle, position.pool, position.salt);
    }
}
