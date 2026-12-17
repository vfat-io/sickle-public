// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";
import { IEkuboZapLib } from "contracts/interfaces/libraries/IEkuboZapLib.sol";
import { EkuboFarmStrategy } from "contracts/strategies/EkuboFarmStrategy.sol";
import {
    EkuboPosition,
    EkuboZapIn
} from "contracts/structs/EkuboStructs.sol";
import {
    CompoundPlan,
    Log,
    Step
} from "contracts/structs/PositionModuleStructs.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";
import {
    PositionModuleBase
} from "contracts/positions/modules/PositionModuleBase.sol";

/// @title EkuboPositionModule
/// @notice Plans Ekubo v3 ranges for the position-module cores. A position
/// is the full EkuboPosition (Positions contract, token id, pool key, native
/// ticks). Claims collect the range's swap fees and EkuboZapLib adds the
/// proceeds to the exact destination range.
contract EkuboPositionModule is PositionModuleBase {
    using EkuboPositionLib for EkuboPosition;

    IEkuboZapLib public immutable ekuboZapLib;

    bytes32 internal constant HARVESTED = keccak256(
        "EkuboHarvested(address,bytes32,uint256,(address,uint256,(address,address,bytes32),int32,int32))"
    );
    bytes32 internal constant COMPOUNDED = keccak256(
        "EkuboCompounded(address,bytes32,uint256,(address,uint256,(address,address,bytes32),int32,int32))"
    );

    error PositionMismatch();
    error NotCustodied(address owner);
    error RangeNotLive();

    constructor(
        SickleFactory factory_,
        ConnectorRegistry connectorRegistry_,
        EkuboFarmStrategy farmStrategy,
        IEkuboZapLib ekuboZapLib_
    )
        PositionModuleBase(
            PositionKinds.EKUBO,
            factory_,
            connectorRegistry_,
            farmStrategy.strategyAddress()
        )
    {
        ekuboZapLib = ekuboZapLib_;
    }

    function destinationNeedsLink() external pure override returns (bool) {
        return true;
    }

    /* Identity */

    function settingsKey(
        bytes calldata position
    ) external pure override returns (bytes32, bytes32) {
        EkuboPosition memory p = _decode(position);
        return (PositionKinds.EKUBO_NS, keccak256(abi.encode(p)));
    }

    /// @notice The exact range; the same id EkuboSettingsLib relays.
    function targetIdOf(
        Sickle,
        bytes calldata position
    ) external pure override returns (bytes32) {
        return
            keccak256(abi.encode(PositionKinds.EKUBO_TARGET, _decode(position)));
    }

    function sourceBinding(
        bytes calldata position,
        bytes calldata linkInput
    ) external pure override returns (bytes32) {
        _decode(position);
        if (linkInput.length != 0) revert InvalidPosition();
        return bytes32(0);
    }

    /* Keeper checks */

    function checkSource(
        Sickle sickle,
        bytes calldata position,
        bytes32,
        bytes calldata
    ) external view override {
        _requireLive(sickle, _decode(position));
    }

    function checkDestination(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override {
        EkuboPosition memory p = _decode(position);
        EkuboZapIn memory zap = abi.decode(deposit, (EkuboZapIn));
        if (!p.samePosition(zap.addLiquidityParams.position)) {
            revert PositionMismatch();
        }
        _requireLive(sickle, p);
    }

    /* Plans */

    function compoundLabel(
        bytes calldata
    ) external pure override returns (address, uint256) {
        return (address(0), 0);
    }

    function planClaim(
        Sickle sickle,
        bytes calldata position,
        bytes calldata claim,
        bool,
        address,
        uint256
    ) external view override returns (Step[] memory steps, Log[] memory logs) {
        if (claim.length != 0) revert InvalidPosition();
        EkuboPosition memory p = _decode(position);
        steps = _one(_collect(p));
        logs = _oneLog(_event(HARVESTED, sickle, p));
    }

    /// @dev The owner may compound into a new range of an owned NFT or a new
    /// NFT (`tokenId == 0` and a salt); keepers pass checkDestination first.
    function planCompoundInto(
        Sickle sickle,
        bytes calldata position,
        bytes calldata deposit
    ) external view override returns (CompoundPlan memory plan) {
        EkuboPosition memory p = _decode0(position);
        EkuboZapIn memory zap = abi.decode(deposit, (EkuboZapIn));
        if (!p.samePosition(zap.addLiquidityParams.position)) {
            revert PositionMismatch();
        }
        _connector(address(p.positions));
        if (p.tokenId == 0) {
            p.tokenId = p.positions
                .saltToId(address(sickle), zap.addLiquidityParams.salt);
        }
        plan.add = _one(
            Step(
                address(ekuboZapLib), abi.encodeCall(IEkuboZapLib.zapIn, (zap))
            )
        );
        plan.postLogs = _oneLog(_event(COMPOUNDED, sickle, p));
    }

    /* Internal */

    function _decode(
        bytes calldata position
    ) private pure returns (EkuboPosition memory p) {
        p = _decode0(position);
        if (p.tokenId == 0) revert InvalidPosition();
    }

    function _decode0(
        bytes calldata position
    ) private pure returns (EkuboPosition memory p) {
        p = abi.decode(position, (EkuboPosition));
        if (address(p.positions) == address(0) || p.tickLower >= p.tickUpper) {
            revert InvalidPosition();
        }
    }

    function _collect(
        EkuboPosition memory p
    ) private view returns (Step memory) {
        return Step(
            _connector(address(p.positions)),
            abi.encodeCall(IEkuboConnector.collectFees, (p))
        );
    }

    function _requireLive(
        Sickle sickle,
        EkuboPosition memory p
    ) private view {
        _connector(address(p.positions));
        address owner = p.positions.ownerOf(p.tokenId);
        if (owner != address(sickle)) revert NotCustodied(owner);
        if (p.liquidity() == 0) revert RangeNotLive();
    }

    function _event(
        bytes32 signature,
        Sickle sickle,
        EkuboPosition memory p
    ) private pure returns (Log memory) {
        return _log(
            signature,
            sickle,
            EkuboLib.poolId(p.poolKey),
            bytes32(p.tokenId),
            abi.encode(p)
        );
    }
}
