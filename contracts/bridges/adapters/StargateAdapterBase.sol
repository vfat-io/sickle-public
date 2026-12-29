// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { BridgeAdapterBase } from "./BridgeAdapterBase.sol";
import {
    OFTComposeMsgCodec
} from "contracts/bridges/libraries/OFTComposeMsgCodec.sol";
import {
    ILayerZeroComposer
} from "contracts/bridges/interfaces/ILayerZeroComposer.sol";
import {
    BridgeOogGuardLib
} from "contracts/bridges/libraries/BridgeOogGuardLib.sol";

interface IWETHStargate {
    function deposit() external payable;
}

/// @title StargateAdapterBase
/// @notice Shared Stargate adapter configuration and compose authentication.
abstract contract StargateAdapterBase is BridgeAdapterBase, ILayerZeroComposer {
    error NotWhitelistedPool(address pool);
    error NotWhitelistedSourceEid(uint32 srcEid);
    error UnauthorizedExecutor(address executor);
    error ComposeOutOfGas();
    error ZeroAddress();
    /// Thrown by the inherited `rescueETH(address)`. Use
    /// `rescueETH(address,uint256)`.
    error RescueAmountRequired();
    error InsufficientNativeBalance(
        uint256 expectedAmount, uint256 actualBalance
    );
    error InsufficientTokenBalance(
        address token, uint256 expectedAmount, uint256 actualBalance
    );
    /// Thrown when a compose `_guid` has already been consumed. Prevents
    /// replaying a failed-then-rescued compose against later same-token
    /// balances on the adapter.
    error ComposeAlreadyConsumed(bytes32 guid);
    /// @dev Used by adapter-side try/catch self-calls so guid consumption
    /// persists across downstream reverts.
    error OnlySelf();

    event WhitelistedPoolSet(address pool, address token, bool whitelisted);
    event WhitelistedSourceEidSet(uint32 srcEid, bool whitelisted);
    event WhitelistedExecutorSet(address executor, bool whitelisted);

    /// @notice Emitted when a compose `_guid` is marked consumed —
    /// either by a successful authorize-and-consume or by an admin
    /// explicitly invalidating it during a rescue.
    event ComposeGuidConsumed(bytes32 indexed guid);

    /// @notice Emitted when the outer `lzCompose` authorized a guid but
    /// the inner processing reverted.
    /// The guid stays consumed, so a LayerZero retry cannot replay against
    /// later same-token funds. `reason` is the raw revert payload from the
    /// inner self-call for off-chain triage.
    ///
    /// This event does not prove that the delivery's `amountLD` is on the
    /// adapter. `InsufficientNativeBalance` and `InsufficientTokenBalance`
    /// mean it was missing, for example because it was rescued earlier; do
    /// not rescue any principal for them. For other reasons, first subtract
    /// the deliveries that are still queued or parked from the balance. The
    /// remainder must cover `amountLD`, or the rescue takes another user's
    /// funds. Principal is the pool's asset: `rescueTokens` for an ERC20 pool,
    /// `rescueETH` for a native pool. `msg.value` sent with the compose is
    /// always native ETH and is rescued separately.
    event ComposeProcessingFailed(
        bytes32 indexed guid,
        address indexed from,
        uint32 indexed srcEid,
        bytes32 composeFrom,
        bytes reason
    );

    /// @notice Stargate pool / OFT addresses authorized to compose into this
    /// adapter.
    mapping(address => bool) public whitelistedPools;

    /// @notice Token address per whitelisted Stargate sender.
    /// @dev address(0) for native ETH pools.
    mapping(address => address) public poolTokens;

    /// @notice LayerZero source endpoint IDs allowed to reach this adapter.
    mapping(uint32 => bool) public whitelistedSourceEids;

    /// @notice LayerZero V2 executors authorized to drive `lzCompose` on this
    /// adapter (in addition to `admin` and payload-authenticated
    /// beneficiaries).
    mapping(address => bool) public whitelistedExecutors;

    address[] private _pools;
    mapping(address => uint256) private _poolIndexPlusOne;
    uint32[] private _sourceEids;
    mapping(uint32 => uint256) private _sourceEidIndexPlusOne;
    address[] private _executors;
    mapping(address => uint256) private _executorIndexPlusOne;

    /// @dev Outer frame gas reserve kept back from `lzComposeExternal` so
    /// OOG detection and `ComposeProcessingFailed` emission always succeed.
    uint256 internal constant OUTER_GAS_RESERVE = 35_000;

    /// @notice Tracks LayerZero compose `_guid`s already authenticated by
    /// this adapter (whether the downstream call succeeded or reverted).
    /// A consumed guid can never be replayed against later same-token
    /// balances on the adapter. Admins can invalidate additional guids
    /// explicitly via `invalidateComposeGuid` before or alongside a
    /// `rescueTokens` / `rescueETH` recovery.
    mapping(bytes32 guid => bool consumed) public consumedComposeGuid;

    /// @notice WETH (or equivalent wrapped-native) used to wrap native ETH
    /// pool deliveries before forwarding downstream.
    address public immutable weth;

    constructor(
        address admin_,
        address guardian_,
        address weth_
    ) BridgeAdapterBase(admin_, guardian_) {
        weth = weth_;
    }

    /// @notice LayerZero V2 compose callback. Authorizes the endpoint, pool,
    /// source EID, `_executor` (whitelisted executor, admin, or beneficiary
    /// self-execution), and subclass pre-consume checks before marking `_guid`
    /// consumed. Dispatches downstream processing through an explicit-gas
    /// self-call that reverts `ComposeOutOfGas` if the inner call exhausts its
    /// gas budget (leaving `EndpointV2.composeQueue` retriable), while genuine
    /// non-OOG reverts keep `_guid` consumed and emit
    /// `ComposeProcessingFailed`.
    function lzCompose(
        address _from,
        bytes32 _guid,
        bytes calldata _message,
        address _executor,
        bytes calldata
    ) external payable override {
        bytes memory callData;
        uint32 srcEid;
        bytes32 composeFrom;
        {
            address token;
            uint256 amountLD;
            bytes calldata userPayload;
            (token, amountLD, userPayload, srcEid, composeFrom) =
                _authorizeCompose(_from, _guid, _message, _executor);
            callData = abi.encodeCall(
                this.lzComposeExternal,
                (token, amountLD, userPayload, srcEid, composeFrom)
            );
        }
        (bool ok, bytes memory reason) = BridgeOogGuardLib.callSelfWithOogGuard(
            callData, msg.value, OUTER_GAS_RESERVE
        );
        if (!ok) {
            emit ComposeProcessingFailed(
                _guid, _from, srcEid, composeFrom, reason
            );
        }
    }

    /// @dev Subclass hook identifying the payload beneficiary allowed to
    /// self-execute `lzCompose` if the LayerZero Executor stalls or rotates.
    /// Must never revert on malformed payloads (return false instead).
    function _isAuthorizedSelfExecutor(
        address executor,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) internal view virtual returns (bool);

    /// @dev Optional pre-consume validation hook run after `_executor`
    /// authorization and before `consumedComposeGuid[_guid] = true`.
    function _beforeConsumeCompose(
        bytes calldata
    ) internal view virtual { }

    /// @dev Safely decode a canonical Solidity ABI `address` word at `offset`
    /// in `data` without reverting on short slices, dirty upper bits, or zero.
    function _tryDecodeAddressWord(
        bytes calldata data,
        uint256 offset
    ) internal pure returns (bool ok, address addr) {
        if (data.length < 32 || offset > data.length - 32) {
            return (false, address(0));
        }
        uint256 word = uint256(bytes32(data[offset:offset + 32]));
        if ((word >> 160) != 0) return (false, address(0));
        addr = address(uint160(word));
        if (addr == address(0)) return (false, address(0));
        return (true, addr);
    }

    /// @dev Self-callable inner dispatcher. Reverts on validation /
    /// downstream failure; the outer try/catch in `lzCompose` keeps the
    /// guid consumed regardless.
    function lzComposeExternal(
        address token,
        uint256 amountLD,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) external payable {
        if (msg.sender != address(this)) revert OnlySelf();
        _processCompose(token, amountLD, userPayload, srcEid, composeFrom);
    }

    /// @dev Adapter-specific compose handler. Implementations decode the
    /// user payload, prepare the inbound token via `_prepareInboundToken`,
    /// and forward to the downstream receiver/strategy.
    function _processCompose(
        address token,
        uint256 amountLD,
        bytes calldata userPayload,
        uint32 srcEid,
        bytes32 composeFrom
    ) internal virtual;

    /// @dev Native pool (token == address(0)): wraps exactly `amountLD` of
    /// the delivered ETH to WETH. ERC20 pool: validates the local balance
    /// is at least `amountLD`. Returns the effective token to forward.
    function _prepareInboundToken(
        address token,
        uint256 amountLD
    ) internal returns (address) {
        if (token == address(0)) {
            // `msg.value` is a separate LayerZero native drop (forwarded
            // downstream by the route adapter), not part of the bridged
            // delivery. Exclude it so wrapping `amountLD` cannot spend it.
            uint256 balance = address(this).balance - msg.value;
            if (balance < amountLD) {
                revert InsufficientNativeBalance(amountLD, balance);
            }
            IWETHStargate(weth).deposit{ value: amountLD }();
            return weth;
        }
        _requireSufficientTokenBalance(token, amountLD);
        return token;
    }

    receive() external payable { }

    function pools() external view returns (address[] memory) {
        return _pools;
    }

    function sourceEids() external view returns (uint32[] memory) {
        return _sourceEids;
    }

    /// @notice Enumerate the currently-allowed LayerZero compose executors.
    function executors() external view returns (address[] memory) {
        return _executors;
    }

    function setWhitelistedExecutor(
        address executor,
        bool whitelisted
    ) external onlyAdmin {
        _setWhitelistedExecutor(executor, whitelisted);
    }

    /// @notice Emergency-disable an executor without waiting on governance.
    /// Re-enabling still requires the admin path.
    function emergencyDisableExecutor(
        address executor
    ) external onlyGuardianOrAdmin {
        _setWhitelistedExecutor(executor, false);
    }

    function _setWhitelistedExecutor(
        address executor,
        bool whitelisted
    ) internal {
        if (whitelisted && executor == address(0)) {
            revert ZeroAddress();
        }
        bool currentlyAllowed = whitelistedExecutors[executor];
        if (currentlyAllowed == whitelisted) return;

        whitelistedExecutors[executor] = whitelisted;
        if (whitelisted) {
            _executorIndexPlusOne[executor] = _executors.length + 1;
            _executors.push(executor);
        } else {
            uint256 indexPlusOne = _executorIndexPlusOne[executor];
            uint256 index = indexPlusOne - 1;
            uint256 lastIndex = _executors.length - 1;
            if (index != lastIndex) {
                address last = _executors[lastIndex];
                _executors[index] = last;
                _executorIndexPlusOne[last] = index + 1;
            }
            _executors.pop();
            delete _executorIndexPlusOne[executor];
        }
        emit WhitelistedExecutorSet(executor, whitelisted);
    }

    function setWhitelistedPool(
        address pool,
        address token,
        bool whitelisted
    ) external onlyAdmin {
        bool currentlyAllowed = whitelistedPools[pool];
        if (currentlyAllowed == whitelisted) {
            if (whitelisted && poolTokens[pool] != token) {
                poolTokens[pool] = token;
                emit WhitelistedPoolSet(pool, token, true);
            }
            return;
        }

        whitelistedPools[pool] = whitelisted;
        if (whitelisted) {
            poolTokens[pool] = token;
            _poolIndexPlusOne[pool] = _pools.length + 1;
            _pools.push(pool);
            emit WhitelistedPoolSet(pool, token, true);
            return;
        }

        uint256 indexPlusOne = _poolIndexPlusOne[pool];
        uint256 index = indexPlusOne - 1;
        uint256 lastIndex = _pools.length - 1;
        if (index != lastIndex) {
            address last = _pools[lastIndex];
            _pools[index] = last;
            _poolIndexPlusOne[last] = index + 1;
        }
        _pools.pop();
        delete _poolIndexPlusOne[pool];
        emit WhitelistedPoolSet(pool, poolTokens[pool], false);
    }

    function setWhitelistedSourceEid(
        uint32 srcEid,
        bool whitelisted
    ) external onlyAdmin {
        bool currentlyAllowed = whitelistedSourceEids[srcEid];
        if (currentlyAllowed == whitelisted) return;

        whitelistedSourceEids[srcEid] = whitelisted;
        if (whitelisted) {
            _sourceEidIndexPlusOne[srcEid] = _sourceEids.length + 1;
            _sourceEids.push(srcEid);
        } else {
            uint256 indexPlusOne = _sourceEidIndexPlusOne[srcEid];
            uint256 index = indexPlusOne - 1;
            uint256 lastIndex = _sourceEids.length - 1;
            if (index != lastIndex) {
                uint32 last = _sourceEids[lastIndex];
                _sourceEids[index] = last;
                _sourceEidIndexPlusOne[last] = index + 1;
            }
            _sourceEids.pop();
            delete _sourceEidIndexPlusOne[srcEid];
        }
        emit WhitelistedSourceEidSet(srcEid, whitelisted);
    }

    function _requireSufficientTokenBalance(
        address token,
        uint256 amountLD
    ) internal view {
        uint256 balance = _tokenBalance(token);
        if (balance < amountLD) {
            revert InsufficientTokenBalance(token, amountLD, balance);
        }
    }

    function _authorizeCompose(
        address _from,
        bytes32 _guid,
        bytes calldata _message,
        address _executor
    )
        internal
        returns (
            address token,
            uint256 amountLD,
            bytes calldata userPayload,
            uint32 srcEid,
            bytes32 composeFrom
        )
    {
        _onlyWhitelistedEndpoint();
        if (!whitelistedPools[_from]) revert NotWhitelistedPool(_from);

        srcEid = OFTComposeMsgCodec.srcEid(_message);
        if (!whitelistedSourceEids[srcEid]) {
            revert NotWhitelistedSourceEid(srcEid);
        }

        composeFrom = OFTComposeMsgCodec.composeFrom(_message);
        userPayload = OFTComposeMsgCodec.composeMsg(_message);

        if (
            !whitelistedExecutors[_executor] && _executor != admin
                && !_isAuthorizedSelfExecutor(
                    _executor, userPayload, srcEid, composeFrom
                )
        ) {
            revert UnauthorizedExecutor(_executor);
        }

        _beforeConsumeCompose(userPayload);

        // Mark the compose guid as consumed. The flag only persists across
        // a downstream revert when the outer `lzCompose` catches a non-OOG
        // revert without reverting. An OOG revert or any pre-consume check
        // above rolls back this assignment so `EndpointV2.composeQueue` stays
        // retriable.
        //
        // A balance below `amountLD` consumes the guid too, and must. The
        // adapter cannot tell a delivery that was already rescued from one
        // that was starved by an oversized rescue. If the shortfall reverted
        // instead, a rescued delivery's compose would stay queued and could
        // later run on another user's funds. Healthy deliveries are protected
        // by the explicit amounts on `rescueTokens` / `rescueETH`.
        if (consumedComposeGuid[_guid]) {
            revert ComposeAlreadyConsumed(_guid);
        }
        consumedComposeGuid[_guid] = true;
        emit ComposeGuidConsumed(_guid);

        token = poolTokens[_from];
        amountLD = OFTComposeMsgCodec.amountLD(_message);
    }

    /// @notice Admin handle to invalidate a compose `_guid` so it can
    /// never trigger an `lzCompose` callback on this adapter. Required when
    /// rescuing a delivery whose compose has not run: invalidate the guid
    /// before, or in the same transaction as, `rescueTokens` / `rescueETH`.
    /// Otherwise the queued compose can spend another delivery's balance. A
    /// guid reported by `ComposeProcessingFailed` is already consumed.
    function invalidateComposeGuid(
        bytes32 guid
    ) external onlyAdmin {
        if (consumedComposeGuid[guid]) return;
        consumedComposeGuid[guid] = true;
        emit ComposeGuidConsumed(guid);
    }

    /// @notice Recover `amount` of native ETH held by this adapter.
    /// @dev Takes an explicit amount, like `rescueTokens`, because the balance
    /// can include native deliveries whose compose has not run yet. Reverts
    /// when `amount` exceeds the balance.
    function rescueETH(
        address to,
        uint256 amount
    ) external onlyAdmin {
        SafeTransferLib.safeTransferETH(to, amount);
    }

    /// @dev The inherited form sends the whole balance, including deliveries
    /// that are still pending, so it is disabled here.
    function rescueETH(
        address
    ) external pure override {
        revert RescueAmountRequired();
    }
}
