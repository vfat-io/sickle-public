// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import {
    GasCostAdapterBase,
    IOpStackGasPriceOracle,
    IOpStackL1Block
} from "contracts/GasCostAdapter.sol";

/// @notice MegaETH total execution gas (including storage gas) plus Fjord DA.
/// @dev The GAS opcode on MegaEVM measures total gas. The oracle prices the
/// per-op payload, with one share of the Fjord minimum per transaction. The
/// signed transaction envelope and final refunds are outside this estimate.
contract MegaEthGasCostAdapter is GasCostAdapterBase {
    IOpStackGasPriceOracle private constant GAS_PRICE_ORACLE =
        IOpStackGasPriceOracle(0x420000000000000000000000000000000000000F);
    IOpStackL1Block private constant L1_BLOCK =
        IOpStackL1Block(0x4200000000000000000000000000000000000015);

    error UnsupportedMegaEthBillingChain();
    error UnsupportedOperatorFee();

    constructor(
        address admin_,
        uint256 overhead_
    ) GasCostAdapterBase(admin_, overhead_) {
        if (block.chainid != 4326) revert UnsupportedMegaEthBillingChain();
    }

    function txCost(
        uint256 gasUsed,
        bytes calldata data,
        uint256 batchSize
    ) external view returns (uint256) {
        if (
            L1_BLOCK.operatorFeeScalar() != 0
                || L1_BLOCK.operatorFeeConstant() != 0
        ) {
            revert UnsupportedOperatorFee();
        }

        uint256 payloadFee = GAS_PRICE_ORACLE.getL1Fee(data);
        if (batchSize == 1) return _executionCost(gasUsed) + payloadFee;

        uint256 minimumFee = GAS_PRICE_ORACLE.getL1Fee("");
        return _executionCost(gasUsed) + (payloadFee - minimumFee) + minimumFee
            / batchSize;
    }
}
