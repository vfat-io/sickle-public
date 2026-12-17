// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import { IPoolManager } from "./IPoolManager.sol";

interface IAvrHookFactory {
    function poolManager() external view returns (IPoolManager);
    function registrationManager() external view returns (address);
    function poolIdOf(
        address hook
    ) external view returns (bytes32);
}

interface IAvrHook {
    function authority() external view returns (address);
}

interface IAvrLens {
    struct FeeConfig {
        uint24 baseFee;
        uint24 feeCap;
        uint32 twapSlope;
        uint16 twapWindow;
        uint32 referenceSlope;
        uint32 fallbackSlope;
        uint16 shortTwapWindow;
        uint16 deadbandTicks;
        uint16 maxConfigGapTicks;
    }

    struct Status {
        bool v2Enabled;
        bool lastReferenceValid;
        bool swapPaused;
        bool anchorValid;
        uint64 anchorBlock;
        int24 anchorTick;
    }

    struct FeePreview {
        uint256 gross0;
        uint256 gross1;
        uint256 levy0;
        uint256 levy1;
        uint256 lp0;
        uint256 lp1;
    }

    function implementation(
        address hook
    ) external view returns (address);
    function feeConfig(
        address hook
    ) external view returns (FeeConfig memory);
    function status(
        address hook
    ) external view returns (Status memory);
    function previewFees(
        address hook,
        address owner,
        int24 lower,
        int24 upper,
        bytes32 salt
    ) external view returns (FeePreview memory);
}
