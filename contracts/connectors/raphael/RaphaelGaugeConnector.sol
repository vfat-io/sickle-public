// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { IFarmConnector, Farm } from "contracts/interfaces/IFarmConnector.sol";
import { IGauge } from "contracts/interfaces/external/aerodrome/IGauge.sol";

/// @notice Farm connector for Raphael's Aerodrome-style V2 gauges. A gauge
/// pulls its own staking token, so the approved token must be that token.
contract RaphaelGaugeConnector is IFarmConnector {
    error InvalidStakingToken();

    function deposit(
        Farm calldata farm,
        address token,
        bytes memory // extraData
    ) external override {
        if (IGauge(farm.stakingContract).stakingToken() != token) {
            revert InvalidStakingToken();
        }
        uint256 amount = IERC20(token).balanceOf(address(this));
        SafeTransferLib.safeApprove(token, farm.stakingContract, amount);
        IGauge(farm.stakingContract).deposit(amount);
    }

    function withdraw(
        Farm calldata farm,
        uint256 amount,
        bytes memory // extraData
    ) external override {
        IGauge(farm.stakingContract).withdraw(amount);
    }

    function claim(
        Farm memory farm,
        bytes memory // extraData
    ) external override {
        IGauge(farm.stakingContract).getReward(address(this));
    }

    function balanceOf(
        Farm calldata farm,
        address user
    ) external view override returns (uint256) {
        return IGauge(farm.stakingContract).balanceOf(user);
    }

    function earned(
        Farm calldata farm,
        address user,
        address[] calldata // rewardTokens
    ) external view override returns (uint256[] memory) {
        uint256[] memory rewards = new uint256[](1);
        rewards[0] = IGauge(farm.stakingContract).earned(user);
        return rewards;
    }

    function isStaked(
        Farm calldata,
        address // user
    ) external pure override returns (bool) {
        return true;
    }
}
