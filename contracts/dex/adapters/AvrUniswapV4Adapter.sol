// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { UniswapV4ArcAdapter } from "./UniswapV4ArcAdapter.sol";
import {
    AvrPoolIdentity
} from "contracts/connectors/uniswap/AvrPoolIdentity.sol";
import {
    IAllowanceTransfer
} from "contracts/interfaces/external/IAllowanceTransfer.sol";
import {
    IUniversalRouter
} from "contracts/interfaces/external/uniswap/v4/IUniversalRouter.sol";
import {
    Permit2AllowanceLib
} from "contracts/libraries/Permit2AllowanceLib.sol";
import { SwapStep } from "contracts/dex/SwapTypes.sol";
import {
    IAvrHookFactory,
    IAvrLens
} from "contracts/interfaces/external/uniswap/v4/IAvr.sol";
import {
    IImmutableState
} from "contracts/interfaces/external/uniswap/v4/IPositionManager.sol";
import {
    IStateView
} from "contracts/interfaces/external/uniswap/v4/IStateView.sol";
import {
    Currency
} from "contracts/interfaces/external/uniswap/v4/types/Currency.sol";
import {
    PoolKey
} from "contracts/interfaces/external/uniswap/v4/types/PoolKey.sol";

/// @notice V4 slot-4 execution for the factory-derived AVR pools on Elysium.
contract AvrUniswapV4Adapter is UniswapV4ArcAdapter, AvrPoolIdentity {
    address public immutable legacyRouter;
    address public immutable universalRouter;
    IStateView public immutable stateView;

    constructor(
        address admin_,
        address allowlist_,
        address universalRouter_,
        address legacyRouter_,
        IStateView stateView_,
        IAvrHookFactory factory_,
        IAvrLens lens_,
        address implementation_
    )
        UniswapV4ArcAdapter(admin_, allowlist_)
        AvrPoolIdentity(factory_, lens_, implementation_)
    {
        if (
            IImmutableState(universalRouter_).poolManager() != avrPoolManager
                || (legacyRouter_ != address(0)
                    && IImmutableState(legacyRouter_).poolManager()
                        != avrPoolManager)
                || stateView_.poolManager() != avrPoolManager
        ) {
            revert InvalidAvrDeployment();
        }
        universalRouter = universalRouter_;
        legacyRouter = legacyRouter_;
        stateView = stateView_;
    }

    function supportsVariableFees() external pure returns (bool) {
        return true;
    }

    function _swap(
        SwapStep calldata step,
        uint256 amountIn
    ) internal override returns (uint256) {
        (PoolKey memory key, uint24 quotedFee) =
            abi.decode(step.dexData, (PoolKey, uint24));
        _validatePool(step, key, amountIn, quotedFee);

        bool fixedAllowance = Permit2AllowanceLib.hasFixedAllowance(
            step.tokenIn, msg.sender, PERMIT2
        );
        if (!fixedAllowance) _adapterApprove(step.tokenIn, PERMIT2, amountIn);
        _permit(
            step.router,
            step.tokenIn,
            uint160(amountIn),
            uint48(block.timestamp)
        );

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _buildV4Input(step, key, amountIn);
        _adapterCall(
            step.router,
            0,
            abi.encodeCall(
                IUniversalRouter.execute,
                (abi.encodePacked(V4_SWAP), inputs, block.timestamp)
            )
        );

        (uint160 unspent,,) = IAllowanceTransfer(PERMIT2)
            .allowance(msg.sender, step.tokenIn, step.router);
        if (unspent != 0) revert PartialFill();

        _permit(step.router, step.tokenIn, 0, 0);
        if (!fixedAllowance) _adapterApprove(step.tokenIn, PERMIT2, 0);
        return 0;
    }

    function _permit(
        address router,
        address token,
        uint160 amount,
        uint48 expiration
    ) private {
        _adapterCall(
            PERMIT2,
            0,
            abi.encodeCall(
                IAllowanceTransfer.approve, (token, router, amount, expiration)
            )
        );
    }

    function _validatePool(
        SwapStep calldata step,
        PoolKey memory key,
        uint256 amountIn,
        uint24 quotedFee
    ) private view {
        allowlist.requireAllowedFactory(address(avrFactory));
        if (
            (step.router != universalRouter
                    && (legacyRouter == address(0)
                        || step.router != legacyRouter))
                || amountIn > type(uint128).max
        ) {
            revert InvalidAvrPool();
        }
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        if (
            !(step.tokenIn == token0 && step.tokenOut == token1)
                && !(step.tokenIn == token1 && step.tokenOut == token0)
        ) revert InvalidAvrPool();
        _requireCurrentPool(key);
        (,, uint24 protocolFee,) = stateView.getSlot0(key.toId());
        address hook = address(key.hooks);
        IAvrLens.FeeConfig memory config = avrLens.feeConfig(hook);
        // The hook computes the execution fee. The quote fee must be within
        // the live policy, and SwapRouter enforces the user's final minimum.
        if (
            protocolFee != 0 || avrLens.status(hook).swapPaused
                || quotedFee < config.baseFee || quotedFee > config.feeCap
        ) {
            revert UnsupportedAvrFeePolicy();
        }
    }
}
