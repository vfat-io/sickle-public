// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { FarmStrategy } from "contracts/strategies/FarmStrategy.sol";
import { NftFarmStrategy } from "contracts/strategies/NftFarmStrategy.sol";
import { EkuboFarmStrategy } from "contracts/strategies/EkuboFarmStrategy.sol";
import { BinFarmStrategy } from "contracts/strategies/BinFarmStrategy.sol";
import { MetricStrategy } from "contracts/strategies/MetricStrategy.sol";
import { MetricManagedStrategy } from "contracts/strategies/MetricManagedStrategy.sol";
import { DelegateModule } from "contracts/modules/DelegateModule.sol";
import {
    StrategyModule, SickleFactory, ConnectorRegistry
} from "contracts/modules/StrategyModule.sol";
import { StrategyBatchBindings } from "contracts/structs/StrategyBatchStructs.sol";
import {
    DepositLegs, IncreaseLegs, FarmDepositLeg, NftDepositLeg, EkuboDepositLeg,
    BinDepositLeg, FarmIncreaseLeg, NftIncreaseLeg, EkuboIncreaseLeg, BinIncreaseLeg,
    ExitLegs, FarmExitLeg, SimpleFarmExitLeg, NftExitLeg, BinExitLeg, EkuboExitLeg,
    RebalanceLegs, NftRebalanceLeg, BinRebalanceLeg, EkuboRebalanceLeg
} from "contracts/structs/DepositBatchStructs.sol";

/// @notice Batch typed owner actions through the canonical family strategies.
contract FarmBatchStrategy is DelegateModule {
    SickleFactory public immutable factory;
    ConnectorRegistry public immutable connectorRegistry;
    address public immutable farmStrategy;
    address public immutable nftFarmStrategy;
    address public immutable erc6909FarmStrategy;
    address public immutable ekuboFarmStrategy;
    address public immutable binFarmStrategy;
    address public immutable metricStrategy;

    error InvalidConfiguration();
    error EmptyBatch();
    error IncorrectBatchValue();
    error FamilyUnavailable();
    error SickleNotDeployed();

    constructor(StrategyBatchBindings memory bindings) {
        address[6] memory families = [
            bindings.farm, bindings.nft, bindings.erc6909, bindings.ekubo, bindings.bin, bindings.metric
        ];
        SickleFactory selectedFactory;
        ConnectorRegistry selectedRegistry;
        for (uint256 i; i < families.length; ++i) {
            if (families[i] == address(0)) continue;
            StrategyModule strategy = StrategyModule(families[i]);
            SickleFactory familyFactory = strategy.factory();
            ConnectorRegistry familyRegistry = strategy.connectorRegistry();
            if (address(selectedFactory) == address(0)) {
                selectedFactory = familyFactory;
                selectedRegistry = familyRegistry;
            } else if (
                familyFactory != selectedFactory || familyRegistry != selectedRegistry
            ) revert InvalidConfiguration();
        }
        if (address(selectedFactory) == address(0)) revert InvalidConfiguration();

        factory = selectedFactory;
        connectorRegistry = selectedRegistry;
        farmStrategy = bindings.farm;
        nftFarmStrategy = bindings.nft;
        erc6909FarmStrategy = bindings.erc6909;
        ekuboFarmStrategy = bindings.ekubo;
        binFarmStrategy = bindings.bin;
        metricStrategy = bindings.metric;
    }

    modifier checkBatch(uint256 count) {
        if (count == 0) revert EmptyBatch();
        uint256 expectedBalance = address(this).balance - msg.value;
        _;
        if (address(this).balance != expectedBalance) revert IncorrectBatchValue();
    }

    function deposit(
        DepositLegs calldata legs, address approved, bytes32 referralCode
    ) external payable checkBatch(
        legs.farms.length + legs.nfts.length + legs.ekubo.length + legs.bins.length
            + legs.metrics.length
    ) {
        for (uint256 i; i < legs.farms.length; ++i) {
            FarmDepositLeg calldata leg = legs.farms[i];
            _run(farmStrategy, abi.encodeCall(FarmStrategy.deposit,
                (leg.params, leg.settings, leg.sweepTokens, approved, referralCode)));
        }
        for (uint256 i; i < legs.nfts.length; ++i) {
            NftDepositLeg calldata leg = legs.nfts[i];
            _run(leg.erc6909 ? erc6909FarmStrategy : nftFarmStrategy,
                abi.encodeCall(NftFarmStrategy.deposit,
                    (leg.params, leg.settings, leg.sweepTokens, approved, referralCode)));
        }
        for (uint256 i; i < legs.ekubo.length; ++i) {
            EkuboDepositLeg calldata leg = legs.ekubo[i];
            _run(ekuboFarmStrategy, abi.encodeCall(EkuboFarmStrategy.deposit,
                (leg.params, leg.settings, leg.sweepTokens, approved, referralCode)));
        }
        for (uint256 i; i < legs.bins.length; ++i) {
            BinDepositLeg calldata leg = legs.bins[i];
            _run(binFarmStrategy, abi.encodeCall(BinFarmStrategy.deposit,
                (leg.params, leg.settings, leg.expectedBinIds, leg.sweepTokens, approved, referralCode)));
        }
        for (uint256 i; i < legs.metrics.length; ++i) {
            _run(metricStrategy, abi.encodeCall(MetricStrategy.deposit, (legs.metrics[i], approved, referralCode)));
        }
    }

    function increase(
        IncreaseLegs calldata legs
    ) external payable checkBatch(
        legs.farms.length + legs.nfts.length + legs.ekubo.length + legs.bins.length
            + legs.metrics.length
    ) {
        for (uint256 i; i < legs.farms.length; ++i) {
            FarmIncreaseLeg calldata leg = legs.farms[i];
            _run(farmStrategy, abi.encodeCall(FarmStrategy.increase, (leg.params, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.nfts.length; ++i) {
            NftIncreaseLeg calldata leg = legs.nfts[i];
            _run(leg.erc6909 ? erc6909FarmStrategy : nftFarmStrategy,
                abi.encodeCall(NftFarmStrategy.increase,
                    (leg.position, leg.harvest, leg.params, leg.inPlace, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.ekubo.length; ++i) {
            EkuboIncreaseLeg calldata leg = legs.ekubo[i];
            _run(ekuboFarmStrategy, abi.encodeCall(EkuboFarmStrategy.increase,
                (leg.position, leg.params, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.bins.length; ++i) {
            BinIncreaseLeg calldata leg = legs.bins[i];
            _run(binFarmStrategy, abi.encodeCall(BinFarmStrategy.increase,
                (leg.position, leg.params, leg.expectedBinIds, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.metrics.length; ++i) {
            _run(metricStrategy, abi.encodeCall(MetricStrategy.increase, (legs.metrics[i])));
        }
    }

    function exit(ExitLegs calldata legs) external {
        _checkOwnerBatch(
            legs.farms.length + legs.simpleFarms.length + legs.nfts.length
                + legs.erc6909.length + legs.bins.length + legs.ekubo.length + legs.metrics.length
        );

        for (uint256 i; i < legs.farms.length; ++i) {
            FarmExitLeg calldata leg = legs.farms[i];
            _run(farmStrategy, abi.encodeCall(FarmStrategy.exit,
                (leg.farm, leg.harvestParams, leg.harvestSweepTokens,
                    leg.withdrawParams, leg.withdrawSweepTokens)));
        }
        for (uint256 i; i < legs.simpleFarms.length; ++i) {
            SimpleFarmExitLeg calldata leg = legs.simpleFarms[i];
            _run(farmStrategy, abi.encodeCall(FarmStrategy.simpleExit,
                (leg.farm, leg.harvestParams, leg.withdrawParams)));
        }
        _exitNfts(nftFarmStrategy, legs.nfts);
        _exitNfts(erc6909FarmStrategy, legs.erc6909);
        for (uint256 i; i < legs.bins.length; ++i) {
            BinExitLeg calldata leg = legs.bins[i];
            _run(binFarmStrategy, abi.encodeCall(BinFarmStrategy.exit,
                (leg.position, leg.ids, leg.amounts, leg.harvestParams,
                    leg.withdrawParams, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.ekubo.length; ++i) {
            EkuboExitLeg calldata leg = legs.ekubo[i];
            _run(ekuboFarmStrategy, abi.encodeCall(EkuboFarmStrategy.exit,
                (leg.position, leg.harvestParams, leg.withdrawParams, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.metrics.length; ++i) {
            _run(metricStrategy, abi.encodeCall(MetricStrategy.exit, (legs.metrics[i])));
        }
    }

    function _exitNfts(address strategy, NftExitLeg[] calldata legs) private {
        for (uint256 i; i < legs.length; ++i) {
            NftExitLeg calldata leg = legs[i];
            _run(strategy, abi.encodeCall(NftFarmStrategy.exit,
                (leg.position, leg.harvestParams, leg.withdrawParams, leg.sweepTokens)));
        }
    }

    function rebalance(RebalanceLegs calldata legs) external {
        _checkOwnerBatch(
            legs.nfts.length + legs.erc6909.length + legs.bins.length + legs.ekubo.length + legs.metrics.length
        );
        _rebalanceNfts(nftFarmStrategy, legs.nfts);
        _rebalanceNfts(erc6909FarmStrategy, legs.erc6909);
        for (uint256 i; i < legs.bins.length; ++i) {
            BinRebalanceLeg calldata leg = legs.bins[i];
            _run(binFarmStrategy, abi.encodeCall(BinFarmStrategy.rebalance,
                (leg.params, leg.newBinIds, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.ekubo.length; ++i) {
            EkuboRebalanceLeg calldata leg = legs.ekubo[i];
            _run(ekuboFarmStrategy, abi.encodeCall(EkuboFarmStrategy.rebalance,
                (leg.params, leg.sweepTokens)));
        }
        for (uint256 i; i < legs.metrics.length; ++i) {
            _run(metricStrategy, abi.encodeCall(MetricManagedStrategy.rebalance, (legs.metrics[i])));
        }
    }

    function _rebalanceNfts(address strategy, NftRebalanceLeg[] calldata legs) private {
        for (uint256 i; i < legs.length; ++i) {
            NftRebalanceLeg calldata leg = legs[i];
            _run(strategy, abi.encodeCall(NftFarmStrategy.rebalance,
                (leg.params, leg.sweepTokens)));
        }
    }

    function _checkOwnerBatch(uint256 count) private view {
        if (count == 0) revert EmptyBatch();
        if (factory.sickles(msg.sender) == address(0)) revert SickleNotDeployed();
    }

    function _run(address strategy, bytes memory data) private {
        if (strategy == address(0)) revert FamilyUnavailable();
        _delegateTo(strategy, data);
    }
}
