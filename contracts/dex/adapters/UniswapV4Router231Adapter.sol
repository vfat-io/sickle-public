// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { UniswapV4Adapter } from "./UniswapV4Adapter.sol";
import { SwapStep } from "contracts/dex/SwapTypes.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";

/// @notice Universal Router 2.3.1 and compatible V4 routers.
/// @dev All V4 quotes share a single adapter slot. Only a deployment with
/// outstanding short-format quotes needs to bind a legacy router.
contract UniswapV4Router231Adapter is UniswapV4Adapter {
    address public immutable legacyRouter;

    struct ExactInputSingleParams {
        PoolKey poolKey;
        bool zeroForOne;
        uint128 amountIn;
        uint128 amountOutMinimum;
        uint256 minHopPriceX36;
        bytes hookData;
    }

    constructor(
        address admin_,
        address allowlist_,
        address legacyRouter_
    ) UniswapV4Adapter(admin_, allowlist_) {
        if (legacyRouter_ != address(0) && legacyRouter_.code.length == 0) {
            revert InvalidAddress();
        }
        legacyRouter = legacyRouter_;
    }

    function _encodeSwap(
        SwapStep calldata step,
        PoolKey memory poolKey,
        uint128 amountIn
    ) internal view override returns (bytes memory) {
        if (step.router == legacyRouter && legacyRouter != address(0)) {
            return super._encodeSwap(step, poolKey, amountIn);
        }
        return abi.encode(
            ExactInputSingleParams({
                poolKey: poolKey,
                zeroForOne: step.tokenIn == Currency.unwrap(poolKey.currency0),
                amountIn: amountIn,
                amountOutMinimum: 0,
                // SwapRouter enforces the final post-fee minimum.
                minHopPriceX36: 0,
                hookData: ""
            })
        );
    }
}
