// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { SwapStep } from "contracts/dex/SwapTypes.sol";
import {
    ExactInputRouterAdapterBase
} from "contracts/dex/ExactInputRouterAdapterBase.sol";
import {
    IAeroMetarouter
} from "contracts/interfaces/external/aero/IAeroMetarouter.sol";
import {
    IUniswapV3PoolImmutables
} from "contracts/interfaces/external/uniswap/IUniswapV3Pool.sol";

/// @title AeroMetarouterAdapter
/// @notice Per-DEX adapter for `DexType.AeroMetarouter` — swaps on Aero
/// (Dromos MetaDEX), covering both V2 pools and CL (Slipstream) pools through
/// the venue's own Metarouter. `step.dexData` is
/// `abi.encode(bool isCL, address[] pools)`, where `pools` is the
/// forward-ordered route.
///
/// Aero's V2 pools cannot be swapped pool-direct the way `SolidlyPoolAdapter`
/// swaps a classic Solidly pair, for two reasons that are properties of the
/// venue rather than gaps in that adapter:
///
/// 1. **No `(tokenA, tokenB, stable)` pool key.** Aero splits stable and
///    volatile pools into separate factories, each keyed `getPool(a, b)`, so
///    there is no three-argument `getPair` to derive a pool from and no
///    `stable` flag on the pool to check it against.
///
/// 2. **`getAmountOut` is not the executable quote.** It deducts only the base
///    fee, while `swap()` deducts the total fee — base plus the priority-fee
///    MEV tax — before the curve invariant is re-checked. Sizing a swap with
///    `getAmountOut` therefore asks for more than the invariant permits and
///    reverts exactly when the MEV tax is live. The Metarouter sizes each hop
///    with `getAmountOutWithTotalFee`, which is the quote that matches
///    execution.
///
/// Authorisation is per-venue, like every other router-style adapter:
/// `SwapRouter._executeStep` runs `requireAllowed` over `step.router`. That is
/// sufficient here because the Metarouter independently proves every pool in
/// the route against `FactoryRegistry.targetToFactory` and the owning
/// factory's `isPool`, and rejects any pool outside the route's family. An
/// allow-listed Metarouter therefore cannot be pointed at a pool it did not
/// deploy.
///
/// @dev Settlement uses `payerIsUser = true`: the Metarouter pulls the input
/// straight from `SwapRouter` to the first pool against `SwapRouter`'s
/// approval, and never takes custody. Pre-funding the Metarouter instead (the
/// `payerIsUser = false` path `VelodromeUniversalRouterAdapter` uses) would
/// resolve the spend against the Metarouter's *full* token balance and sweep
/// the remainder back at batch close, which lets an unrelated dust transfer to
/// the Metarouter perturb our settlement. Pulling avoids that surface
/// entirely.
///
/// A CL route through several pools has a second place to fill partially. The
/// Metarouter pays every pool after the first from its own custody and sweeps
/// what a pool did not take back to `SwapRouter` at batch close. The adapter
/// therefore also requires that the route leaves no intermediate token behind.
/// The sweep takes the Metarouter's whole balance, including dust from before
/// the swap, so the check covers both contracts' balances: moving old dust
/// between them does not change the sum.
contract AeroMetarouterAdapter is ExactInputRouterAdapterBase {
    /// @dev Metarouter command bytes. Exact-input only: `SwapRouter` drives
    /// exact-input steps and measures the output itself.
    uint8 internal constant CL_SWAP_EXACT_IN = 0x00;
    uint8 internal constant V2_SWAP_EXACT_IN = 0x08;

    error EmptyRoute();

    constructor(
        address admin_,
        address allowlist_
    ) ExactInputRouterAdapterBase(admin_, allowlist_) { }

    function version() external pure override returns (uint16) {
        return 1;
    }

    function _swap(
        SwapStep calldata step,
        uint256 amountIn
    ) internal override returns (uint256) {
        (bool isCL, address[] memory pools) =
            abi.decode(step.dexData, (bool, address[]));
        // The Metarouter rejects an empty route too; failing here keeps the
        // revert reason ours rather than an opaque venue error.
        if (pools.length == 0) revert EmptyRoute();

        bytes memory commands =
            abi.encodePacked(isCL ? CL_SWAP_EXACT_IN : V2_SWAP_EXACT_IN);

        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            IAeroMetarouter.SwapExactInParams({
                pools: pools,
                tokenIn: step.tokenIn,
                amountIn: IAeroMetarouter.BalanceSpend({
                    mode: IAeroMetarouter.SpendMode.Amount, value: amountIn
                }),
                payerIsUser: true,
                // `SwapRouter` enforces the user's slippage bound against its
                // own balance delta, which also covers a route encoded to a
                // token other than `step.tokenOut` (delta zero). A second
                // bound here would only be a less-informed copy of it.
                minAmountOut: 0,
                recipient: msg.sender
            })
        );

        (address[] memory midTokens, uint256[] memory midBalances) =
            _midRouteBalances(isCL, pools, step, amountIn);

        _swapExactInputViaRouter(
            step.tokenIn,
            amountIn,
            step.router,
            abi.encodeCall(
                IAeroMetarouter.execute, (commands, inputs, block.timestamp)
            )
        );

        for (uint256 i; i < midTokens.length; i++) {
            // SwapRouter counts returned `tokenOut` as output of this step.
            if (
                midTokens[i] != step.tokenOut
                    && _heldBalance(midTokens[i], step.router) > midBalances[i]
            ) revert PartialFill();
        }

        // Informational only; SwapRouter's balance delta is authoritative.
        return 0;
    }

    /// @dev Tokens passed between the pools of a CL route, with the balance
    /// `SwapRouter` and the Metarouter must hold together after a complete
    /// fill. Empty for V2 routes, whose pools take their whole input. The
    /// Metarouter itself validates the pools and their order.
    function _midRouteBalances(
        bool isCL,
        address[] memory pools,
        SwapStep calldata step,
        uint256 amountIn
    )
        internal
        view
        returns (address[] memory tokens, uint256[] memory balances)
    {
        uint256 count = isCL ? pools.length - 1 : 0;
        tokens = new address[](count);
        balances = new uint256[](count);
        address token = step.tokenIn;
        for (uint256 i; i < count; i++) {
            IUniswapV3PoolImmutables pool = IUniswapV3PoolImmutables(pools[i]);
            address token0 = pool.token0();
            token = token == token0 ? pool.token1() : token0;
            tokens[i] = token;
            balances[i] = _heldBalance(token, step.router);
            // A route can pass through its own input again. The first pool
            // takes `amountIn` of it, which must not hide a later leftover.
            if (token == step.tokenIn) balances[i] -= amountIn;
        }
    }

    function _heldBalance(
        address token,
        address metarouter
    ) internal view returns (uint256) {
        return IERC20(token).balanceOf(msg.sender)
            + IERC20(token).balanceOf(metarouter);
    }
}
