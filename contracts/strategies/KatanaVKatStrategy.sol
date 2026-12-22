// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    IERC20
} from "lib/openzeppelin-contracts/contracts/interfaces/IERC20.sol";
import { BPS_BASIS } from "contracts/base/Constants.sol";
import { FarmStrategyEvents } from "contracts/events/FarmStrategyEvents.sol";
import { Farm } from "contracts/interfaces/IFarmConnector.sol";
import {
    IKatanaVKatConnector
} from "contracts/interfaces/IKatanaVKatConnector.sol";
import {
    IExactTransferLib
} from "contracts/interfaces/libraries/IExactTransferLib.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import {
    StrategyModule,
    SickleFactory,
    Sickle,
    ConnectorRegistry
} from "contracts/modules/StrategyModule.sol";

library KatanaVKatStrategyFees {
    bytes4 constant Harvest = bytes4(keccak256("FarmHarvestFee"));
}

/// @title KatanaVKatStrategy
/// @notice Delta-scoped harvest strategy for Katana vKAT lock NFTs.
/// @dev Each user holds one deterministic Sickle where `KatanaVaultConnector`
/// deposits (and StakingRouter pre-stake executions) keep principal as plain
/// ERC-20 avKAT shares. Calling whole-balance `FarmStrategy.simpleHarvest` or
/// `harvest` with avKAT would tax and sweep pre-existing avKAT principal.
/// This strategy invokes `IKatanaVKatConnector.convert`, measures the Sickle's
/// exact minted avKAT delta, charges `FarmHarvestFee` on that delta via
/// `FeesLib.chargeFee`, and transfers only the net delta to the Sickle owner
/// via `ExactTransferLib.transferERC20ToUser`.
contract KatanaVKatStrategy is StrategyModule, FarmStrategyEvents {
    error ExistingBalanceConsumed(address token);
    error InvalidFarm();
    error TargetNotWhitelisted(address target);
    error ZeroAddress();

    IFeesLib public immutable feesLib;
    IExactTransferLib public immutable exactTransferLib;
    address public immutable strategyAddress;

    constructor(
        SickleFactory factory,
        ConnectorRegistry connectorRegistry_,
        IFeesLib feesLib_,
        IExactTransferLib exactTransferLib_
    ) StrategyModule(factory, connectorRegistry_) {
        if (
            address(feesLib_) == address(0)
                || address(exactTransferLib_) == address(0)
        ) {
            revert ZeroAddress();
        }
        feesLib = feesLib_;
        exactTransferLib = exactTransferLib_;
        strategyAddress = address(this);
    }

    /// @notice Converts Sickle-owned (or newly campaign-claimed) vKAT lock NFTs
    /// into avKAT, charges `FarmHarvestFee` on the minted delta only, and
    /// transfers only the net delta to the Sickle owner.
    /// @param farm Must target the connector's `vKatLockNft`.
    /// @param extraData ABI-encoded `KatanaVKatConvertExtraData`.
    function harvest(
        Farm calldata farm,
        bytes calldata extraData
    ) external {
        Sickle sickle = getSickle(msg.sender);
        address connector = connectorRegistry.connectorOf(farm.stakingContract);
        if (!sickle.registry().isWhitelistedTarget(connector)) {
            revert TargetNotWhitelisted(connector);
        }

        IKatanaVKatConnector vKatConnector = IKatanaVKatConnector(connector);
        address avKat = address(vKatConnector.avKatVault());
        if (
            avKat == address(0)
                || farm.stakingContract != address(vKatConnector.vKatLockNft())
        ) {
            revert InvalidFarm();
        }

        uint256 avKatBefore = IERC20(avKat).balanceOf(address(sickle));

        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = connector;
        data[0] = abi.encodeCall(
            IKatanaVKatConnector.convert, (farm, extraData)
        );
        sickle.multicall(targets, data);

        uint256 avKatAfter = IERC20(avKat).balanceOf(address(sickle));
        if (avKatAfter < avKatBefore) revert ExistingBalanceConsumed(avKat);

        uint256 harvested = avKatAfter - avKatBefore;
        if (harvested > 0) {
            uint256 feeRate = sickle.registry().feeRegistry(
                keccak256(
                    abi.encodePacked(
                        strategyAddress, KatanaVKatStrategyFees.Harvest
                    )
                )
            );
            uint256 expectedFee = harvested * feeRate / BPS_BASIS;
            uint256 expectedNet = harvested - expectedFee;

            targets[0] = address(feesLib);
            data[0] = abi.encodeCall(
                IFeesLib.chargeFee,
                (
                    strategyAddress,
                    KatanaVKatStrategyFees.Harvest,
                    avKat,
                    harvested
                )
            );
            sickle.multicall(targets, data);

            uint256 avKatAfterFee = IERC20(avKat).balanceOf(address(sickle));
            if (avKatAfterFee < avKatBefore + expectedNet) {
                revert ExistingBalanceConsumed(avKat);
            }

            if (expectedNet > 0) {
                targets[0] = address(exactTransferLib);
                data[0] = abi.encodeCall(
                    IExactTransferLib.transferERC20ToUser, (avKat, expectedNet)
                );
                sickle.multicall(targets, data);
            }

            if (IERC20(avKat).balanceOf(address(sickle)) < avKatBefore) {
                revert ExistingBalanceConsumed(avKat);
            }
        }

        emit SickleHarvested(sickle, farm.stakingContract, farm.poolIndex);
    }
}
