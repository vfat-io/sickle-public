// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { EIP712 } from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import { ECDSA } from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import { GuardianAdmin } from "contracts/base/GuardianAdmin.sol";
import {
    StrategyModule,
    SickleFactory,
    Sickle,
    ConnectorRegistry
} from "contracts/modules/StrategyModule.sol";
import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";
import { IEkuboZapLib } from "contracts/interfaces/libraries/IEkuboZapLib.sol";
import {
    IEkuboSettingsLib
} from "contracts/interfaces/libraries/IEkuboSettingsLib.sol";
import { IBridgeLib } from "contracts/interfaces/libraries/IBridgeLib.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import {
    EkuboPosition,
    EkuboZapIn,
    EkuboWithdraw,
    EkuboHarvest
} from "contracts/structs/EkuboStructs.sol";
import { EkuboSettings } from "contracts/structs/EkuboSettingsStructs.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboFarmStrategyEvents
} from "contracts/events/EkuboFarmStrategyEvents.sol";

library EkuboBridgeStrategyFees {
    bytes4 constant Deposit = bytes4(keccak256("BridgeDepositFee"));
    bytes4 constant Withdraw = bytes4(keccak256("BridgeWithdrawFee"));
    bytes4 constant Harvest = bytes4(keccak256("BridgeWithdrawHarvestFee"));
}

/// @notice Owner Ekubo bridge withdrawals and deposits of tokens already
/// delivered to a Sickle. Signed delivery uses the existing bridge intent
/// pattern; its exact params authorize the swaps and liquidity maxima.
contract EkuboBridgeStrategy is
    StrategyModule,
    GuardianAdmin,
    EIP712,
    EkuboFarmStrategyEvents
{
    using EkuboPositionLib for EkuboPosition;
    error InvalidParameters();
    error InvalidIntentSignature();
    error AmountBelowMinimum();
    error InsufficientDeliveredBalance();
    error ZeroSwapAmountNotAllowed();
    error ZeroLiquidityAmountNotAllowed();
    error IncompleteWithdrawal();
    error PausedError();

    enum DepositMode {
        Deposit,
        Increase
    }

    struct Libraries {
        IEkuboZapLib ekuboZapLib;
        IEkuboSettingsLib settingsLib;
        ISwapLib swapLib;
        IFeesLib feesLib;
        ITransferLib transferLib;
        IBridgeLib bridgeLib;
    }

    struct DepositParams {
        DepositMode mode;
        uint256 minAmount;
        EkuboZapIn zap;
        EkuboSettings settings;
        address[] sweepTokens;
    }

    struct BridgeParams {
        address bridgeContract;
        bytes bridgeCalldata;
        address bridgeToken;
        uint256 bridgeAmount;
    }
    bytes32 public constant SICKLE_DEPOSIT_TYPEHASH = keccak256(
        "SickleEkuboBridgeDeposit(address owner,address token,uint256 amount,bytes32 paramsHash,bytes32 intentId,uint256 deadline)"
    );
    IEkuboZapLib public immutable ekuboZapLib;
    IEkuboSettingsLib public immutable settingsLib;
    ISwapLib public immutable swapLib;
    IFeesLib public immutable feesLib;
    ITransferLib public immutable transferLib;
    IBridgeLib public immutable bridgeLib;
    mapping(address => mapping(bytes32 => bool)) public usedIntentIds;
    bool public paused;
    event PausedSet(bool paused);

    constructor(
        SickleFactory factory_,
        ConnectorRegistry registry_,
        Libraries memory libs,
        address admin_,
        address guardian_
    )
        StrategyModule(factory_, registry_)
        GuardianAdmin(admin_, guardian_)
        EIP712("EkuboBridgeStrategy", "1")
    {
        ekuboZapLib = libs.ekuboZapLib;
        settingsLib = libs.settingsLib;
        swapLib = libs.swapLib;
        feesLib = libs.feesLib;
        transferLib = libs.transferLib;
        bridgeLib = libs.bridgeLib;
    }

    function DOMAIN_SEPARATOR() external view returns (bytes32) {
        return _domainSeparatorV4();
    }

    function pause() external onlyGuardianOrAdmin {
        if (!paused) {
            paused = true;
            emit PausedSet(true);
        }
    }

    function unpause() external onlyAdmin {
        if (paused) {
            paused = false;
            emit PausedSet(false);
        }
    }

    function depositFromSickle(
        address token,
        uint256 amount,
        DepositParams calldata params
    ) external {
        _deposit(msg.sender, token, amount, params);
    }

    function depositFromSickleWithSignature(
        address owner,
        address token,
        uint256 amount,
        DepositParams calldata params,
        bytes32 intentId,
        uint256 deadline,
        bytes calldata signature
    ) external {
        bytes32 hash = keccak256(
            abi.encode(
                SICKLE_DEPOSIT_TYPEHASH,
                owner,
                token,
                amount,
                keccak256(abi.encode(params)),
                intentId,
                deadline
            )
        );
        (address signer, ECDSA.RecoverError error) =
            ECDSA.tryRecover(_hashTypedDataV4(hash), signature);
        if (
            block.timestamp > deadline || usedIntentIds[owner][intentId]
                || error != ECDSA.RecoverError.NoError || signer != owner
        ) revert InvalidIntentSignature();
        usedIntentIds[owner][intentId] = true;
        _deposit(owner, token, amount, params);
    }

    function _deposit(
        address owner,
        address token,
        uint256 amount,
        DepositParams calldata params
    ) private {
        if (paused) revert PausedError();
        if (amount == 0 || amount < params.minAmount) {
            revert AmountBelowMinimum();
        }
        EkuboPosition memory target = params.zap.addLiquidityParams.position;
        if (params.mode == DepositMode.Increase && target.tokenId == 0) {
            revert InvalidParameters();
        }
        for (uint256 i; i < params.zap.swaps.length; ++i) {
            if (params.zap.swaps[i].amountIn == 0) {
                revert ZeroSwapAmountNotAllowed();
            }
        }
        if (
            params.zap.addLiquidityParams.amount0Desired == 0
                && params.zap.addLiquidityParams.amount1Desired == 0
        ) revert ZeroLiquidityAmountNotAllowed();
        Sickle sickle = getOrDeploySickle(owner, address(0), bytes32(0));
        uint256 balance = token == address(0)
            ? address(sickle).balance
            : IERC20(token).balanceOf(address(sickle));
        if (balance < amount) revert InsufficientDeliveredBalance();
        _call(
            sickle,
            address(feesLib),
            abi.encodeCall(
                IFeesLib.chargeFee,
                (address(this), EkuboBridgeStrategyFees.Deposit, token, amount)
            )
        );
        _call(
            sickle,
            address(ekuboZapLib),
            abi.encodeCall(IEkuboZapLib.zapIn, (params.zap))
        );
        if (target.tokenId == 0) {
            target.tokenId = target.positions
                .saltToId(address(sickle), params.zap.addLiquidityParams.salt);
        }
        if (params.mode == DepositMode.Deposit) {
            _call(
                sickle,
                address(settingsLib),
                abi.encodeCall(
                    IEkuboSettingsLib.setAfterDeposit, (target, params.settings)
                )
            );
            emit EkuboDeposited(
                sickle, EkuboLib.poolId(target.poolKey), target.tokenId, target
            );
        } else {
            emit EkuboIncreased(
                sickle, EkuboLib.poolId(target.poolKey), target.tokenId, target
            );
        }
        _sweep(sickle, params.sweepTokens);
    }

    function decreaseAndBridge(
        EkuboPosition calldata position,
        EkuboWithdraw calldata withdraw,
        BridgeParams calldata bridge,
        address[] calldata sweepTokens
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _withdraw(sickle, position, withdraw, false);
        _bridge(sickle, bridge, sweepTokens);
    }

    function exitAndBridge(
        EkuboPosition calldata position,
        EkuboHarvest calldata harvest,
        EkuboWithdraw calldata withdraw,
        BridgeParams calldata bridge,
        address[] calldata sweepTokens
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _harvest(sickle, position, harvest);
        _withdraw(sickle, position, withdraw, true);
        _bridge(sickle, bridge, sweepTokens);
    }

    function harvestAndBridge(
        EkuboPosition calldata position,
        EkuboHarvest calldata harvest,
        BridgeParams calldata bridge,
        address[] calldata sweepTokens
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _harvest(sickle, position, harvest);
        _bridge(sickle, bridge, sweepTokens);
    }

    function _harvest(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboHarvest calldata harvest
    ) private {
        _call(
            sickle,
            connectorRegistry.connectorOf(address(position.positions)),
            abi.encodeCall(IEkuboConnector.collectFees, (position))
        );
        _call(
            sickle,
            address(swapLib),
            abi.encodeCall(ISwapLib.swapMultiple, (harvest.swaps))
        );
        _call(
            sickle,
            address(feesLib),
            abi.encodeCall(
                IFeesLib.chargeFees,
                (
                    address(this),
                    EkuboBridgeStrategyFees.Harvest,
                    harvest.swaps.length == 0
                        ? _tokens(position)
                        : harvest.outputTokens
                )
            )
        );
        _sweep(sickle, harvest.sweepTokens);
        emit EkuboHarvested(
            sickle,
            EkuboLib.poolId(position.poolKey),
            position.tokenId,
            position
        );
    }

    function _withdraw(
        Sickle sickle,
        EkuboPosition calldata position,
        EkuboWithdraw calldata withdraw,
        bool full
    ) private {
        if (!position.samePosition(withdraw.zap.removeLiquidityParams.position))
        {
            revert InvalidParameters();
        }
        _call(
            sickle,
            address(ekuboZapLib),
            abi.encodeCall(IEkuboZapLib.zapOut, (withdraw.zap))
        );
        _call(
            sickle,
            address(feesLib),
            abi.encodeCall(
                IFeesLib.chargeFees,
                (
                    address(this),
                    EkuboBridgeStrategyFees.Withdraw,
                    withdraw.zap.swaps.length == 0
                        ? _tokens(position)
                        : withdraw.tokensOut
                )
            )
        );
        (uint128 liquidity,,,,) = IEkuboConnector(
                connectorRegistry.connectorOf(address(position.positions))
            ).positionState(position);
        if (full && liquidity != 0) revert IncompleteWithdrawal();
        if (liquidity == 0) {
            _call(
                sickle,
                address(settingsLib),
                abi.encodeCall(IEkuboSettingsLib.clearAfterExit, (position))
            );
            emit EkuboExited(
                sickle,
                EkuboLib.poolId(position.poolKey),
                position.tokenId,
                position
            );
        } else {
            emit EkuboDecreased(
                sickle,
                EkuboLib.poolId(position.poolKey),
                position.tokenId,
                position
            );
        }
    }

    function _bridge(
        Sickle sickle,
        BridgeParams calldata bridge,
        address[] calldata sweepTokens
    ) private {
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = address(bridgeLib);
        data[0] = abi.encodeCall(
            IBridgeLib.bridge,
            (
                bridge.bridgeContract,
                bridge.bridgeCalldata,
                bridge.bridgeToken,
                bridge.bridgeAmount
            )
        );
        sickle.multicall{ value: msg.value }(targets, data);
        _sweep(sickle, sweepTokens);
    }

    function _tokens(
        EkuboPosition calldata position
    ) private pure returns (address[] memory tokens) {
        tokens = new address[](2);
        tokens[0] = position.poolKey.token0;
        tokens[1] = position.poolKey.token1;
    }

    function _sweep(
        Sickle sickle,
        address[] calldata tokens
    ) private {
        if (tokens.length > 0) {
            _call(
                sickle,
                address(transferLib),
                abi.encodeCall(ITransferLib.transferTokensToUser, (tokens))
            );
        }
    }

    function _call(
        Sickle sickle,
        address target,
        bytes memory data
    ) private {
        address[] memory targets = new address[](1);
        targets[0] = target;
        bytes[] memory calls = new bytes[](1);
        calls[0] = data;
        sickle.multicall(targets, calls);
    }
}
