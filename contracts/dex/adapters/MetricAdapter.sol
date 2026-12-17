// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { DexAdapterBase } from "contracts/dex/DexAdapterBase.sol";
import { SwapStep } from "contracts/dex/SwapTypes.sol";
import {
    IMetricOmmFactory,
    IMetricOmmPool,
    MetricPoolImmutables
} from "contracts/interfaces/external/metric/IMetricOmm.sol";
import {
    IMetricOmmSimpleRouter
} from "contracts/interfaces/external/metric/IMetricOmmSimpleRouter.sol";

/// @notice ERC20 swaps through the Metric router and its canonical pools.
/// @dev dexData is abi.encode(pool, extensionData). The Metric router settles
/// callbacks. SwapRouter owns the exact temporary approval and the proceeds.
contract MetricAdapter is DexAdapterBase {
    error InvalidMetricRouter();
    error InvalidMetricPool();
    error InvalidTokens();
    error InvalidInputAmount();
    error PartialFill();

    IMetricOmmFactory public immutable metricFactory;
    IMetricOmmSimpleRouter public immutable metricRouter;

    constructor(
        address admin_,
        address allowlist_,
        IMetricOmmFactory metricFactory_,
        IMetricOmmSimpleRouter metricRouter_
    ) DexAdapterBase(admin_, allowlist_) {
        if (address(metricFactory_).code.length == 0) {
            revert InvalidMetricPool();
        }
        if (address(metricRouter_).code.length == 0) {
            revert InvalidMetricRouter();
        }
        metricFactory = metricFactory_;
        metricRouter = metricRouter_;
    }

    function version() external pure override returns (uint16) {
        return 1;
    }

    function _swap(
        SwapStep calldata step,
        uint256 amountIn
    ) internal override returns (uint256) {
        if (step.router != address(metricRouter)) revert InvalidMetricRouter();
        allowlist.requireAllowedFactory(address(metricFactory));
        (address pool, bytes memory extensionData) =
            abi.decode(step.dexData, (address, bytes));
        if (!metricFactory.isPool(pool)) revert InvalidMetricPool();
        MetricPoolImmutables memory info = IMetricOmmPool(pool).getImmutables();
        if (info.factory != address(metricFactory)) revert InvalidMetricPool();
        bool zeroForOne =
            step.tokenIn == info.token0 && step.tokenOut == info.token1;
        if (
            !zeroForOne
                && (step.tokenIn != info.token1 || step.tokenOut != info.token0)
        ) {
            revert InvalidTokens();
        }

        IERC20 input = IERC20(step.tokenIn);
        uint256 inputBefore = input.balanceOf(msg.sender);
        if (
            amountIn == 0 || amountIn > uint128(type(int128).max)
                || amountIn > inputBefore
        ) {
            revert InvalidInputAmount();
        }

        _swapViaRouter(
            step.tokenIn,
            amountIn,
            step.router,
            abi.encodeCall(
                IMetricOmmSimpleRouter.exactInputSingle,
                (IMetricOmmSimpleRouter.ExactInputSingleParams({
                        pool: pool,
                        tokenIn: step.tokenIn,
                        tokenOut: step.tokenOut,
                        zeroForOne: zeroForOne,
                        amountIn: uint128(amountIn),
                        amountOutMinimum: 1,
                        recipient: msg.sender,
                        deadline: block.timestamp,
                        priceLimitX64: 0,
                        extensionData: extensionData
                    }))
            )
        );
        // The protocol's single-hop entrypoint permits partial fills. A vfat
        // exact-input hop must spend the entire amount allocated to it.
        if (input.balanceOf(msg.sender) != inputBefore - amountIn) {
            revert PartialFill();
        }
        return 0;
    }
}
