// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {
    StakeDaoCurveVaultConnectorBase
} from "contracts/connectors/stakedao/StakeDaoCurveVaultConnectorBase.sol";
import {
    IStakeDaoAccountant
} from "contracts/interfaces/external/stakedao/IStakeDaoAccountant.sol";
import {
    IStakeDaoProtocolController
} from "contracts/interfaces/external/stakedao/IStakeDaoProtocolController.sol";
import {
    ICurveChildGaugeFactory
} from "contracts/interfaces/external/curve/ICurveChildGaugeFactory.sol";
import {
    ICurveGauge
} from "contracts/interfaces/external/curve/ICurveGauge.sol";

/// @title Farm connector for Stake DAO V2 Curve reward vaults on L2s.
///
/// @notice Stake DAO's L2 deployments run the Ethereum stack unchanged
/// (ProtocolController, Accountant, RewardVault clones, a Safe Locker that is
/// also the gateway), with `CurveStrategyL2` in place of the Ethereum
/// strategy. Vault identity, custody and claiming are the shared base's.
///
/// What differs is where CRV comes from. There is no Minter or
/// GaugeController: a child gauge's own factory (`gauge.factory()`) mints the
/// CRV it has integrated, and `CurveStrategyL2` harvests by having the Locker
/// call `factory.mint(gauge)`. The Ethereum connector cannot be reused because
/// its constructor and its `earned` both read the Ethereum Minter.
///
/// @dev Vault admission adds one check to the base's: the vault's gauge must
/// be a gauge the plan's Curve child gauge factory (or its legacy
/// predecessor) deployed. Both factory addresses are immutable because the
/// connector runs by delegatecall and cannot rely on its own storage.
contract StakeDaoCurveSidechainVaultConnector is
    StakeDaoCurveVaultConnectorBase
{
    error InvalidChildGaugeFactory();
    error DuplicateChildGaugeFactory();

    /// @notice The current Curve child gauge factory and its legacy
    /// predecessor. Stake DAO vaults on these chains stake in gauges from
    /// either.
    address public immutable childGaugeFactory;
    address public immutable legacyChildGaugeFactory;

    /// @dev Resolves the Curve Accountant from the controller and checks the
    /// current child factory mints that Accountant's reward token. The legacy
    /// factory exposes no `crv()`, so only its distinctness is checked.
    constructor(
        IStakeDaoProtocolController protocolController_,
        address childGaugeFactory_,
        address legacyChildGaugeFactory_
    ) StakeDaoCurveVaultConnectorBase(protocolController_) {
        address crv_ = IStakeDaoAccountant(
                _curveAccountant(protocolController_)
            ).REWARD_TOKEN();
        if (
            childGaugeFactory_ == address(0)
                || legacyChildGaugeFactory_ == address(0)
                || ICurveChildGaugeFactory(childGaugeFactory_).crv() != crv_
        ) {
            revert InvalidChildGaugeFactory();
        }
        if (legacyChildGaugeFactory_ == childGaugeFactory_) {
            revert DuplicateChildGaugeFactory();
        }

        childGaugeFactory = childGaugeFactory_;
        legacyChildGaugeFactory = legacyChildGaugeFactory_;
    }

    /// @notice The base's vault lookup, further requiring the gauge to come
    /// from one of the configured child gauge factories.
    function gaugeOf(
        address vault
    ) public view override returns (address gauge) {
        gauge = super.gaugeOf(vault);
        if (gauge != address(0) && factoryOf(gauge) == address(0)) {
            return address(0);
        }
    }

    /// @notice The configured factory that deployed `gauge`, or zero when
    /// neither factory validates it.
    /// @dev `gauge.factory()` is self-reported, so it must be one of the two
    /// pinned factories and that factory must confirm the gauge. Calls are
    /// length-checked staticcalls, so an arbitrary target resolves to zero.
    function factoryOf(
        address gauge
    ) public view returns (address factory) {
        uint256 word = _staticWord(gauge, ICurveGauge.factory.selector);
        if (word == 0 || word > type(uint160).max) return address(0);
        factory = address(uint160(word));
        if (factory != childGaugeFactory && factory != legacyChildGaugeFactory)
        {
            return address(0);
        }

        (bool ok, bytes memory data) = factory.staticcall(
            abi.encodeCall(ICurveChildGaugeFactory.is_valid_gauge, (gauge))
        );
        if (!ok || data.length != 32 || abi.decode(data, (uint256)) != 1) {
            return address(0);
        }
    }

    /// @dev What `factory.mint(gauge)` would pay `locker` without first
    /// checkpointing it: `integrate_fraction(locker) - minted(locker, gauge)`,
    /// as `CurveSidechainGaugeConnector.earned` reads it. `CurveStrategyL2`
    /// mints after `user_checkpoint`, which can only add, so this is a lower
    /// bound, exact when the Locker was checkpointed in the current block.
    /// A view cannot run that checkpoint. Clamped at zero should a factory
    /// ever report more minted than integrated.
    function _harvestableCrv(
        address gauge,
        address locker
    ) internal view override returns (uint256) {
        address factory = factoryOf(gauge);
        if (factory == address(0)) return 0;

        uint256 integrated = ICurveGauge(gauge).integrate_fraction(locker);
        uint256 alreadyMinted =
            ICurveChildGaugeFactory(factory).minted(locker, gauge);
        return integrated > alreadyMinted ? integrated - alreadyMinted : 0;
    }
}
