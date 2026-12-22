// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { UniswapV4Router231Adapter } from "./UniswapV4Router231Adapter.sol";

/// @notice Slot-4 adapter for Ink's canonical Uniswap V4 and Calamari routers.
contract InkUniswapV4Adapter is UniswapV4Router231Adapter {
    address public immutable calamariUniversalRouter;

    constructor(
        address admin_,
        address allowlist_,
        address legacyRouter_,
        address calamariUniversalRouter_
    ) UniswapV4Router231Adapter(admin_, allowlist_, legacyRouter_) {
        // Calamari uses the extended ABI too.
        if (
            calamariUniversalRouter_.code.length == 0
                || calamariUniversalRouter_ == legacyRouter_
        ) {
            revert InvalidAddress();
        }
        calamariUniversalRouter = calamariUniversalRouter_;
    }
}
