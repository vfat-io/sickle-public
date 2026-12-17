// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Admin } from "contracts/base/Admin.sol";
import { IGasCostAdapter } from "contracts/interfaces/IGasCostAdapter.sol";

interface ITempoFeePreferences {
    function userTokens(
        address user
    ) external view returns (address);
}

address constant TEMPO_PATH_USD = 0x20C0000000000000000000000000000000000000;
bytes4 constant SICKLE_GAS_QUOTE_TAG =
    bytes4(keccak256("SickleGasQuote(uint256)"));

/// @dev Automation authorizes the keeper before passing this item's original
/// calldata here. The keeper appends the tag and a 32-byte fee in escrow units.
/// These adapters accept whole-transaction quotes for single-item execution.
abstract contract KeeperQuotedGasCostAdapter is Admin, IGasCostAdapter {
    bytes4 public constant QUOTE_TAG = SICKLE_GAS_QUOTE_TAG;
    uint256 public constant overhead = 0;

    error UnsupportedBillingChain();
    error UnsupportedBatchSize();
    error MissingGasQuote();
    error InvalidGasQuote(uint256 quote, uint256 ceiling);

    constructor(
        address admin_,
        uint256 chainId
    ) Admin(admin_) {
        if (block.chainid != chainId) revert UnsupportedBillingChain();
    }

    function _boundedQuote(
        bytes calldata data,
        uint256 batchSize,
        uint256 ceiling
    ) internal pure returns (uint256 quote) {
        if (batchSize != 1) revert UnsupportedBatchSize();
        if (
            data.length < 72
                || bytes4(data[data.length - 36:data.length - 32]) != QUOTE_TAG
        ) {
            revert MissingGasQuote();
        }
        quote = uint256(bytes32(data[data.length - 32:]));
        if (quote == 0 || quote > ceiling) {
            revert InvalidGasQuote(quote, ceiling);
        }
    }
}

/// @notice Bounded keeper quote for the submitted gas limit in native MON.
contract MonadGasCostAdapter is KeeperQuotedGasCostAdapter {
    // The strategy meter excludes the outer Automation call and intrinsic gas.
    // This allowance bounds those costs while leaving room for the keeper's gas
    // buffer.
    uint256 private constant OUTER_GAS_ALLOWANCE = 150_000;

    constructor(
        address admin_
    ) KeeperQuotedGasCostAdapter(admin_, 143) { }

    function txCost(
        uint256 gasUsed,
        bytes calldata data,
        uint256 batchSize
    ) external view returns (uint256) {
        uint256 ceiling = (2 * gasUsed + OUTER_GAS_ALLOWANCE) * tx.gasprice;
        return _boundedQuote(data, batchSize, ceiling);
    }
}

/// @notice Bounded keeper quote in native PEAQ base units.
contract PeaqGasCostAdapter is KeeperQuotedGasCostAdapter {
    constructor(
        address admin_
    ) KeeperQuotedGasCostAdapter(admin_, 3338) { }

    function txCost(
        uint256 gasUsed,
        bytes calldata data,
        uint256 batchSize
    ) external view returns (uint256) {
        return _boundedQuote(data, batchSize, 2 * gasUsed * tx.gasprice);
    }
}

/// @notice Bounded keeper quote in six-decimal pathUSD base units.
/// @dev The keeper uses a direct self-paid legacy envelope. Its explicit
/// pathUSD preference selects the fee token for that envelope. The quote
/// accounts for settlement credits off-chain. The cap uses gross in-call gas.
contract TempoGasCostAdapter is KeeperQuotedGasCostAdapter {
    ITempoFeePreferences private constant FEE_MANAGER =
        ITempoFeePreferences(0xfeEC000000000000000000000000000000000000);
    uint256 private constant ATTODOLLARS_PER_PATH_USD_UNIT = 1e12;

    error UnsupportedFeeToken(address token);

    constructor(
        address admin_
    ) KeeperQuotedGasCostAdapter(admin_, 4217) { }

    function txCost(
        uint256 gasUsed,
        bytes calldata data,
        uint256 batchSize
    ) external view returns (uint256) {
        address token = FEE_MANAGER.userTokens(tx.origin);
        if (token != TEMPO_PATH_USD) revert UnsupportedFeeToken(token);
        uint256 grossCost = gasUsed * tx.gasprice;
        uint256 ceiling = grossCost == 0
            ? 0
            : (grossCost - 1) / ATTODOLLARS_PER_PATH_USD_UNIT + 1;
        return _boundedQuote(data, batchSize, ceiling);
    }
}
