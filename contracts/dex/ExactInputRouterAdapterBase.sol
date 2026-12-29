// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { DexAdapterBase } from "contracts/dex/DexAdapterBase.sol";

/// @title ExactInputRouterAdapterBase
/// @notice Base for adapters whose router may stop at a tick limit and pull
/// less than the approved input. A swap that leaves input behind reverts.
/// @dev `SwapRouter` refunds unused input only for a route's first token, so
/// input left behind by a later hop would stay in the router. The check lives
/// in the adapters, not in `SwapRouter`, for two reasons:
///
/// 1. Only the adapter knows which allowance the venue draws on. A balance
///    comparison alone cannot tell a partial fill from the rounding of a
///    scaled or rebasing token, and `SwapRouter` would need exemptions for
///    adapters that refund their own residue (`BaselineRelayAdapter`,
///    `FlowStateMarketAdapter`).
/// 2. `setDexAdapter` replaces an adapter under the deployed `SwapRouter`.
///    Replacing the router would also replace its immutable consumers.
abstract contract ExactInputRouterAdapterBase is DexAdapterBase {
    error PartialFill();

    constructor(
        address admin_,
        address allowlist_
    ) DexAdapterBase(admin_, allowlist_) { }

    /// @dev `_swapViaRouter` for venues that can fill partially. Input is
    /// unspent only when the router left allowance unused and the tokens are
    /// still in custody. The allowance is nominal, so transfer taxes, share
    /// rounding and rebases do not affect it; the balance covers tokens that
    /// hardcode an infinite allowance for the router.
    ///
    /// V3-style routers pay a wrapped-native input from their own ETH when
    /// they hold enough, and then pull nothing. The order is filled, but our
    /// input is still in `SwapRouter`, which refunds it only on a route's
    /// first hop. An adapter cannot see which hop it serves, so this reverts
    /// too. It clears once anyone takes that ETH with the router's public
    /// refund function.
    function _swapExactInputViaRouter(
        address token,
        uint256 amount,
        address router,
        bytes memory data
    ) internal {
        uint256 balanceBefore = IERC20(token).balanceOf(msg.sender);
        _adapterApprove(token, router, amount);
        _adapterCall(router, 0, data);
        if (
            IERC20(token).allowance(msg.sender, router) != 0
                && IERC20(token).balanceOf(msg.sender) + amount > balanceBefore
        ) revert PartialFill();
        _adapterApprove(token, router, 0);
    }
}
