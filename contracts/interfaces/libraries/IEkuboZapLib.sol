// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { EkuboZapIn, EkuboZapOut } from "contracts/structs/EkuboStructs.sol";

interface IEkuboZapLib {
    function zapIn(
        EkuboZapIn memory zap
    ) external payable;

    function zapOut(
        EkuboZapOut memory zap
    ) external;
}
