// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SickleFactory } from "contracts/SickleFactory.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import {
    EkuboKey,
    EkuboPosition,
    EkuboPriceBounds
} from "contracts/structs/EkuboStructs.sol";
import {
    EkuboExitConfig,
    EkuboRebalanceConfig,
    EkuboSettings
} from "contracts/structs/EkuboSettingsStructs.sol";
import { RewardBehavior } from "contracts/structs/PositionSettingsStructs.sol";

/// @title EkuboSettingsRegistry
/// @notice Per-position automation consent for Ekubo v3 ranges held by
/// Sickles, and every keeper-side check against it.
///
/// Keying. Settings are keyed by the full EkuboKey: Sickle, Positions
/// contract, token id, pool key and native ticks. They never apply to another
/// range, pool, NFT or Sickle. One NFT can carry independent settings for
/// each of its ranges.
///
/// Lifecycle:
/// - deposit, move and simpleDeposit install the owner's settings for the
///   new key;
/// - a rebalance moves them from the old key to the new one, after the old
///   range was fully withdrawn;
/// - exit and a decrease to zero clear them;
/// - a partial decrease keeps them.
/// An owner rebalance that changes the range width turns autoRebalance off:
/// the consented width no longer matches.
///
/// Custody. Every validator re-reads Positions.ownerOf and the range's Core
/// liquidity. Settings left behind when an NFT leaves the Sickle stay inert,
/// and apply again only if the same NFT returns to the same Sickle, as
/// NftSettingsRegistry settings do.
///
/// Writers. Owners set policy directly. Lifecycle transitions are called by
/// the factory-recognized Sickle named in the key, through EkuboSettingsLib
/// delegated in that Sickle, following NftSettingsLib's execution context.
/// Strategies obtain this authority through the normal Sickle caller gate.
///
/// Called normally (never delegatecalled), so it has its own storage.
contract EkuboSettingsRegistry {
    using EkuboPositionLib for EkuboPosition;

    uint256 internal constant MAX_SLIPPAGE_BP = 500;
    uint256 internal constant MAX_PRICE_IMPACT_BP = 5000;
    uint256 internal constant MAX_DUST_BP = 5000;
    int256 internal constant MAX_TICK = EkuboPositionLib.MAX_TICK;
    int256 internal constant MIN_TICK = EkuboPositionLib.MIN_TICK;

    error OnlySickle();
    error NotSickleOwner();
    error InvalidPosition();
    error NotCustodied(address owner);
    error RangeNotLive();
    error InvalidRewardConfig();
    error InvalidRebalanceConfig();
    error InvalidExitConfig();
    error RebalanceNotSupported();
    error InvalidWidth(int256 actual, int256 expected);
    error AutoDepositNotSet();
    error AutoHarvestNotSet();
    error AutoCompoundNotSet();
    error AutoExitNotSet();
    error AutoRebalanceNotSet();
    error TickWithinRange(int32 tick);
    error AmbiguousTrigger(int32 tick);
    error TickOutsideCutoff(int32 tick);
    error RebalanceTargetMismatch();
    error RebalanceTargetUnchanged();
    error RebalanceTargetOccupied();
    error RebalanceTargetExcludesTick(int32 tick);
    error ShiftMismatch(int256 expectedLower, int256 expectedUpper);
    error ShiftTargetUnchanged();
    error ShiftTargetTwoCycle();
    error RebalanceTargetOutOfRange(int32 tick);
    error RebalancePriceBoundsMalformed();
    error RebalancePriceOutOfBounds(uint256 sqrtRatioX128);

    event EkuboSettingsSet(EkuboKey key, EkuboSettings settings);
    event EkuboSettingsCleared(EkuboKey key);
    event EkuboSettingsTransferred(EkuboKey from, EkuboKey to);

    SickleFactory public immutable factory;
    /// @notice Ekubo Core, the pool singleton every Positions contract locks.
    address public immutable core;
    /// @notice Registry this one replaces, read through on a local miss so a
    /// redeploy preserves existing per-range settings. Zero on chains with no
    /// predecessor.
    EkuboSettingsRegistry public immutable previousRegistry;
    mapping(bytes32 => EkuboSettings) private settingsMap;
    /// @notice Keys this registry answers for itself, suppressing the
    /// `previousRegistry` fallback. Set by every local write, clear, and
    /// rebalance transfer so cleared or moved entries do not read back through
    /// `previousRegistry`.
    mapping(bytes32 => bool) public overridesPrevious;

    constructor(
        SickleFactory factory_,
        address core_,
        EkuboSettingsRegistry previousRegistry_
    ) {
        if (address(previousRegistry_) != address(0)) {
            EkuboKey memory emptyKey;
            previousRegistry_.getSettings(emptyKey);
        }
        factory = factory_;
        core = core_;
        previousRegistry = previousRegistry_;
    }

    function _requireSickle(
        EkuboKey calldata key
    ) private view {
        if (
            msg.sender != address(key.sickle)
                || factory.admins(msg.sender) == address(0)
        ) revert OnlySickle();
    }

    /* Reads */

    function keyHash(
        EkuboKey memory key
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(key));
    }

    /// @notice Settings for `key`, falling back to `previousRegistry` for
    /// ranges that have never been written or tombstoned here.
    function getSettings(
        EkuboKey memory key
    ) public view returns (EkuboSettings memory) {
        bytes32 hash = keyHash(key);
        if (overridesPrevious[hash] || address(previousRegistry) == address(0)) {
            return settingsMap[hash];
        }
        return previousRegistry.getSettings(key);
    }

    /* Owner writes */

    /// @notice The Sickle owner sets or replaces one range's settings. All
    /// flags off clears them.
    function setSettings(
        EkuboKey calldata key,
        EkuboSettings calldata settings
    ) external {
        _requireOwner(key);
        _set(key, settings);
    }

    function unsetSettings(
        EkuboKey calldata key
    ) external {
        _requireOwner(key);
        _clear(key);
    }

    /* Sickle writes (the same execution context as NftSettingsRegistry) */

    function setAfterDeposit(
        EkuboKey calldata key,
        EkuboSettings calldata settings
    ) external {
        _requireSickle(key);
        _set(key, settings);
    }

    function clearAfterExit(
        EkuboKey calldata key
    ) external {
        _requireSickle(key);
        _clear(key);
    }

    /// @notice Move a range's settings to its replacement. The strategy calls
    /// this only after the old range was fully withdrawn.
    function transferAfterRebalance(
        EkuboKey calldata from,
        EkuboKey calldata to
    ) external {
        _requireSickle(from);
        if (to.sickle != from.sickle) revert OnlySickle();
        if (_anyEnabled(getSettings(to))) revert RebalanceTargetOccupied();
        EkuboSettings memory settings = getSettings(from);
        if (!_anyEnabled(settings)) return;
        bytes32 fromHash = keyHash(from);
        delete settingsMap[fromHash];
        overridesPrevious[fromHash] = true;
        if (
            settings.autoRebalance
                && _width(to.position) != _configuredWidth(to, settings)
        ) {
            settings.autoRebalance = false;
            delete settings.rebalanceConfig;
        }
        bytes32 toHash = keyHash(to);
        settingsMap[toHash] = settings;
        overridesPrevious[toHash] = true;
        emit EkuboSettingsTransferred(from, to);
        emit EkuboSettingsSet(to, settings);
    }

    /* Keeper validators */

    function validateDepositFor(
        EkuboKey calldata key
    ) external view {
        if (!getSettings(key).autoDeposit) revert AutoDepositNotSet();
        _requireLive(key);
    }

    function validateHarvestFor(
        EkuboKey calldata key
    ) external view {
        EkuboSettings memory settings = getSettings(key);
        if (
            !settings.automateRewards
                || settings.rewardConfig.rewardBehavior
                    != RewardBehavior.Harvest
        ) revert AutoHarvestNotSet();
        _requireLive(key);
    }

    function validateCompoundFor(
        EkuboKey calldata key
    ) external view {
        EkuboSettings memory settings = getSettings(key);
        if (
            !settings.automateRewards
                || settings.rewardConfig.rewardBehavior
                    != RewardBehavior.Compound
        ) revert AutoCompoundNotSet();
        _requireLive(key);
    }

    function validateExitFor(
        EkuboKey calldata key
    ) external view {
        EkuboSettings memory settings = getSettings(key);
        if (!settings.autoExit) revert AutoExitNotSet();
        _requireLive(key);
        (, int32 tick) = _poolPrice(key.position);
        if (
            tick >= settings.exitConfig.triggerTickLow
                && tick < settings.exitConfig.triggerTickHigh
        ) revert TickWithinRange(tick);
    }

    /// @notice Checks a keeper rebalance of `key` into `target`, before the
    /// harvest, withdrawal and swaps run.
    /// @param amount0Min / amount1Min The add step's minimums. A target the
    /// tick has left cannot take the token on that side, so a non-zero
    /// minimum for it can never be met.
    function validateRebalanceFor(
        EkuboKey calldata key,
        EkuboPosition calldata target,
        EkuboPriceBounds calldata bounds,
        uint256 amount0Min,
        uint256 amount1Min
    ) external view {
        EkuboSettings memory settings = getSettings(key);
        if (!settings.autoRebalance) revert AutoRebalanceNotSet();
        _requireLive(key);
        EkuboPosition calldata old = key.position;
        if (
            target.positions != old.positions || target.tokenId != old.tokenId
                || !EkuboPositionLib.samePoolKey(target.poolKey, old.poolKey)
        ) revert RebalanceTargetMismatch();
        if (
            target.tickLower == old.tickLower
                && target.tickUpper == old.tickUpper
        ) revert RebalanceTargetUnchanged();
        if (_width(target) != _configuredWidth(key, settings)) {
            revert InvalidWidth(_width(target), _configuredWidth(key, settings));
        }
        if (
            target.liquidity() != 0
                || _anyEnabled(getSettings(EkuboKey(key.sickle, target)))
        ) revert RebalanceTargetOccupied();

        (uint256 sqrtRatioX128, int32 tick) = _poolPrice(old);
        bool up = _rebalanceDirection(settings.rebalanceConfig, old, tick);
        if (settings.rebalanceConfig.shiftEnabled) {
            _checkShiftTarget(settings.rebalanceConfig, old, target, tick, up);
        } else if (tick < target.tickLower || tick >= target.tickUpper) {
            revert RebalanceTargetExcludesTick(tick);
        }
        if (
            (tick >= target.tickUpper && amount0Min != 0)
                || (tick < target.tickLower && amount1Min != 0)
        ) revert RebalanceTargetOutOfRange(tick);
        _checkPriceBounds(bounds, sqrtRatioX128);
    }

    /* Internal: rebalance geometry */

    /// @dev Up when tick >= upper + bufferAbove, down when tick < lower -
    /// bufferBelow. Overlapping negative buffers that make both true are
    /// ambiguous and rejected, as ShiftMath does.
    function _rebalanceDirection(
        EkuboRebalanceConfig memory config,
        EkuboPosition calldata old,
        int32 tick
    ) private pure returns (bool up) {
        up = int256(tick) >= int256(old.tickUpper) + config.bufferTicksAbove;
        bool down =
            int256(tick) < int256(old.tickLower) - config.bufferTicksBelow;
        if (!up && !down) revert TickWithinRange(tick);
        if (up && down) revert AmbiguousTrigger(tick);
        if (tick <= config.cutoffTickLow || tick >= config.cutoffTickHigh) {
            revert TickOutsideCutoff(tick);
        }
    }

    /// @dev ShiftMath's formula on int32 Ekubo ticks, with its fixed-point
    /// and two-cycle guards.
    function _checkShiftTarget(
        EkuboRebalanceConfig memory config,
        EkuboPosition calldata old,
        EkuboPosition calldata target,
        int32 tick,
        bool up
    ) private pure {
        int32 spacing = EkuboPositionLib.tickSpacing(old.poolKey.config);
        int256 width = int256(old.tickUpper) - old.tickLower;
        (int256 upLower, int256 downLower) =
            _shiftLowers(config, tick, spacing, width);
        int256 expectedLower = up ? upLower : downLower;
        if (
            target.tickLower != expectedLower
                || target.tickUpper != expectedLower + width
        ) revert ShiftMismatch(expectedLower, expectedLower + width);
        if (expectedLower == old.tickLower) revert ShiftTargetUnchanged();
        if (
            upLower != downLower
                && (old.tickLower == upLower || old.tickLower == downLower)
        ) revert ShiftTargetTwoCycle();
    }

    function _shiftLowers(
        EkuboRebalanceConfig memory config,
        int32 tick,
        int32 spacing,
        int256 width
    ) private pure returns (int256 upLower, int256 downLower) {
        int256 floor = EkuboPositionLib.floorToSpacing(tick, spacing);
        upLower = floor - int256(config.entryTickSpacesUp) * spacing;
        downLower =
            floor + (int256(config.entryTickSpacesDown) + 1) * spacing - width;
    }

    function _checkPriceBounds(
        EkuboPriceBounds calldata bounds,
        uint256 sqrtRatioX128
    ) private pure {
        if (bounds.minSqrtRatioX128 == 0 && bounds.maxSqrtRatioX128 == 0) {
            return;
        }
        if (bounds.minSqrtRatioX128 > bounds.maxSqrtRatioX128) {
            revert RebalancePriceBoundsMalformed();
        }
        if (
            sqrtRatioX128 < bounds.minSqrtRatioX128
                || sqrtRatioX128 > bounds.maxSqrtRatioX128
        ) revert RebalancePriceOutOfBounds(sqrtRatioX128);
    }

    function _width(
        EkuboPosition memory position
    ) private pure returns (int256) {
        return int256(position.tickUpper) - position.tickLower;
    }

    function _configuredWidth(
        EkuboKey memory key,
        EkuboSettings memory settings
    ) private pure returns (int256) {
        return (int256(uint256(settings.rebalanceConfig.tickSpacesBelow))
                + int256(uint256(settings.rebalanceConfig.tickSpacesAbove))
                + 1) * EkuboPositionLib.tickSpacing(key.position.poolKey.config);
    }

    /* Internal: state */

    function _poolPrice(
        EkuboPosition memory position
    ) private view returns (uint256 sqrtRatioX128, int32 tick) {
        uint96 sqrtRatio;
        (sqrtRatio, tick,) =
            EkuboLib.poolState(core, EkuboLib.poolId(position.poolKey));
        sqrtRatioX128 = EkuboLib.sqrtRatioToFixed(sqrtRatio);
    }

    function _requireOwner(
        EkuboKey calldata key
    ) private view {
        if (factory.admins(address(key.sickle)) != msg.sender) {
            revert NotSickleOwner();
        }
    }

    /// @dev The Sickle holds the NFT and the range has liquidity in Core. A
    /// wrong pool key or range reads zero liquidity.
    function _requireLive(
        EkuboKey memory key
    ) private view {
        address owner = key.position.positions.ownerOf(key.position.tokenId);
        if (owner != address(key.sickle)) revert NotCustodied(owner);
        if (key.position.liquidity() == 0) revert RangeNotLive();
    }

    function _set(
        EkuboKey memory key,
        EkuboSettings memory settings
    ) private {
        if (
            address(key.position.positions) == address(0)
                || key.position.tokenId == 0
        ) revert InvalidPosition();
        _checkRewards(settings);
        _checkRebalance(key, settings);
        _checkExit(settings);
        if (!_anyEnabled(settings)) {
            _clear(key);
            return;
        }
        _requireLive(key);
        bytes32 hash = keyHash(key);
        settingsMap[hash] = settings;
        overridesPrevious[hash] = true;
        emit EkuboSettingsSet(key, settings);
    }

    function _clear(
        EkuboKey memory key
    ) private {
        bytes32 hash = keyHash(key);
        bool hadSettings = _anyEnabled(getSettings(key));
        delete settingsMap[hash];
        overridesPrevious[hash] = true;
        if (hadSettings) emit EkuboSettingsCleared(key);
    }

    function _anyEnabled(
        EkuboSettings memory settings
    ) private pure returns (bool) {
        return settings.autoRebalance || settings.automateRewards
            || settings.autoExit || settings.autoDeposit;
    }

    /* Internal: configuration bounds */

    function _checkRewards(
        EkuboSettings memory settings
    ) private pure {
        RewardBehavior behavior = settings.rewardConfig.rewardBehavior;
        if (settings.automateRewards == (behavior == RewardBehavior.None)) {
            revert InvalidRewardConfig();
        }
        if (
            behavior != RewardBehavior.Harvest
                && settings.rewardConfig.harvestTokenOut != address(0)
        ) revert InvalidRewardConfig();
    }

    function _checkRebalance(
        EkuboKey memory key,
        EkuboSettings memory settings
    ) private pure {
        EkuboRebalanceConfig memory config = settings.rebalanceConfig;
        if (!settings.autoRebalance) {
            EkuboRebalanceConfig memory empty;
            if (keccak256(abi.encode(config)) != keccak256(abi.encode(empty))) {
                revert InvalidRebalanceConfig();
            }
            return;
        }
        // Core pins a stableswap or full-range position to its pool's active
        // range, so there is nothing to rebalance into.
        if (EkuboPositionLib.isStableswap(key.position.poolKey.config)) {
            revert RebalanceNotSupported();
        }
        int256 spacing =
            EkuboPositionLib.tickSpacing(key.position.poolKey.config);
        if (
            config.cutoffTickLow < MIN_TICK
                || config.cutoffTickLow >= config.cutoffTickHigh
                || config.cutoffTickHigh > MAX_TICK
                || _abs(config.bufferTicksBelow) > 2 * MAX_TICK
                || _abs(config.bufferTicksAbove) > 2 * MAX_TICK
                || _abs(config.entryTickSpacesUp) * spacing > 2 * MAX_TICK
                || _abs(config.entryTickSpacesDown) * spacing > 2 * MAX_TICK
                || (!config.shiftEnabled
                    && (config.entryTickSpacesUp != 0
                        || config.entryTickSpacesDown != 0))
                || config.slippageBP > MAX_SLIPPAGE_BP
                || config.priceImpactBP == 0
                || config.priceImpactBP > MAX_PRICE_IMPACT_BP
                || config.dustBP == 0 || config.dustBP > MAX_DUST_BP
                || (config.rewardConfig.rewardBehavior != RewardBehavior.Harvest
                    && config.rewardConfig.harvestTokenOut != address(0))
        ) revert InvalidRebalanceConfig();
        int256 expected = _configuredWidth(key, settings);
        if (expected > 2 * MAX_TICK || _width(key.position) != expected) {
            revert InvalidWidth(_width(key.position), expected);
        }
    }

    function _checkExit(
        EkuboSettings memory settings
    ) private pure {
        EkuboExitConfig memory config = settings.exitConfig;
        if (!settings.autoExit) {
            EkuboExitConfig memory empty;
            if (keccak256(abi.encode(config)) != keccak256(abi.encode(empty))) {
                revert InvalidExitConfig();
            }
            return;
        }
        if (
            config.triggerTickLow >= config.triggerTickHigh
                || config.triggerTickLow < MIN_TICK
                || config.triggerTickHigh > MAX_TICK
                || config.slippageBP > MAX_SLIPPAGE_BP
                || config.priceImpactBP == 0
                || config.priceImpactBP > MAX_PRICE_IMPACT_BP
        ) revert InvalidExitConfig();
    }

    function _abs(
        int32 value
    ) private pure returns (int256) {
        return value < 0 ? -int256(value) : int256(value);
    }
}
