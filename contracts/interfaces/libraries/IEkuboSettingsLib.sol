// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { EkuboPosition } from "contracts/structs/EkuboStructs.sol";
import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";

interface IEkuboSettingsLib {
    function setAfterDeposit(
        EkuboPosition calldata position,
        EkuboSettings calldata settings
    ) external;
    function clearAfterExit(
        EkuboPosition calldata position
    ) external;
    function transferAfterRebalance(
        EkuboPosition calldata from,
        EkuboPosition calldata to
    ) external;
}
