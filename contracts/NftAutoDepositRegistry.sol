// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle, SickleFactory } from "contracts/SickleFactory.sol";
import { Automation } from "contracts/Automation.sol";
import { INftDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import {
    DepositBudget,
    NftDepositTarget
} from "contracts/structs/AutoDepositOrderStructs.sol";

import { NftSettings } from "contracts/structs/NftSettingsStructs.sol";

import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EntryBounds } from "contracts/structs/AutoDepositStructs.sol";
import {
    IUniswapV3Pool
} from "contracts/interfaces/external/uniswap/IUniswapV3Pool.sol";

import { NftDeposit } from "contracts/structs/NftFarmStrategyStructs.sol";

import {
    NftAddLiquidity,
    NftPoolInfo,
    NftPoolKey
} from "contracts/structs/NftLiquidityStructs.sol";

import {
    INftLiquidityConnector
} from "contracts/interfaces/INftLiquidityConnector.sol";
import {
    IErc6909LiquidityConnector
} from "contracts/interfaces/IErc6909LiquidityConnector.sol";
import {
    IFablesLedger
} from "contracts/interfaces/external/fables/IFablesLedger.sol";

import { AutoDepositRegistryBase } from "contracts/AutoDepositRegistryBase.sol";

/// @notice Owner-fixed budgets, targets and automation settings.
contract NftAutoDepositRegistry is AutoDepositRegistryBase {
    mapping(uint256 => NftDepositTarget) private nftTargets;
    mapping(uint256 => NftSettings) private nftConfigs;
    constructor(
        SickleFactory factory_,
        Automation automation_,
        ConnectorRegistry connectors_
    ) AutoDepositRegistryBase(factory_, automation_, connectors_) { }
    event OrderCreated(
        uint256 indexed id,
        address indexed owner,
        Sickle indexed sickle,
        bytes4 selector,
        uint64 deadline,
        DepositBudget budget,
        NftDepositTarget target,
        NftSettings settings
    );

    function createOrder(
        DepositBudget calldata budget,
        NftDepositTarget calldata target,
        NftSettings calldata settings,
        uint64 deadline
    ) external returns (uint256 id) {
        if (
            address(target.nft) == address(0)
                || target.tickLower >= target.tickUpper
                || target.tickLower < -887_272 || target.tickUpper > 887_272
                || budget.bounds.trigger < -887_272
                || budget.bounds.trigger > 887_272
                || (address(settings.pool) == address(0)
                    && settings.poolId == bytes32(0))
        ) revert InvalidOrder();
        id = _createOrder(
            INftDeposit.depositFor.selector, deadline, budget, 1, true
        );
        nftTargets[id] = target;
        nftConfigs[id] = settings;
        emit OrderCreated(
            id,
            msg.sender,
            orders[id].sickle,
            orders[id].selector,
            deadline,
            budget,
            target,
            settings
        );
    }

    function getNftTarget(
        uint256 id
    ) external view returns (NftDepositTarget memory) {
        return nftTargets[id];
    }

    function getNftSettings(
        uint256 id
    ) external view returns (NftSettings memory) {
        return nftConfigs[id];
    }

    function beforeDeposit(
        Sickle sickle,
        uint256 id,
        NftDeposit calldata p,
        bool erc6909
    )
        external
        returns (
            uint256 outputBefore,
            NftSettings memory settings,
            address[] memory sweeps
        )
    {
        _consume(
            sickle,
            id,
            INftDeposit.depositFor.selector,
            p.increase.tokensIn,
            p.increase.amountsIn
        );
        NftDepositTarget storage t = nftTargets[id];
        _checkTarget(id, p, erc6909);
        // An unissued range has no shares and may have no position metadata.
        if (
            erc6909
                && IFablesLedger(address(t.nft))
                        .balanceOf(
                            address(sickle), budgets[id].bounds.receiptId
                        ) != 0
        ) {
            (,, uint128 liquidity) = IErc6909LiquidityConnector(
                    connectorRegistry.connectorOf(address(t.nft))
                )
                .positionLiquidityOf(
                    address(t.nft),
                    address(sickle),
                    budgets[id].bounds.receiptId
                );
            outputBefore = liquidity;
        }
        settings = nftConfigs[id];
        sweeps = budgets[id].sweepTokens;
    }

    function _checkTarget(
        uint256 id,
        NftDeposit calldata p,
        bool erc6909
    ) private view {
        NftDepositTarget storage t = nftTargets[id];
        _farm(p.farm, t.farm);
        NftAddLiquidity calldata add = p.increase.zap.addLiquidityParams;
        NftPoolInfo memory info = _nftPool(id);
        if (
            p.nft != t.nft || add.nft != t.nft || add.tickLower != t.tickLower
                || add.tickUpper != t.tickUpper
                || keccak256(p.increase.extraData) != keccak256(t.farmData)
                || ((budgets[id].bounds.receiptId != 0) != erc6909)
        ) revert InvalidEntry();
        _checkTrigger(info.tick, budgets[id].bounds);
    }

    function afterDeposit(
        uint256 id,
        uint256 outputBefore,
        uint256 resultId,
        bool erc6909
    ) external {
        Order storage o = _executing(id);
        _nftOutput(id, o, outputBefore, resultId, erc6909);
        _settle(id, o, resultId);
    }

    function _nftOutput(
        uint256 orderId,
        Order storage o,
        uint256 outputBefore,
        uint256 id,
        bool erc6909
    ) private view {
        NftDepositTarget storage t = nftTargets[orderId];
        EntryBounds storage bounds = budgets[orderId].bounds;
        if (bounds.receiptId != 0 && id != bounds.receiptId) {
            revert InvalidEntry();
        }
        INftLiquidityConnector c = INftLiquidityConnector(
            connectorRegistry.connectorOf(address(t.nft))
        );
        {
            (int24 lower, int24 upper, uint128 liquidity) = erc6909
                ? IErc6909LiquidityConnector(address(c))
                    .positionLiquidityOf(address(t.nft), address(o.sickle), id)
                : c.positionLiquidity(address(t.nft), id);
            if (lower != t.tickLower || upper != t.tickUpper) {
                revert InvalidEntry();
            }
            _checkEntryOutput(outputBefore, liquidity, bounds);
        }
        NftSettings storage config = nftConfigs[orderId];
        NftPoolKey memory key = c.positionPoolKey(
            config.poolId == bytes32(0)
                ? IUniswapV3Pool(address(config.pool)).factory()
                : address(0),
            address(t.nft),
            id
        );
        if (config.poolId == bytes32(0)
                ? key.poolAddress != address(config.pool)
                : key.poolId != config.poolId) revert InvalidEntry();
    }

    function _nftPool(
        uint256 id
    ) private view returns (NftPoolInfo memory) {
        NftSettings storage config = nftConfigs[id];
        return INftLiquidityConnector(
                connectorRegistry.connectorOf(address(nftTargets[id].nft))
            ).poolInfo(address(config.pool), config.poolId);
    }
}
