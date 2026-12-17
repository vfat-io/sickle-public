// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { Log, Step } from "contracts/structs/PositionModuleStructs.sol";

/// @notice Checks and execution shared by the position-module cores.
library PositionCoreLib {
    address internal constant ETH = 0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;

    /// @dev Runs `steps` as one Sickle multicall (a no-op when empty).
    function run(
        Sickle sickle,
        Step[] memory steps
    ) internal {
        if (steps.length == 0) return;
        address[] memory targets = new address[](steps.length);
        bytes[] memory data = new bytes[](steps.length);
        for (uint256 i; i < steps.length; ++i) {
            targets[i] = steps[i].target;
            data[i] = steps[i].data;
        }
        sickle.multicall(targets, data);
    }

    function emitLogs(
        Log[] memory logs
    ) internal {
        for (uint256 i; i < logs.length; ++i) {
            bytes32[] memory t = logs[i].topics;
            bytes memory data = logs[i].data;
            uint256 n = t.length;
            assembly {
                let ptr := add(data, 32)
                let len := mload(data)
                switch n
                case 2 {
                    log2(ptr, len, mload(add(t, 32)), mload(add(t, 64)))
                }
                case 3 {
                    log3(
                        ptr,
                        len,
                        mload(add(t, 32)),
                        mload(add(t, 64)),
                        mload(add(t, 96))
                    )
                }
                default {
                    log4(
                        ptr,
                        len,
                        mload(add(t, 32)),
                        mload(add(t, 64)),
                        mload(add(t, 96)),
                        mload(add(t, 128))
                    )
                }
            }
        }
    }

    /// @dev Each token once, native ETH first. FeesLib charges a token's
    /// whole Sickle balance, and its native charge first unwraps all of the
    /// Sickle's WETH, so a repeat, or WETH before ETH, would charge twice.
    function feeTokens(
        address[] calldata tokens
    ) internal pure returns (address[] memory out) {
        out = new address[](tokens.length);
        uint256 count;
        for (uint256 i; i < tokens.length; ++i) {
            address token = tokens[i];
            bool seen;
            bool native = _native(token);
            for (uint256 j; j < count; ++j) {
                // address(0) and the ETH sentinel are the same native
                // balance to FeesLib: charge it once.
                if (out[j] == token || (native && _native(out[j]))) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            out[count++] = token;
            if (native && count > 1 && !_native(out[0])) {
                (out[0], out[count - 1]) = (out[count - 1], out[0]);
            }
        }
        assembly {
            mstore(out, count)
        }
    }

    function _native(
        address token
    ) private pure returns (bool) {
        return token == address(0) || token == ETH;
    }
}
