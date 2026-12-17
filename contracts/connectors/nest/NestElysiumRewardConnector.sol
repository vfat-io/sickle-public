// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { IFarmConnector, Farm } from "contracts/interfaces/IFarmConnector.sol";

interface INestElysiumDistributor {
    function claim(
        address[] calldata tokens,
        uint256[] calldata totals,
        uint256[] calldata deadlines,
        bytes32[] calldata identifiers,
        bytes[] calldata signatures
    ) external returns (uint256[] memory);
}

struct NestElysiumClaim {
    uint256 total;
    uint256 deadline;
    bytes32 identifier;
    bytes signature;
}

/// @notice Redeems the distributor's account-wide NEST authorization as the
/// Sickle.
contract NestElysiumRewardConnector is IFarmConnector {
    error InvalidNestElysiumClaim();
    error NoNestElysiumFarmBalance();

    INestElysiumDistributor public immutable distributor;
    address public immutable rewardToken;

    constructor(
        INestElysiumDistributor distributor_,
        address rewardToken_
    ) {
        distributor = distributor_;
        rewardToken = rewardToken_;
    }

    function claim(
        Farm calldata farm,
        bytes calldata extraData
    ) external {
        if (farm.stakingContract != address(distributor) || farm.poolIndex != 0)
        {
            revert InvalidNestElysiumClaim();
        }
        NestElysiumClaim memory authorization =
            abi.decode(extraData, (NestElysiumClaim));
        address[] memory tokens = new address[](1);
        uint256[] memory totals = new uint256[](1);
        uint256[] memory deadlines = new uint256[](1);
        bytes32[] memory identifiers = new bytes32[](1);
        bytes[] memory signatures = new bytes[](1);
        tokens[0] = rewardToken;
        totals[0] = authorization.total;
        deadlines[0] = authorization.deadline;
        identifiers[0] = authorization.identifier;
        signatures[0] = authorization.signature;
        distributor.claim(tokens, totals, deadlines, identifiers, signatures);
    }

    function deposit(
        Farm calldata,
        address,
        bytes calldata
    ) external pure {
        revert NoNestElysiumFarmBalance();
    }

    function withdraw(
        Farm calldata,
        uint256,
        bytes calldata
    ) external pure {
        revert NoNestElysiumFarmBalance();
    }

    function balanceOf(
        Farm calldata,
        address
    ) external pure returns (uint256) {
        return 0;
    }

    function earned(
        Farm calldata,
        address,
        address[] calldata tokens
    ) external pure returns (uint256[] memory) {
        return new uint256[](tokens.length);
    }

    function isStaked(
        Farm calldata,
        address
    ) external pure returns (bool) {
        return false;
    }
}
