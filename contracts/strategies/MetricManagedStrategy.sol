// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {
    SignatureChecker
} from "@openzeppelin/contracts/utils/cryptography/SignatureChecker.sol";
import { SickleFactory, Sickle } from "contracts/SickleFactory.sol";
import { ConnectorRegistry } from "contracts/ConnectorRegistry.sol";
import {
    IMetricOmmFactory
} from "contracts/interfaces/external/metric/IMetricOmm.sol";
import { MetricMoveLib } from "contracts/libraries/MetricMoveLib.sol";
import { MetricSettingsRegistry } from "contracts/MetricSettingsRegistry.sol";
import {
    MetricAutoDepositRegistry
} from "contracts/MetricAutoDepositRegistry.sol";
import { IMetricDeposit } from "contracts/interfaces/IAutoDeposit.sol";
import { MetricSettings } from "contracts/structs/MetricSettingsStructs.sol";
import {
    MetricAutomatedExit,
    MetricBridgeDeposit,
    MetricBridgeWithdrawal,
    MetricMove,
    MetricPosition,
    MetricIncrease
} from "contracts/structs/MetricStrategyStructs.sol";
import { MetricStrategy } from "contracts/strategies/MetricStrategy.sol";

contract MetricManagedStrategy is MetricStrategy, EIP712, IMetricDeposit {
    error InvalidMove();
    error InvalidBridgeIntent();

    event MetricRebalanced(
        Sickle indexed sickle, address indexed pool, uint80 indexed salt
    );
    event MetricMoved(
        Sickle indexed sickle,
        address indexed sourcePool,
        uint80 sourceSalt,
        address indexed destinationPool,
        uint80 destinationSalt
    );
    event MetricAutomatedExitExecuted(
        Sickle indexed sickle, address indexed pool, uint80 indexed salt
    );
    event MetricBridgeDeposited(
        Sickle indexed sickle,
        address indexed pool,
        uint80 indexed salt,
        address token,
        uint256 amount
    );
    event MetricBridgedOut(
        Sickle indexed sickle,
        address indexed pool,
        uint80 indexed salt,
        address token,
        uint256 amount
    );

    bytes32 public constant BRIDGE_DEPOSIT_TYPEHASH = keccak256(
        "MetricBridgeDeposit(address owner,address token,uint256 amount,bytes32 paramsHash,bytes32 intentId,uint256 deadline)"
    );

    MetricMoveLib public immutable moveLib;
    MetricSettingsRegistry public immutable settingsRegistry;
    MetricAutoDepositRegistry public immutable autoDepositRegistry;

    constructor(
        SickleFactory factory_,
        ConnectorRegistry registry_,
        IMetricOmmFactory metricFactory_,
        Libraries memory libraries,
        MetricMoveLib moveLib_,
        MetricAutoDepositRegistry autoDepositRegistry_
    )
        MetricStrategy(factory_, registry_, metricFactory_, libraries)
        EIP712("MetricBridgeDeposit", "1")
    {
        if (
            address(moveLib_).code.length == 0
                || moveLib_.swapLib() != libraries.swapLib
                || moveLib_.feesLib() != libraries.feesLib
        ) revert InvalidDependency();
        moveLib = moveLib_;
        settingsRegistry = moveLib_.settingsRegistry();
        autoDepositRegistry = autoDepositRegistry_;
        if (
            address(autoDepositRegistry_) != address(0)
                && (autoDepositRegistry_.factory() != factory_
                    || autoDepositRegistry_.connectorRegistry() != registry_)
        ) revert InvalidDependency();
        if (
            settingsRegistry.factory() != factory_
                || settingsRegistry.connectorRegistry() != registry_
                || settingsRegistry.metricFactory() != metricFactory_
        ) revert InvalidDependency();
    }

    function depositFor(
        Sickle sickle,
        uint256 id,
        MetricIncrease calldata params
    ) external override {
        _requireApproved(sickle);
        (uint256[] memory beforeShares, MetricSettings memory settings) =
            autoDepositRegistry.beforeDeposit(sickle, id, params);
        _increase(sickle, params);
        // The ordinary increase hooks already merge tracked, held bins.
        (, int256[] memory bins) =
            settingsRegistry.getSettings(sickle, params.liquidity.position);
        if (bins.length == 0) bins = params.liquidity.weights.binIdxs;
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.setSettings,
                (params.liquidity.position, settings, bins)
            ),
            0
        );
        autoDepositRegistry.afterDeposit(id, beforeShares);
    }

    function rebalance(
        MetricMove calldata params
    ) external {
        Sickle sickle = getSickle(msg.sender);
        MetricPosition calldata position = params.removal.position;
        if (!_samePosition(position, params.addition.position)) {
            revert InvalidMove();
        }
        _move(sickle, params);
        _afterIncrease(sickle, position, params.addition.weights.binIdxs);
        emit MetricRebalanced(sickle, position.pool, position.salt);
    }

    function move(
        MetricMove calldata params
    ) external {
        Sickle sickle = getSickle(msg.sender);
        MetricPosition calldata source = params.removal.position;
        MetricPosition calldata destination = params.addition.position;
        if (_samePosition(source, destination)) revert InvalidMove();
        _beforeIncrease(sickle, destination);
        _move(sickle, params);
        _afterWithdraw(sickle, source);
        _afterIncrease(sickle, destination, params.addition.weights.binIdxs);
        emit MetricMoved(
            sickle, source.pool, source.salt, destination.pool, destination.salt
        );
    }

    /// @notice Keeper rebalance of an opted-in salt into the bins its owner's
    /// settings select, with the share shape the position holds now.
    /// @dev `params.addition.weights.shares` is ignored. Anyone can add
    /// liquidity to another owner's Metric position, so shares read off chain
    /// may be stale when the call lands; the live ones are used instead.
    function rebalanceFor(
        Sickle sickle,
        MetricMove calldata params
    ) external {
        _requireApproved(sickle);
        MetricPosition calldata position = params.removal.position;
        if (!_samePosition(position, params.addition.position)) {
            revert InvalidMove();
        }
        MetricMove memory live = params;
        live.addition.weights.shares = settingsRegistry.connector()
            .positionShares(
                position, address(sickle), params.removal.deltas.binIdxs
            );
        settingsRegistry.validateRebalance(sickle, live);
        _move(sickle, live);
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.syncRebalance,
                (position, params.addition.weights.binIdxs)
            ),
            0
        );
        emit MetricRebalanced(sickle, position.pool, position.salt);
    }

    function exitFor(
        Sickle sickle,
        MetricAutomatedExit calldata params
    ) external {
        _requireApproved(sickle);
        address tokenOut = settingsRegistry.validateExit(sickle, params.removal);
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.executeExit, (params, tokenOut, strategyAddress)
            ),
            0
        );
        emit MetricAutomatedExitExecuted(
            sickle, params.removal.position.pool, params.removal.position.salt
        );
    }

    function depositFromSickle(
        address token,
        uint256 amount,
        MetricBridgeDeposit calldata params
    ) external {
        _bridgeDeposit(msg.sender, token, amount, params);
    }

    function depositFromSickleWithSignature(
        address owner,
        address token,
        uint256 amount,
        MetricBridgeDeposit calldata params,
        bytes32 intentId,
        uint256 deadline,
        bytes calldata signature
    ) external {
        if (owner == address(0) || block.timestamp > deadline) {
            revert InvalidBridgeIntent();
        }
        bytes32 digest = _hashTypedDataV4(
            keccak256(
                abi.encode(
                    BRIDGE_DEPOSIT_TYPEHASH,
                    owner,
                    token,
                    amount,
                    keccak256(abi.encode(params)),
                    intentId,
                    deadline
                )
            )
        );
        if (!SignatureChecker.isValidSignatureNow(owner, digest, signature)) {
            revert InvalidBridgeIntent();
        }
        settingsRegistry.consumeBridgeIntent(owner, intentId);
        _bridgeDeposit(owner, token, amount, params);
    }

    function usedBridgeIntents(
        address owner,
        bytes32 intentId
    ) external view returns (bool) {
        return
            settingsRegistry.usedBridgeIntents(strategyAddress, owner, intentId);
    }

    function withdrawAndBridge(
        MetricBridgeWithdrawal calldata params
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.executeBridgeWithdrawal, (params, strategyAddress)
            ),
            msg.value
        );
        emit MetricBridgedOut(
            sickle,
            params.removal.position.pool,
            params.removal.position.salt,
            params.bridgeToken,
            params.bridgeAmount
        );
    }

    function _bridgeDeposit(
        address owner,
        address token,
        uint256 amount,
        MetricBridgeDeposit calldata params
    ) private {
        Sickle sickle = getOrDeploySickle(owner, address(0), bytes32(0));
        _beforeIncrease(sickle, params.addition.position);
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.executeBridgeDeposit,
                (token, amount, params, strategyAddress)
            ),
            0
        );
        emit MetricBridgeDeposited(
            sickle,
            params.addition.position.pool,
            params.addition.position.salt,
            token,
            amount
        );
    }

    function _move(
        Sickle sickle,
        MetricMove memory params
    ) private {
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.executeMove, (params, strategyAddress)
            ),
            0
        );
    }

    function _samePosition(
        MetricPosition calldata a,
        MetricPosition calldata b
    ) internal pure returns (bool) {
        return a.pool == b.pool && a.salt == b.salt;
    }

    function _beforeIncrease(
        Sickle sickle,
        MetricPosition calldata position
    ) internal override {
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(
                MetricMoveLib.syncOwnerPosition, (position, new int256[](0))
            ),
            0
        );
    }

    function _afterIncrease(
        Sickle sickle,
        MetricPosition calldata position,
        int256[] calldata bins
    ) internal override {
        _call(
            sickle,
            address(moveLib),
            abi.encodeCall(MetricMoveLib.syncOwnerPosition, (position, bins)),
            0
        );
    }

    function _afterWithdraw(
        Sickle sickle,
        MetricPosition calldata position
    ) internal override {
        _beforeIncrease(sickle, position);
    }
}
