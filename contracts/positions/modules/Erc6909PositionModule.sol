// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { INftZapLib } from "contracts/interfaces/libraries/INftZapLib.sol";
import {
    ExitDelaySettingsRegistry
} from "contracts/ExitDelaySettingsRegistry.sol";
import {
    MultiCompoundSettingsRegistry
} from "contracts/MultiCompoundSettingsRegistry.sol";
import { NftFarmStrategy } from "contracts/strategies/NftFarmStrategy.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";
import {
    NftPositionModule
} from "contracts/positions/modules/NftPositionModule.sol";

/// @notice NftPositionModule for ERC-6909 positions: the ERC-6909 kind tag,
/// the shared NFT settings namespace, and its matching family strategy.
contract Erc6909PositionModule is NftPositionModule {
    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        NftFarmStrategy erc6909FarmStrategy,
        INftZapLib nftZapLib_,
        MultiCompoundSettingsRegistry legacyMultiCompound_,
        ExitDelaySettingsRegistry legacyExitDelays_
    )
        NftPositionModule(
            PositionKinds.ERC6909,
            factory_,
            connectorRegistry_,
            erc6909FarmStrategy,
            nftZapLib_,
            legacyMultiCompound_,
            legacyExitDelays_
        )
    { }
}
