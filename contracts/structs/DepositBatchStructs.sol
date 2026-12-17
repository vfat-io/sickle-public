// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    DepositParams, Farm, HarvestParams, WithdrawParams,
    SimpleHarvestParams, SimpleWithdrawParams
} from "contracts/structs/FarmStrategyStructs.sol";
import {
    PositionSettings
} from "contracts/structs/PositionSettingsStructs.sol";
import {
    NftDeposit,
    NftIncrease,
    NftHarvest,
    NftPosition,
    NftWithdraw,
    NftRebalance
} from "contracts/structs/NftFarmStrategyStructs.sol";
import { NftSettings } from "contracts/structs/NftSettingsStructs.sol";
import {
    EkuboIncrease,
    EkuboPosition,
    EkuboHarvest,
    EkuboWithdraw,
    EkuboRebalance
} from "contracts/structs/EkuboStructs.sol";
import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";
import {
    BinDeposit,
    BinIncrease,
    BinPosition,
    BinHarvest,
    BinWithdraw,
    BinRebalance
} from "contracts/structs/BinFarmStrategyStructs.sol";
import { BinSettings } from "contracts/structs/BinSettingsStructs.sol";
import { MetricIncrease, MetricWithdraw, MetricMove }
    from "contracts/structs/MetricStrategyStructs.sol";

struct FarmDepositLeg {
    DepositParams params;
    PositionSettings settings;
    address[] sweepTokens;
}

struct NftDepositLeg {
    bool erc6909;
    NftDeposit params;
    NftSettings settings;
    address[] sweepTokens;
}

struct EkuboDepositLeg {
    EkuboIncrease params;
    EkuboSettings settings;
    address[] sweepTokens;
}

struct BinDepositLeg {
    BinDeposit params;
    BinSettings settings;
    uint256[] expectedBinIds;
    address[] sweepTokens;
}

struct DepositLegs {
    FarmDepositLeg[] farms;
    NftDepositLeg[] nfts;
    EkuboDepositLeg[] ekubo;
    BinDepositLeg[] bins;
    MetricIncrease[] metrics;
}

struct FarmIncreaseLeg {
    DepositParams params;
    address[] sweepTokens;
}

struct NftIncreaseLeg {
    bool erc6909;
    NftPosition position;
    NftHarvest harvest;
    NftIncrease params;
    bool inPlace;
    address[] sweepTokens;
}

struct EkuboIncreaseLeg {
    EkuboPosition position;
    EkuboIncrease params;
    address[] sweepTokens;
}

struct BinIncreaseLeg {
    BinPosition position;
    BinIncrease params;
    uint256[] expectedBinIds;
    address[] sweepTokens;
}

struct IncreaseLegs {
    FarmIncreaseLeg[] farms;
    NftIncreaseLeg[] nfts;
    EkuboIncreaseLeg[] ekubo;
    BinIncreaseLeg[] bins;
    MetricIncrease[] metrics;
}

struct FarmExitLeg {
    Farm farm;
    HarvestParams harvestParams;
    address[] harvestSweepTokens;
    WithdrawParams withdrawParams;
    address[] withdrawSweepTokens;
}

struct SimpleFarmExitLeg {
    Farm farm;
    SimpleHarvestParams harvestParams;
    SimpleWithdrawParams withdrawParams;
}

struct NftExitLeg {
    NftPosition position;
    NftHarvest harvestParams;
    NftWithdraw withdrawParams;
    address[] sweepTokens;
}

struct BinExitLeg {
    BinPosition position;
    uint256[] ids;
    uint256[] amounts;
    BinHarvest harvestParams;
    BinWithdraw withdrawParams;
    address[] sweepTokens;
}

struct EkuboExitLeg {
    EkuboPosition position;
    EkuboHarvest harvestParams;
    EkuboWithdraw withdrawParams;
    address[] sweepTokens;
}

struct ExitLegs {
    FarmExitLeg[] farms;
    SimpleFarmExitLeg[] simpleFarms;
    NftExitLeg[] nfts;
    NftExitLeg[] erc6909;
    BinExitLeg[] bins;
    EkuboExitLeg[] ekubo;
    MetricWithdraw[] metrics;
}

struct NftRebalanceLeg {
    NftRebalance params;
    address[] sweepTokens;
}

struct BinRebalanceLeg {
    BinRebalance params;
    uint256[] newBinIds;
    address[] sweepTokens;
}

struct EkuboRebalanceLeg {
    EkuboRebalance params;
    address[] sweepTokens;
}

struct RebalanceLegs {
    NftRebalanceLeg[] nfts;
    NftRebalanceLeg[] erc6909;
    BinRebalanceLeg[] bins;
    EkuboRebalanceLeg[] ekubo;
    MetricMove[] metrics;
}
