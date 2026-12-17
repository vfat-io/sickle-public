// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { Farm } from "contracts/interfaces/IFarmConnector.sol";
import {
    StakeDaoClaimExtraData,
    StakeDaoCurveVaultConnectorBase
} from "contracts/connectors/stakedao/StakeDaoCurveVaultConnectorBase.sol";
import {
    IStakeDaoRewardVault
} from "contracts/interfaces/external/stakedao/IStakeDaoRewardVault.sol";
import {
    IStakeDaoAccountant,
    StakeDaoVaultData,
    StakeDaoAccountData
} from "contracts/interfaces/external/stakedao/IStakeDaoAccountant.sol";
import {
    IStakeDaoProtocolController
} from "contracts/interfaces/external/stakedao/IStakeDaoProtocolController.sol";
import {
    ICurveMinter
} from "contracts/interfaces/external/curve/ICurveMinter.sol";
import {
    CurveCrvRewards
} from "contracts/connectors/curve/CurveCrvRewards.sol";

/// @title Farm connector for Stake DAO V2 Curve reward vaults on Ethereum.
///
/// @notice Vault identity, custody and claiming come from
/// `StakeDaoCurveVaultConnectorBase`, shared with the L2 connector. On
/// Ethereum the CRV a harvest mints comes from the Curve Minter, priced
/// through the GaugeController.
///
/// @dev `earned` and its two helpers below are the base's arithmetic, kept
/// verbatim here so this contract still compiles to the runtime deployed on
/// Ethereum: routing the CRV read through the base's `_harvestableCrv` hook
/// adds a call frame, which would change the bytecode and flag the live
/// deployment for replacement.
contract StakeDaoCurveVaultConnector is StakeDaoCurveVaultConnectorBase {
    error InvalidMinter();

    /// @notice The Curve Minter and GaugeController used to price what a
    /// harvest would mint.
    address public immutable minter;
    address public immutable gaugeController;

    /// @dev Resolves the Curve Accountant from the controller and checks the
    /// Minter emits that Accountant's reward token.
    constructor(
        IStakeDaoProtocolController protocolController_,
        address minter_
    ) StakeDaoCurveVaultConnectorBase(protocolController_) {
        address crv_ = IStakeDaoAccountant(
                _curveAccountant(protocolController_)
            ).REWARD_TOKEN();
        if (minter_ == address(0) || ICurveMinter(minter_).token() != crv_) {
            revert InvalidMinter();
        }

        minter = minter_;
        gaugeController = ICurveMinter(minter_).controller();
    }

    /// @notice What `claim` with the default (harvesting) extraData pays.
    /// @dev See the base. The harvested amount is the CRV the Locker can mint
    /// from the gauge, read through `CurveCrvRewards`, which is exact while
    /// the GaugeController is checkpointed and a lower bound past that.
    function earned(
        Farm calldata farm,
        address user,
        address[] calldata rewardTokens
    ) external view override returns (uint256[] memory rewards) {
        address vault = farm.stakingContract;
        address gauge = _requireGauge(vault);

        rewards = new uint256[](rewardTokens.length);
        for (uint256 i; i < rewardTokens.length; i++) {
            address token = rewardTokens[i];
            if (token == crv) {
                rewards[i] = _minterClaimableCrv(vault, gauge, user);
            } else if (IStakeDaoRewardVault(vault).isRewardToken(token)) {
                rewards[i] = IStakeDaoRewardVault(vault).earned(user, token);
            }
        }
    }

    /// @dev The base's `_harvestableCrv` hook. Only base code paths reach it;
    /// this contract's own `earned` reads the Minter inline.
    function _harvestableCrv(
        address gauge,
        address locker
    ) internal view override returns (uint256) {
        return CurveCrvRewards.claimable(
            gauge, locker, gaugeController, minter, crv
        );
    }

    /// @dev The base's `_claimableCrv`, verbatim.
    function _minterClaimableCrv(
        address vault,
        address gauge,
        address user
    ) private view returns (uint256) {
        (uint256 integral, uint256 harvesterFee) =
            _minterIntegralAfterHarvest(vault, gauge);

        StakeDaoAccountData memory account = accountant.accounts(vault, user);
        uint256 claimable = account.pendingRewards;
        if (integral > account.integral) {
            claimable += (integral - account.integral) * account.balance
                / accountant.SCALING_FACTOR();
        }

        return claimable == 0 ? 0 : claimable + harvesterFee;
    }

    /// @dev The base's `_integralAfterHarvest`, with the `_harvestableCrv`
    /// read inlined.
    function _minterIntegralAfterHarvest(
        address vault,
        address gauge
    ) private view returns (uint256 integral, uint256 harvesterFee) {
        StakeDaoVaultData memory data = accountant.vaults(vault);
        integral = data.integral;

        uint256 harvested = CurveCrvRewards.claimable(
            gauge,
            protocolController.locker(PROTOCOL_ID),
            gaugeController,
            minter,
            crv
        );

        uint256 reserved = uint256(data.reservedProtocolFee)
            + data.reservedHarvestFee + data.netCredited;
        if (
            harvested == 0 || harvested < data.totalAmount
                || harvested < reserved
        ) {
            return (integral, 0);
        }

        harvesterFee = data.reservedHarvestFee;

        uint256 newRewards = harvested - reserved;
        if (newRewards == 0 || data.supply == 0) {
            return (integral, harvesterFee);
        }

        uint256 newHarvesterFee =
            newRewards * accountant.getHarvestFeePercent() / 1e18;
        harvesterFee += newHarvesterFee;

        if (harvested > data.feeSubjectAmount) {
            newRewards -= (harvested - data.feeSubjectAmount)
                * accountant.getProtocolFeePercent() / 1e18;
        }

        integral += (newRewards - newHarvesterFee) * accountant.SCALING_FACTOR()
            / data.supply;
    }
}
