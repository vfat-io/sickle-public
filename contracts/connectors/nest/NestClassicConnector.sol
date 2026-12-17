// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { ICustomConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { IFarmConnector, Farm } from "contracts/interfaces/IFarmConnector.sol";
import { ICLPool } from "contracts/interfaces/external/aerodrome/ICLPool.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";
import { NestRouterConnector } from "./NestRouterConnector.sol";

interface INestClassicFactory {
    function isPair(
        address candidate
    ) external view returns (bool);
}

/// @notice Classic LP shares stay in the Sickle and earn fees at the pair.
/// @dev Factory membership serves the dynamic connector lookup and also checks
/// every farm operation that uses a caller-supplied staking contract.
contract NestClassicConnector is
    NestRouterConnector,
    IFarmConnector,
    ICustomConnectorRegistry
{
    error InvalidNestClassicFarm();

    INestClassicFactory public immutable pairFactory;
    address private immutable self = address(this);

    constructor(
        INestClassicFactory pairFactory_
    ) {
        pairFactory = pairFactory_;
    }

    function connectorOf(
        address target
    ) external view returns (address) {
        return pairFactory.isPair(target) ? self : address(0);
    }

    function deposit(
        Farm calldata farm,
        address token,
        bytes memory
    ) external view {
        _pair(farm);
        if (token != farm.stakingContract) revert InvalidNestClassicFarm();
    }

    function withdraw(
        Farm calldata farm,
        uint256,
        bytes memory
    ) external view {
        _pair(farm);
    }

    function claim(
        Farm calldata farm,
        bytes memory
    ) external {
        _pair(farm).claimFees();
    }

    function balanceOf(
        Farm calldata farm,
        address user
    ) external view returns (uint256) {
        return IERC20(address(_pair(farm))).balanceOf(user);
    }

    function earned(
        Farm calldata farm,
        address user,
        address[] calldata rewardTokens
    ) external view returns (uint256[] memory rewards) {
        ICLPool pair = _pair(farm);
        address token0 = pair.token0();
        address token1 = pair.token1();
        uint256 shares = IERC20(address(pair)).balanceOf(user);
        uint256 amount0 = pair.claimable0(user);
        uint256 amount1 = pair.claimable1(user);
        if (shares != 0) {
            amount0 += Math.mulDiv(
                shares, pair.index0() - pair.supplyIndex0(user), 1e18
            );
            amount1 += Math.mulDiv(
                shares, pair.index1() - pair.supplyIndex1(user), 1e18
            );
        }
        rewards = new uint256[](rewardTokens.length);
        for (uint256 i; i < rewardTokens.length; ++i) {
            if (rewardTokens[i] == token0) rewards[i] = amount0;
            if (rewardTokens[i] == token1) rewards[i] = amount1;
        }
    }

    function isStaked(
        Farm calldata,
        address
    ) external pure returns (bool) {
        return false;
    }

    function _pair(
        Farm calldata farm
    ) private view returns (ICLPool) {
        if (farm.poolIndex != 0 || !pairFactory.isPair(farm.stakingContract)) {
            revert InvalidNestClassicFarm();
        }
        return ICLPool(farm.stakingContract);
    }
}
