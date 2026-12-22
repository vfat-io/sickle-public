// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { SafeTransferLib } from "solmate/utils/SafeTransferLib.sol";
import { BridgeAdapterBase } from "./BridgeAdapterBase.sol";
import {
    BridgeDepositStrategy
} from "contracts/strategies/BridgeDepositStrategy.sol";
import {
    BridgeOogGuardLib
} from "contracts/bridges/libraries/BridgeOogGuardLib.sol";
import {
    IOmnibridgeAmb,
    IOmnibridgeMediator,
    IOmnibridgeReceiver
} from "contracts/bridges/interfaces/IOmnibridge.sol";

/// @title OmnibridgeDepositAdapter
/// @notice Destination adapter for the xDai-fork Omnibridge that connects
/// Ethereum (`ForeignOmnibridge`) and PulseChain (`HomeOmnibridge`). Turns an
/// arrival into a farm entry: the sender calls
/// `relayTokensAndCall(token, thisAdapter, value, payload)` on the origin
/// mediator, the destination mediator delivers the local ERC20 here and then
/// calls `onTokenBridged`, and this contract hands the tokens to
/// `BridgeDepositStrategy`.
///
/// One implementation serves both sides; the direction is fixed by the
/// constructor. On PulseChain it receives the Omnibridge-minted canonical
/// assets (`DAI from Ethereum`, `USD Coin from Ethereum`); on Ethereum it
/// receives the unlocked mainnet original.
///
/// @dev **A failed delivery is recorded, not reverted.**
/// `BasicOmnibridge._receiverCallback` is a bare `.call` with the result
/// discarded, and it runs *after* `_handleTokens` has already minted or
/// unlocked to the recipient. Reverting here therefore does not bounce the
/// delivery the way an Across fill bounces: the AMB still marks the message
/// executed, and the tokens sit here. Worse, a reverted frame cannot record
/// anything, so those tokens would be indistinguishable from the next
/// delivery's — see the attribution note below.
///
/// So exactly one failure reverts: a caller that is not the pinned mediator,
/// which by construction delivered nothing and leaves nothing behind. Every
/// later failure — endpoint disabled, unexpected origin, undecodable
/// payload, a deposit that throws or runs low on gas — books the delivery
/// into
/// `nonPendingStrandedBalance` or `pendingBalance` (whose sum is returned by
/// `strandedBalance`) and returns, emitting `OmnibridgeDeliveryStranded` so
/// the loss is visible rather than silent.
///
/// When a genuine delivery (endpoint enabled, origin valid, `delivered > 0`)
/// fails in `depositBridgedTokens` or enters the low-gas `STRAND_GAS_RESERVE`
/// guard, the adapter reads `IOmnibridgeAmb.messageId()` via safe
/// `staticcall`. If readable, non-zero, and unused, it records a single-slot
/// commitment `pendingDeliveryHash[messageId] = keccak256(abi.encode(token,
/// delivered, keccak256(data)))`, increments `pendingBalance[token]`, and
/// emits `OmnibridgeDeliveryPending` alongside `OmnibridgeDeliveryStranded`.
/// Anyone can then call `retryDeposit` with the original payload and adequate
/// gas (or the payload's `sickleOwner` can call `refundPendingDeposit`).
/// Non-retryable strands (disabled endpoint, unexpected origin, missing/zero
/// or colliding `messageId`) book to `nonPendingStrandedBalance` and are
/// released by `rescueTokens`. Admin can also release a specific pending entry
/// via `rescuePendingDeposit`; `rescueTokens` refuses to dip into
/// `pendingBalance`.
///
/// On the callback path (`onTokenBridged` -> `depositBridgedTokens`), this
/// adapter calls `executeDeposit` (wrapped with
/// `BridgeOogGuardLib.callWithGasAccounting`) whenever the user's `Sickle`
/// does not yet exist or `token` is absent from `params.sweepTokens`, so
/// genuine deterministic failures fall back directly to `sickleOwner` while an
/// inner OOG fallback (detected via an undeployed `Sickle` or an unexpected
/// owner credit) reverts `ComposeOutOfGas()` and parks as a retryable
/// pending delivery. In the sole ambiguous case (an existing `Sickle` with
/// `token` in `params.sweepTokens`, where a taxed fallback refund cannot be
/// distinguished from a dust sweep by balance deltas alone), it routes to
/// `executeDepositStrict` inside `onTokenBridged`'s `try`/`catch`: inner OOG
/// reverts cleanly and parks for permissionless retry, tight-gas successes
/// with dust sweeps still complete, and invalid/expired signatures or amounts
/// below `minAmount` still fall back to `sickleOwner`.
///
/// On the direct retry path (`retryDeposit`), there is no swallowed mediator
/// callback, so it calls `executeDepositStrict`: any low-gas retry (including
/// an inner OOG at any call depth) reverts atomically and leaves the pending
/// entry intact and retriable, while bad/expired signatures or amounts below
/// `minAmount` still fall back to `sickleOwner`.
///
/// @dev **Attribution: `value` is what was announced, not what arrived.**
/// `HomeOmnibridge._handleTokens` deducts `FOREIGN_TO_HOME_FEE` and releases
/// `valueToBridge = _value - fee`, but `handleBridgedTokensAndCall` then
/// invokes the callback with the pre-fee `_value`. Fee-on-transfer tokens
/// under-deliver the same way. So the delivered amount must be measured, and
/// measuring it as `min(balance, value)` would let a short delivery top
/// itself up out of tokens an *earlier* delivery left behind — real theft
/// between users, since `relayTokensAndCall` is permissionless and anyone
/// can repeat it.
///
/// `strandedBalance(token)` (`nonPendingStrandedBalance[token] +
/// pendingBalance[token]`) is therefore subtracted first: what this message
/// delivered is `balance - strandedBalance(token)`, capped at `value`
/// because nothing above the announced amount belongs to it. The fee is zero
/// for both PulseChain stablecoins today, but the fee manager
/// (`0xBa86ca0AECA30247F9E2fd8736879997bCD01dc4`) is mutable and this
/// adapter accepts every registered token.
///
/// The ledger only tracks what arrived *through the callback*. Tokens sent
/// to this address directly are not attributed to anyone and the next
/// delivery may absorb them up to its own `value` — the same property every
/// adapter in this repo has, and not a claim any user holds.
///
/// @dev **Destination gas and low-gas relay exposure.** Both AMBs cap a
/// message at `maxGasPerTx` = 2M and both mediators request 2M. On PulseChain,
/// `HomeAMB.executeAffirmation` is `onlyValidator`, so callbacks reliably
/// receive the fixed gas grant. On Ethereum, however, `ForeignAMB`
/// (`0xd0764FAe29E0a6a96fF685f71CfC685456D5636c`) exposes permissionless
/// `safeExecuteSignaturesWithGasLimit(bytes,bytes,uint32)` (`0xe6d562a1`),
/// allowing any caller to relay a signed message with arbitrarily low gas.
///
/// `STRAND_GAS_RESERVE` is withheld from `depositBridgedTokens` so the
/// recording arm of the `try`/`catch` is affordable whenever enough gas
/// enters `onTokenBridged`. When `gasleft() < STRAND_GAS_RESERVE`, the
/// adapter skips `depositBridgedTokens` and records the pending delivery
/// directly, minimizing the cold-write path to two storage slots
/// (`pendingDeliveryHash` and `pendingBalance`), one warm `messageId()`
/// `staticcall`, calldata hashing, and events. That closes the wide low-gas
/// band (deposit OOG -> permissionless `retryDeposit`). A narrow residual
/// upstream band remains whenever `ForeignOmnibridge` leaves too little gas
/// inside `onTokenBridged` for even those two `SSTORE`s: `onTokenBridged`
/// OOGs before recording anything, the mediator discards the revert after
/// unlocking tokens, and `ForeignAMB` marks the message executed. Those
/// unattributed tokens remain recoverable only via `onlyAdmin rescueTokens`.
///
/// @dev **Endpoint kill switch.** `whitelistedBridgeEndpoints[mediator]` is
/// checked on `onTokenBridged` (stranding to `nonPendingStrandedBalance`),
/// `retryDeposit`, and `refundPendingDeposit` (both reverting
/// `NotWhitelistedBridgeEndpoint`). Disabling the mediator therefore freezes
/// both new arrivals and parked deliveries until an admin re-enables it or
/// calls `rescuePendingDeposit`.
///
/// @dev **Authentication.** `BridgeLib` validates only the bridge contract
/// and the selector; it deliberately does not look at the recipient encoded
/// inside `bridgeCalldata`, and `relayTokensAndCall` is permissionless
/// anyway — anyone may bridge to this adapter with a payload of their
/// choosing. Three independent layers carry the weight:
///
///   1. `msg.sender` must be the pinned local mediator, and that mediator
///      must still be whitelisted — the whitelist stays as the guardian's
///      emergency kill switch over a caller that is otherwise fixed at
///      deploy time.
///   2. The pinned AMB must currently be executing a message from the pinned
///      remote mediator, on the pinned source chain. This does not restate
///      the mediator's own `onlyMediator` check: that check reads the
///      mediator's *mutable* `bridgeContract()` and
///      `mediatorContractOnOtherSide()`, whereas these are fixed here at
///      deploy time, so a re-pointed mediator fails closed instead of
///      redirecting authentication. The AMB zeroes all three context slots
///      after execution and refuses nested messages, so the check also
///      proves a message is genuinely in flight.
///   3. Authorship of the *payload* is proven by the EIP-712 signature
///      `BridgeDepositStrategy` verifies over `(owner, token, params,
///      intentId, deadline)`. Layers 1 and 2 prove the tokens came through
///      the bridge; only the signature proves who asked for the farm entry.
///
/// Pinning the origin trades availability for that guarantee: if the bridge
/// operators re-point the mediator at a new AMB, arrivals strand until this
/// adapter is redeployed. `originConfigMatchesMediator` makes that drift
/// observable before it bites.
///
/// @dev ERC20 only. `relayTokensAndCall` takes a registered ERC20; native PLS
/// and ETH reach the bridge through `WETHOmnibridgeRouter`, which exposes no
/// payload argument and so cannot produce a callback.
contract OmnibridgeDepositAdapter is BridgeAdapterBase, IOmnibridgeReceiver {
    /// @notice Why a delivery was booked to the stranded ledger instead of
    /// being deposited.
    enum StrandReason {
        /// The guardian or admin has disabled the mediator endpoint.
        EndpointDisabled,
        /// The AMB is not relaying from the pinned remote mediator.
        UnexpectedMessageSender,
        /// The in-flight message did not originate on the pinned chain.
        UnexpectedSourceChainId,
        /// The mediator announced a value but delivered nothing new.
        NothingDelivered,
        /// The payload would not decode, or the deposit threw or lacked gas.
        DepositFailed
    }

    /// @notice Thrown when a caller other than the pinned mediator invokes
    /// the callback.
    error NotOmnibridgeMediator();
    /// @notice Thrown when `depositBridgedTokens` is called by anyone but
    /// this contract.
    error OnlySelf();
    /// @notice Thrown when a constructor argument that the origin proof
    /// depends on is left at its zero value.
    error InvalidOmnibridgeOrigin();
    /// @notice Thrown when no pending delivery exists for `messageId`.
    error PendingDeliveryNotFound();
    /// @notice Thrown when `(token, amount, data/dataHash)` does not match
    /// the stored commitment for `messageId`.
    error InvalidPendingDelivery();
    /// @notice Thrown when `rescueTokens` would withdraw tokens reserved for
    /// pending deliveries.
    error PendingBalanceReserved();
    /// @notice Thrown when someone other than the payload's `sickleOwner`
    /// calls `refundPendingDeposit`.
    error NotPendingDeliveryOwner();
    /// @notice Thrown when the adapter's token balance is unreadable or below
    /// `nonPendingStrandedBalance[token] + pendingBalance[token]`, so
    /// consuming a pending entry could underfund another reservation.
    error InsufficientPendingBacking();
    /// @notice Thrown when the strategy's token balance cannot be read while
    /// measuring the actual delivery credit.
    error TokenBalanceReadFailed();
    /// @notice Thrown when transferring tokens to `strategy` yields zero
    /// measured credit (e.g. 100% transfer fee or no-op transfer).
    error ZeroStrategyCredit();

    /// @notice A delivery this adapter could not deposit. `amount` is added
    /// to `pendingBalance[token]` when retryable (accompanied by
    /// `OmnibridgeDeliveryPending`) or to `nonPendingStrandedBalance[token]`
    /// otherwise.
    event OmnibridgeDeliveryStranded(
        address indexed token, uint256 amount, StrandReason reason
    );

    /// @notice A genuine delivery that failed or hit low gas and can be
    /// replayed via `retryDeposit` (or refunded via `refundPendingDeposit` or
    /// rescued via `rescuePendingDeposit`).
    event OmnibridgeDeliveryPending(
        bytes32 indexed messageId,
        address indexed token,
        uint256 amount,
        bytes32 dataHash
    );

    /// @notice Emitted when a pending delivery is replayed via `retryDeposit`.
    event PendingDepositRetried(
        bytes32 indexed messageId, address indexed token, uint256 amount
    );

    /// @notice Emitted when a pending delivery is refunded directly to its
    /// `sickleOwner` via `refundPendingDeposit`.
    event PendingDepositRefunded(
        bytes32 indexed messageId,
        address indexed token,
        address indexed to,
        uint256 amount
    );

    /// @notice Emitted when an admin rescues a specific pending delivery via
    /// `rescuePendingDeposit`.
    event PendingDepositRescued(
        bytes32 indexed messageId,
        address indexed token,
        address indexed to,
        uint256 amount
    );

    /// @notice Emitted by `rescueTokens` and `rescuePendingDeposit` so the
    /// ledger movement is auditable alongside the transfer.
    event StrandedBalanceRescued(
        address indexed token, address indexed to, uint256 amount
    );

    struct DepositGuardContext {
        address token;
        uint256 credited;
        address sickleOwner;
        bytes32 intentId;
        bool hasTokenSweep;
    }

    /// @dev Gas withheld from `depositBridgedTokens` so the recording arm of
    /// the try/catch is always affordable. Sized well above two cold SSTOREs
    /// (`pendingDeliveryHash` and `pendingBalance`), one warm `messageId()`
    /// `staticcall`, calldata hashing, and events. When `gasleft()` is below
    /// this threshold, `onTokenBridged` skips `depositBridgedTokens` and
    /// attempts to record the pending delivery directly.
    uint256 internal constant STRAND_GAS_RESERVE = 100_000;

    /// @dev Gas kept in `depositBridgedTokens` after calling
    /// `strategy.executeDeposit` so post-call OOG-fallback inspection
    /// (`usedIntentIds` + `balanceOf`) completes cleanly.
    uint256 internal constant STRATEGY_POST_CHECK_RESERVE = 35_000;

    BridgeDepositStrategy public immutable strategy;

    /// @notice Omnibridge mediator on this chain — the only permitted caller.
    address public immutable mediator;

    /// @notice AMB on this chain, pinned so the origin proof does not read
    /// through the mediator's mutable configuration.
    IOmnibridgeAmb public immutable amb;

    /// @notice Mediator on the origin chain that messages must come from.
    address public immutable remoteMediator;

    /// @notice Chain id that messages must originate on.
    uint256 public immutable sourceChainId;

    /// @notice Tokens held here from non-retryable failed deliveries. No
    /// later delivery may spend them; recoverable only via `rescueTokens`.
    mapping(address => uint256) public nonPendingStrandedBalance;

    /// @notice Tokens reserved for retryable pending deliveries keyed in
    /// `pendingDeliveryHash`. Protected from both later deliveries and
    /// `rescueTokens` until retried, refunded, or rescued per `messageId`.
    mapping(address => uint256) public pendingBalance;

    /// @notice Single-slot commitment for each retryable failed delivery:
    /// `messageId => keccak256(abi.encode(token, delivered, keccak256(data)))`.
    mapping(bytes32 => bytes32) public pendingDeliveryHash;

    constructor(
        address strategy_,
        address mediator_,
        address amb_,
        address remoteMediator_,
        uint256 sourceChainId_,
        address admin_,
        address guardian_
    ) BridgeAdapterBase(admin_, guardian_) {
        // A zero remote mediator or source chain id would make the origin
        // proof vacuous, since the AMB reads back zero when idle.
        if (
            strategy_ == address(0) || mediator_ == address(0)
                || amb_ == address(0) || remoteMediator_ == address(0)
                || sourceChainId_ == 0
        ) {
            revert InvalidOmnibridgeOrigin();
        }
        strategy = BridgeDepositStrategy(strategy_);
        mediator = mediator_;
        amb = IOmnibridgeAmb(amb_);
        remoteMediator = remoteMediator_;
        sourceChainId = sourceChainId_;
    }

    /// @notice Total tokens held here on behalf of earlier deliveries this
    /// adapter could not deposit (`nonPendingStrandedBalance +
    /// pendingBalance`). No later delivery may spend them.
    function strandedBalance(
        address token
    ) public view returns (uint256) {
        return nonPendingStrandedBalance[token] + pendingBalance[token];
    }

    /// @notice Compute the commitment stored in `pendingDeliveryHash`.
    function pendingDeliveryCommitment(
        address token,
        uint256 amount,
        bytes32 dataHash
    ) public pure returns (bytes32) {
        return keccak256(abi.encode(token, amount, dataHash));
    }

    /// @notice Omnibridge destination callback. Attributes what this message
    /// actually delivered, then executes the signed farm entry.
    /// @param token Local ERC20 the mediator delivered to this adapter.
    /// @param value Amount the mediator *announced*, which is the pre-fee
    /// figure and so may exceed what arrived.
    /// @param data `abi.encode(sickleOwner, params, intentId, deadline,
    /// signature)`.
    function onTokenBridged(
        address token,
        uint256 value,
        bytes calldata data
    ) external override {
        // The only revert in this function. A caller that is not the pinned
        // mediator delivered nothing, so bouncing it strands nothing.
        if (msg.sender != mediator) revert NotOmnibridgeMediator();

        uint256 nonPending = nonPendingStrandedBalance[token];
        uint256 pending = pendingBalance[token];
        uint256 stranded = nonPending + pending;
        uint256 balance = _tokenBalance(token);
        uint256 delivered = balance > stranded ? balance - stranded : 0;
        if (delivered > value) delivered = value;

        if (!whitelistedBridgeEndpoints[msg.sender]) {
            _strandNonPending(
                token, nonPending, delivered, StrandReason.EndpointDisabled
            );
            return;
        }

        (bool originOk, StrandReason originReason) = _checkOrigin();
        if (!originOk) {
            _strandNonPending(token, nonPending, delivered, originReason);
            return;
        }

        // Nothing arrived that belongs to this message. Returning without
        // touching the strategy keeps the payload's `intentId` unconsumed,
        // so the owner can still be credited by a later delivery.
        if (delivered == 0) {
            _strandNonPending(
                token, nonPending, 0, StrandReason.NothingDelivered
            );
            return;
        }

        if (gasleft() < STRAND_GAS_RESERVE) {
            _strandPending(
                token,
                nonPending,
                pending,
                delivered,
                data,
                StrandReason.DepositFailed
            );
            return;
        }

        try this.depositBridgedTokens{ gas: gasleft() - STRAND_GAS_RESERVE }(
            token, delivered, data
        ) { }
        catch {
            _strandPending(
                token,
                nonPending,
                pending,
                delivered,
                data,
                StrandReason.DepositFailed
            );
        }
    }

    /// @notice Decode the payload and drive the deposit.
    /// @dev External only so `onTokenBridged` can `try`/`catch` it: an
    /// undecodable payload or a throwing deposit must roll the token
    /// transfer back and be recorded, not propagate. Uses `executeDeposit`
    /// wrapped with `BridgeOogGuardLib.callWithGasAccounting` when fallback
    /// detection is exact (absent `Sickle` or `token` not swept), and
    /// `executeDepositStrict` when an existing `Sickle` plus `sweepTokens`
    /// containing `token` would make a taxed fallback ambiguous against a
    /// dust sweep.
    function depositBridgedTokens(
        address token,
        uint256 amount,
        bytes calldata data
    ) external {
        if (msg.sender != address(this)) revert OnlySelf();

        (
            address sickleOwner,
            BridgeDepositStrategy.DepositParams memory params,
            bytes32 intentId,
            uint256 deadline,
            bytes memory signature
        ) = _decodePayload(data);

        uint256 credited =
            _transferAndMeasureCredit(token, address(strategy), amount);
        bool hasTokenSweep = _containsAddress(params.sweepTokens, token);
        if (hasTokenSweep && _hasExistingSickle(sickleOwner)) {
            strategy.executeDepositStrict(
                token,
                credited,
                sickleOwner,
                params,
                intentId,
                deadline,
                signature
            );
            return;
        }
        DepositGuardContext memory ctx = DepositGuardContext({
            token: token,
            credited: credited,
            sickleOwner: sickleOwner,
            intentId: intentId,
            hasTokenSweep: hasTokenSweep
        });
        bytes memory callData = abi.encodeCall(
            strategy.executeDeposit,
            (
                token,
                credited,
                sickleOwner,
                params,
                intentId,
                deadline,
                signature
            )
        );
        _executeStrategyDepositGuarded(ctx, callData);
    }

    /// @notice Replay a pending delivery recorded after a failed or low-gas
    /// callback. Permissionless so any user or keeper can finish the deposit
    /// with adequate gas.
    /// @dev Enforces `whitelistedBridgeEndpoints[mediator]` so a guardian kill
    /// switch freezes parked deliveries too. Routes to `executeDepositStrict`
    /// so a low-gas retry (including an inner OOG at any call depth) reverts
    /// atomically and leaves the pending entry intact and retriable. Non-
    /// execution failures (invalid or expired signature, already-used
    /// `intentId`, or amount below `minAmount`) still fall back to
    /// `sickleOwner`.
    function retryDeposit(
        bytes32 messageId,
        address token,
        uint256 amount,
        bytes calldata data
    ) external {
        if (!whitelistedBridgeEndpoints[mediator]) {
            revert NotWhitelistedBridgeEndpoint();
        }
        _consumePendingDelivery(messageId, token, amount, data);

        (
            address sickleOwner,
            BridgeDepositStrategy.DepositParams memory params,
            bytes32 intentId,
            uint256 deadline,
            bytes memory signature
        ) = _decodePayload(data);

        uint256 credited =
            _transferAndMeasureCredit(token, address(strategy), amount);
        strategy.executeDepositStrict(
            token, credited, sickleOwner, params, intentId, deadline, signature
        );

        emit PendingDepositRetried(messageId, token, amount);
    }

    /// @notice Allow the `sickleOwner` named in a pending delivery's original
    /// payload to withdraw those tokens directly without waiting for
    /// `deadline` or admin rescue.
    /// @dev Enforces `whitelistedBridgeEndpoints[mediator]` to match
    /// `onTokenBridged` and `retryDeposit`. Does not interact with `strategy`,
    /// so owners can exit even while `strategy` is paused.
    function refundPendingDeposit(
        bytes32 messageId,
        address token,
        uint256 amount,
        bytes calldata data
    ) external {
        if (!whitelistedBridgeEndpoints[mediator]) {
            revert NotWhitelistedBridgeEndpoint();
        }
        _consumePendingDelivery(messageId, token, amount, data);

        (address sickleOwner,,,,) = _decodePayload(data);
        if (msg.sender != sickleOwner) revert NotPendingDeliveryOwner();

        SafeTransferLib.safeTransfer(token, sickleOwner, amount);
        emit PendingDepositRefunded(messageId, token, sickleOwner, amount);
    }

    /// @notice Rescue unreserved tokens, keeping the stranded ledger in step.
    /// @dev Overrides the base so a rescue cannot dip into `pendingBalance`
    /// (which would leave pending entries able to claim another delivery's
    /// tokens), and debits unaccounted surplus before reducing
    /// `nonPendingStrandedBalance` so recovering surplus never unbooks an
    /// earlier non-pending delivery. Use `rescuePendingDeposit` to release a
    /// specific pending entry.
    function rescueTokens(
        address token,
        address to,
        uint256 amount
    ) external override onlyAdmin {
        uint256 pending = pendingBalance[token];
        (bool balOk, uint256 balance) =
            _tryAccountTokenBalance(token, address(this));
        if (!balOk || balance < pending || amount > balance - pending) {
            revert PendingBalanceReserved();
        }
        uint256 nonPending = nonPendingStrandedBalance[token];
        uint256 reserved = nonPending + pending;
        uint256 surplus = balance > reserved ? balance - reserved : 0;
        if (amount > surplus && nonPending > 0) {
            uint256 fromNonPending = amount - surplus;
            nonPendingStrandedBalance[token] =
                fromNonPending >= nonPending ? 0 : nonPending - fromNonPending;
        }
        SafeTransferLib.safeTransfer(token, to, amount);
        emit StrandedBalanceRescued(token, to, amount);
    }

    /// @notice Rescue a specific pending delivery (for example, an undecodable
    /// payload or a delivery parked while the mediator endpoint is disabled).
    /// @dev Clears `pendingDeliveryHash[messageId]` and decrements
    /// `pendingBalance[token]` before transferring. On a readable balance,
    /// transfers at most what remains above all other pending entries; any
    /// shortfall is a confirmed realized loss and is not added to
    /// `nonPendingStrandedBalance` (so future deliveries are not short-
    /// credited). On an unreadable balance (`balanceOf` failure), transfers
    /// nothing and moves `amount` to `nonPendingStrandedBalance[token]` so
    /// unverified tokens remain protected if reads recover.
    function rescuePendingDeposit(
        bytes32 messageId,
        address token,
        uint256 amount,
        bytes32 dataHash,
        address to
    ) external onlyAdmin {
        bytes32 expected = pendingDeliveryHash[messageId];
        if (expected == bytes32(0)) revert PendingDeliveryNotFound();
        if (expected != pendingDeliveryCommitment(token, amount, dataHash)) {
            revert InvalidPendingDelivery();
        }

        delete pendingDeliveryHash[messageId];
        uint256 newPending = pendingBalance[token] - amount;
        pendingBalance[token] = newPending;
        uint256 reservedOthers = nonPendingStrandedBalance[token] + newPending;

        (bool balOk, uint256 balance) =
            _tryAccountTokenBalance(token, address(this));
        uint256 toSend;
        if (!balOk) {
            nonPendingStrandedBalance[token] += amount;
        } else {
            uint256 available =
                balance > reservedOthers ? balance - reservedOthers : 0;
            toSend = amount < available ? amount : available;
            if (toSend > 0) {
                SafeTransferLib.safeTransfer(token, to, toSend);
            }
        }

        emit PendingDepositRescued(messageId, token, to, toSend);
        if (toSend > 0) {
            emit StrandedBalanceRescued(token, to, toSend);
        }
    }

    /// @notice True while the pinned mediator still agrees with the origin
    /// this adapter was deployed against.
    /// @dev The origin is immutable by design, so drift here is a redeploy
    /// signal rather than something configuration can repair. Exposed so
    /// monitoring catches it before an arrival strands.
    function originConfigMatchesMediator() external view returns (bool) {
        return IOmnibridgeMediator(mediator).bridgeContract() == address(amb)
            && IOmnibridgeMediator(mediator).mediatorContractOnOtherSide()
                == remoteMediator;
    }

    function _consumePendingDelivery(
        bytes32 messageId,
        address token,
        uint256 amount,
        bytes calldata data
    ) internal {
        bytes32 expected = pendingDeliveryHash[messageId];
        if (expected == bytes32(0)) revert PendingDeliveryNotFound();
        if (
            expected
                != pendingDeliveryCommitment(
                    token, amount, _keccakCalldata(data)
                )
        ) {
            revert InvalidPendingDelivery();
        }
        uint256 pending = pendingBalance[token];
        uint256 totalReserved = nonPendingStrandedBalance[token] + pending;
        (bool balOk, uint256 balance) =
            _tryAccountTokenBalance(token, address(this));
        if (!balOk || balance < totalReserved) {
            revert InsufficientPendingBacking();
        }
        delete pendingDeliveryHash[messageId];
        pendingBalance[token] = pending - amount;
    }

    function _transferAndMeasureCredit(
        address token,
        address recipient,
        uint256 amount
    ) internal returns (uint256 credited) {
        (bool beforeOk, uint256 balBefore) =
            _tryAccountTokenBalance(token, recipient);
        if (!beforeOk) revert TokenBalanceReadFailed();
        SafeTransferLib.safeTransfer(token, recipient, amount);
        (bool afterOk, uint256 balAfter) =
            _tryAccountTokenBalance(token, recipient);
        if (!afterOk) revert TokenBalanceReadFailed();
        if (balAfter <= balBefore) revert ZeroStrategyCredit();
        credited = balAfter - balBefore;
        if (credited > amount) credited = amount;
    }

    function _decodePayload(
        bytes calldata data
    )
        internal
        pure
        returns (
            address sickleOwner,
            BridgeDepositStrategy.DepositParams memory params,
            bytes32 intentId,
            uint256 deadline,
            bytes memory signature
        )
    {
        return abi.decode(
            data,
            (
                address,
                BridgeDepositStrategy.DepositParams,
                bytes32,
                uint256,
                bytes
            )
        );
    }

    function _executeStrategyDepositGuarded(
        DepositGuardContext memory ctx,
        bytes memory callData
    ) internal {
        (bool hasIntentGetter, bool intentWasUsed) =
            _tryUsedIntentId(ctx.sickleOwner, ctx.intentId);
        (bool hasSickleGetter, address sickleBefore) = hasIntentGetter
            ? _trySickleAddress(ctx.sickleOwner)
            : (false, address(0));
        uint256 ownerBalBefore = hasIntentGetter
            ? _accountTokenBalance(ctx.token, ctx.sickleOwner)
            : 0;

        (bool ok, bool exhausted, bytes memory retData) = BridgeOogGuardLib.callWithGasAccounting(
            address(strategy), callData, STRATEGY_POST_CHECK_RESERVE
        );
        if (!ok) {
            assembly {
                revert(add(retData, 32), mload(retData))
            }
        }
        if (exhausted && ctx.credited > 0 && hasIntentGetter && !intentWasUsed)
        {
            (, bool intentNowUsed) =
                _tryUsedIntentId(ctx.sickleOwner, ctx.intentId);
            if (intentNowUsed) {
                bool sickleNotDeployed;
                if (hasSickleGetter && sickleBefore == address(0)) {
                    (bool okAfter, address sickleAfter) =
                        _trySickleAddress(ctx.sickleOwner);
                    sickleNotDeployed = okAfter && sickleAfter == address(0);
                }
                uint256 ownerBalAfter =
                    _accountTokenBalance(ctx.token, ctx.sickleOwner);
                uint256 ownerDelta = ownerBalAfter > ownerBalBefore
                    ? ownerBalAfter - ownerBalBefore
                    : 0;
                bool ownerRefunded = !ctx.hasTokenSweep && ownerDelta > 0;
                if (sickleNotDeployed || ownerRefunded) {
                    revert BridgeOogGuardLib.ComposeOutOfGas();
                }
            }
        }
    }

    function _containsAddress(
        address[] memory list,
        address target
    ) internal pure returns (bool) {
        for (uint256 i; i < list.length; i++) {
            if (list[i] == target) return true;
        }
        return false;
    }

    function _strandNonPending(
        address token,
        uint256 nonPending,
        uint256 delivered,
        StrandReason reason
    ) internal {
        if (delivered > 0) {
            nonPendingStrandedBalance[token] = nonPending + delivered;
        }
        emit OmnibridgeDeliveryStranded(token, delivered, reason);
    }

    /// @dev Minimal-gas path for retryable failures: writes only two storage
    /// slots (`pendingDeliveryHash` and `pendingBalance`) plus one warm
    /// `amb.messageId()` `staticcall`, calldata hash, and events. Falls back
    /// to `nonPendingStrandedBalance` if `messageId()` cannot be read, is
    /// zero, or collides with an existing pending entry.
    function _strandPending(
        address token,
        uint256 nonPending,
        uint256 pending,
        uint256 delivered,
        bytes calldata data,
        StrandReason reason
    ) internal {
        (bool idRead, uint256 idWord) =
            _ambWord(IOmnibridgeAmb.messageId.selector);
        bytes32 messageId = bytes32(idWord);
        if (
            !idRead || messageId == bytes32(0)
                || pendingDeliveryHash[messageId] != bytes32(0)
        ) {
            _strandNonPending(token, nonPending, delivered, reason);
            return;
        }

        bytes32 dataHash = _keccakCalldata(data);
        pendingDeliveryHash[messageId] =
            pendingDeliveryCommitment(token, delivered, dataHash);
        pendingBalance[token] = pending + delivered;
        emit OmnibridgeDeliveryStranded(token, delivered, reason);
        emit OmnibridgeDeliveryPending(messageId, token, delivered, dataHash);
    }

    /// @dev Read through `staticcall` rather than a typed call so a
    /// misbehaving AMB cannot revert this frame; the whole point of the
    /// design is that nothing after the mediator check throws.
    function _checkOrigin()
        internal
        view
        returns (bool ok, StrandReason reason)
    {
        (bool senderRead, uint256 senderWord) =
            _ambWord(IOmnibridgeAmb.messageSender.selector);
        if (!senderRead || senderWord != uint256(uint160(remoteMediator))) {
            return (false, StrandReason.UnexpectedMessageSender);
        }
        (bool chainRead, uint256 chainWord) =
            _ambWord(IOmnibridgeAmb.messageSourceChainId.selector);
        if (!chainRead || chainWord != sourceChainId) {
            return (false, StrandReason.UnexpectedSourceChainId);
        }
        return (true, StrandReason.DepositFailed);
    }

    function _ambWord(
        bytes4 selector
    ) internal view returns (bool ok, uint256 word) {
        (bool success, bytes memory ret) =
            address(amb).staticcall(abi.encodeWithSelector(selector));
        if (!success || ret.length < 32) return (false, 0);
        return (true, abi.decode(ret, (uint256)));
    }

    function _tryUsedIntentId(
        address owner,
        bytes32 intentId
    ) internal view returns (bool ok, bool used) {
        bytes memory ret;
        (ok, ret) = address(strategy)
            .staticcall(
                abi.encodeWithSelector(
                    strategy.usedIntentIds.selector, owner, intentId
                )
            );
        if (!ok || ret.length != 32) return (false, false);
        return (true, abi.decode(ret, (bool)));
    }

    function _hasExistingSickle(
        address owner
    ) internal view returns (bool) {
        (bool ok, address sickle) = _trySickleAddress(owner);
        return ok && sickle != address(0);
    }

    function _trySickleAddress(
        address owner
    ) internal view returns (bool ok, address sickle) {
        (bool fOk, bytes memory fRet) = address(strategy)
            .staticcall(abi.encodeWithSelector(strategy.factory.selector));
        if (!fOk || fRet.length < 32) return (false, address(0));
        address factoryAddr = abi.decode(fRet, (address));
        if (factoryAddr == address(0)) return (false, address(0));
        bytes memory sRet;
        (ok, sRet) = factoryAddr.staticcall(
            abi.encodeWithSignature("sickles(address)", owner)
        );
        if (!ok || sRet.length < 32) return (false, address(0));
        return (true, abi.decode(sRet, (address)));
    }

    function _accountTokenBalance(
        address token,
        address account
    ) internal view returns (uint256) {
        (, uint256 balance) = _tryAccountTokenBalance(token, account);
        return balance;
    }

    function _tryAccountTokenBalance(
        address token,
        address account
    ) internal view returns (bool ok, uint256 balance) {
        (bool success, bytes memory data) =
            token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        if (!success || data.length < 32) return (false, 0);
        return (true, abi.decode(data, (uint256)));
    }

    /// @dev Hash calldata directly from the free memory scratch region
    /// without bumping the free memory pointer or allocating a copy.
    function _keccakCalldata(
        bytes calldata data
    ) internal pure returns (bytes32 hash) {
        assembly {
            let ptr := mload(0x40)
            calldatacopy(ptr, data.offset, data.length)
            hash := keccak256(ptr, data.length)
        }
    }
}
