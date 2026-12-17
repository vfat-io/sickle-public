// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;
import { Sickle } from "contracts/Sickle.sol";
import { DepositParams } from "contracts/structs/FarmStrategyStructs.sol";
import { NftDeposit } from "contracts/structs/NftFarmStrategyStructs.sol";

import { BinDeposit } from "contracts/structs/BinFarmStrategyStructs.sol";
import { EkuboIncrease } from "contracts/structs/EkuboStructs.sol";
import {
    BalancerDepositParams
} from "contracts/structs/BalancerStrategyStructs.sol";
import { MetricIncrease } from "contracts/structs/MetricStrategyStructs.sol";

interface IFarmDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        DepositParams calldata params
    ) external;
}

interface INftDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        NftDeposit calldata params
    ) external;
}

interface IBinDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        BinDeposit calldata params,
        uint256[] calldata expectedBinIds
    ) external;
}

interface IEkuboDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        EkuboIncrease calldata params
    ) external;
}

interface IBalancerDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        BalancerDepositParams calldata params
    ) external;
}

interface IMetricDeposit {
    function depositFor(
        Sickle sickle,
        uint256 id,
        MetricIncrease calldata params
    ) external;
}
