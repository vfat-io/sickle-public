// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { UniswapV4Adapter } from "./UniswapV4Adapter.sol";
import { SwapStep } from "contracts/dex/SwapTypes.sol";
import {
    Actions
} from "contracts/interfaces/external/uniswap/v4/libraries/Actions.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";

/// @notice Slot-4 adapter for Ink's canonical Uniswap V4 and Calamari routers.
contract InkUniswapV4Adapter is UniswapV4Adapter {
    address public immutable calamariUniversalRouter;

    struct CalamariExactInputSingleParams {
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
        address calamariUniversalRouter_
    ) UniswapV4Adapter(admin_, allowlist_) {
        if (calamariUniversalRouter_.code.length == 0) revert InvalidAddress();
        calamariUniversalRouter = calamariUniversalRouter_;
    }

    function _buildV4Input(
        SwapStep calldata step,
        PoolKey memory poolKey,
        uint256 amountIn
    ) internal view override returns (bytes memory) {
        if (step.router != calamariUniversalRouter) {
            return super._buildV4Input(step, poolKey, amountIn);
        }

        bool zeroForOne = step.tokenIn < step.tokenOut;
        poolKey.currency0 =
            Currency.wrap(zeroForOne ? step.tokenIn : step.tokenOut);
        poolKey.currency1 =
            Currency.wrap(zeroForOne ? step.tokenOut : step.tokenIn);

        bytes memory actions = abi.encodePacked(
            uint8(Actions.SWAP_EXACT_IN_SINGLE),
            uint8(Actions.SETTLE_ALL),
            uint8(Actions.TAKE_ALL)
        );
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            CalamariExactInputSingleParams({
                poolKey: poolKey,
                zeroForOne: zeroForOne,
                // forge-lint: disable-next-line(unsafe-typecast)
                amountIn: uint128(amountIn),
                amountOutMinimum: 0,
                // SwapRouter enforces the user's final minimum output.
                minHopPriceX36: 0,
                hookData: ""
            })
        );
        params[1] = abi.encode(step.tokenIn, amountIn);
        params[2] = abi.encode(step.tokenOut, 0);

        return abi.encode(actions, params);
    }
}
