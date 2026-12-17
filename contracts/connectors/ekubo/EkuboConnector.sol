// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {
    EkuboPoolKey,
    IEkuboPositions
} from "contracts/interfaces/external/ekubo/IEkuboPositions.sol";
import { EkuboLib } from "contracts/connectors/ekubo/EkuboLib.sol";
import {
    EkuboPositionLib
} from "contracts/connectors/ekubo/EkuboPositionLib.sol";
import { IEkuboConnector } from "contracts/interfaces/IEkuboConnector.sol";
import {
    EkuboAddLiquidity,
    EkuboPosition,
    EkuboRemoveLiquidity
} from "contracts/structs/EkuboStructs.sol";

/// @title EkuboConnector
/// @notice Ekubo v3 Positions connector for the Ekubo strategy family. One
/// instance serves every Ekubo Positions contract that ConnectorRegistry
/// maps to it; Core is the immutable, ownerless singleton
/// 0x00000000000014aA86C5d3c41765bb24e11bd701 on every Ekubo chain.
///
/// Identity. A position is (Positions, tokenId, pool key, tickLower,
/// tickUpper) in native Ekubo ticks. Nothing is recorded here: pool and range
/// always come from the caller and are proved against Core. Core rejects a
/// key whose hash names no initialized pool and a range its pool type does
/// not allow (`Core.updatePosition`, `types/positionId.sol` validate). A
/// deposit must raise the range's Core liquidity. Removal and fee collection
/// act only on the exact range named, and a wrong key or range holds nothing.
///
/// Custody. Every action on an existing NFT requires Positions.ownerOf to be
/// the executing Sickle. Positions also gates deposit, withdraw and collect
/// on owner/approved (`authorizedForNft`), so nobody else can add to or take
/// from an NFT the Sickle holds.
///
/// Never burns. One NFT can hold ranges the Sickle has never seen, and Ekubo
/// keeps no list of them. `burn` leaves those ranges in Core, and only the
/// original minter can mint the same id again (`BaseNonfungibleToken.mint`
/// derives it from msg.sender and the salt). Burning an NFT minted elsewhere
/// would hand its unseen ranges to that minter, so this connector never
/// calls burn.
///
/// Extensions. Any extension is accepted. The pool's extension runs inside
/// Core's position hooks. The protections here hold whatever it does:
/// - EkuboZapLib grants exact approvals and revokes them;
/// - the maximums bound the spend;
/// - the minimums are measured on the Sickle's own balances;
/// - the post-deposit liquidity check catches a deposit that did nothing.
/// An extension can move the price within those bounds or prevent future
/// withdrawals. The API catalog and keepers therefore restrict supported
/// extensions to the owner-reviewed set.
///
/// Execution context. Mutators run under DELEGATECALL from a Sickle:
/// address(this) is the Sickle, which pays, owns the NFT and receives every
/// withdrawal. Only the immutable `core` is read; there is no storage.
contract EkuboConnector is IEkuboConnector {
    using EkuboPositionLib for EkuboPosition;

    error InvalidDesiredAmount();
    error PoolNotInitialized(bytes32 poolId);
    error NotPositionOwner(address owner);
    error NothingDeposited();
    error InvalidLiquidity(uint128 requested, uint128 current);
    error AmountBelowMinimum(uint256 index, uint256 amount, uint256 minimum);

    address public immutable core;

    constructor(
        address core_
    ) {
        core = core_;
    }

    /* Mutators (delegatecalled by a Sickle) */

    /// @dev Ekubo sizes the deposit as the most liquidity both maximums
    /// allow at the current price (`BasePositions` maxLiquidity) and takes
    /// no amount minimums, so they are enforced here on what the Sickle
    /// actually spent. Native token0 is paid as msg.value; Positions returns
    /// what the deposit left unused within the same multicall.
    function addLiquidity(
        EkuboAddLiquidity memory params
    ) external override {
        if (
            params.amount0Desired > type(uint128).max
                || params.amount1Desired > type(uint128).max
        ) revert InvalidDesiredAmount();
        EkuboPosition memory target = params.position;
        bytes32 poolId = EkuboLib.poolId(target.poolKey);
        if (!EkuboLib.isInitialized(core, poolId)) {
            revert PoolNotInitialized(poolId);
        }
        bool mint = target.tokenId == 0;
        if (mint) {
            target.tokenId =
                target.positions.saltToId(address(this), params.salt);
        } else {
            _requireOwned(target);
        }
        uint128 liquidityBefore = target.liquidity();

        address token0 = target.poolKey.token0;
        address token1 = target.poolKey.token1;
        bool native = token0 == address(0);
        uint256 before0 = _balance(token0);
        uint256 before1 = _balance(token1);

        bytes[] memory calls = new bytes[](native ? 2 : 1);
        calls[0] = mint
            ? abi.encodeCall(
                IEkuboPositions.mintAndDepositWithSalt,
                (
                    params.salt,
                    target.poolKey,
                    target.tickLower,
                    target.tickUpper,
                    uint128(params.amount0Desired),
                    uint128(params.amount1Desired),
                    0
                )
            )
            : abi.encodeCall(
                IEkuboPositions.deposit,
                (
                    target.tokenId,
                    target.poolKey,
                    target.tickLower,
                    target.tickUpper,
                    uint128(params.amount0Desired),
                    uint128(params.amount1Desired),
                    0
                )
            );
        if (native) {
            calls[1] = abi.encodeCall(IEkuboPositions.refundNativeToken, ());
        }
        target.positions.multicall{ value: native ? params.amount0Desired : 0 }(
            calls
        );

        if (target.liquidity() <= liquidityBefore) revert NothingDeposited();
        _requireMinimum(0, _spent(token0, before0), params.amount0Min);
        _requireMinimum(1, _spent(token1, before1), params.amount1Min);
    }

    /// @dev Fees are always collected with the liquidity (withFees), and the
    /// minimums apply to the total the Sickle receives.
    function removeLiquidity(
        EkuboRemoveLiquidity memory params
    ) external override {
        EkuboPosition memory p = params.position;
        _requireOwned(p);
        uint128 current = p.liquidity();
        uint128 amount =
            params.liquidity == type(uint128).max ? current : params.liquidity;
        if (amount == 0 || amount > current) {
            revert InvalidLiquidity(params.liquidity, current);
        }

        address token0 = p.poolKey.token0;
        address token1 = p.poolKey.token1;
        uint256 before0 = _balance(token0);
        uint256 before1 = _balance(token1);

        p.positions
            .withdraw(
                p.tokenId,
                p.poolKey,
                p.tickLower,
                p.tickUpper,
                amount,
                address(this),
                true
            );

        _requireMinimum(0, _received(token0, before0), params.amount0Min);
        _requireMinimum(1, _received(token1, before1), params.amount1Min);
    }

    /// @dev Positions keeps SWAP_PROTOCOL_FEE_X64 of what it collects. Fees
    /// an extension still holds (SignedExclusiveSwap, MEVCapture and
    /// BoostedFees donate a timestamp's fees on the pool's first touch at a
    /// later timestamp) are not owed yet; the collect itself touches the pool
    /// and donates those from earlier timestamps first.
    function collectFees(
        EkuboPosition memory position
    ) external override {
        _requireOwned(position);
        position.positions
            .collectFees(
                position.tokenId,
                position.poolKey,
                position.tickLower,
                position.tickUpper,
                address(this)
            );
    }

    /* Views */

    function positionState(
        EkuboPosition memory position
    )
        external
        view
        override
        returns (
            uint128 liquidity,
            uint128 principal0,
            uint128 principal1,
            uint128 fees0,
            uint128 fees1
        )
    {
        (
            liquidity, principal0, principal1, fees0, fees1
        ) = position.positions
            .getPositionFeesAndLiquidity(
                position.tokenId,
                position.poolKey,
                position.tickLower,
                position.tickUpper
            );
        uint64 protocolFee = position.positions.SWAP_PROTOCOL_FEE_X64();
        fees0 = EkuboPositionLib.netOfProtocolFee(fees0, protocolFee);
        fees1 = EkuboPositionLib.netOfProtocolFee(fees1, protocolFee);
    }

    function poolState(
        EkuboPoolKey memory poolKey
    )
        external
        view
        override
        returns (uint256 sqrtRatioX128, int32 tick, uint128 liquidity)
    {
        uint96 sqrtRatio;
        (sqrtRatio, tick, liquidity) =
            EkuboLib.poolState(core, EkuboLib.poolId(poolKey));
        sqrtRatioX128 = EkuboLib.sqrtRatioToFixed(sqrtRatio);
    }

    /* Internal */

    function _requireOwned(
        EkuboPosition memory position
    ) private view {
        address owner = position.positions.ownerOf(position.tokenId);
        if (owner != address(this)) revert NotPositionOwner(owner);
    }

    function _balance(
        address token
    ) private view returns (uint256) {
        return token == address(0)
            ? address(this).balance
            : IERC20(token).balanceOf(address(this));
    }

    function _spent(
        address token,
        uint256 before
    ) private view returns (uint256) {
        uint256 current = _balance(token);
        return before > current ? before - current : 0;
    }

    function _received(
        address token,
        uint256 before
    ) private view returns (uint256) {
        uint256 current = _balance(token);
        return current > before ? current - before : 0;
    }

    function _requireMinimum(
        uint256 index,
        uint256 amount,
        uint256 minimum
    ) private pure {
        if (amount < minimum) {
            revert AmountBelowMinimum(index, amount, minimum);
        }
    }
}
