// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { IERC721 } from "@openzeppelin/contracts/token/ERC721/IERC721.sol";

import {
    StrategyModule,
    SickleFactory,
    Sickle,
    ConnectorRegistry
} from "contracts/modules/StrategyModule.sol";
import { Farm, HarvestParams } from "contracts/structs/FarmStrategyStructs.sol";
import {
    PositionKey,
    PositionSettings,
    RewardBehavior,
    RewardConfig
} from "contracts/structs/PositionSettingsStructs.sol";
import { NftKey, NftSettings } from "contracts/structs/NftSettingsStructs.sol";
import { SwapParams } from "contracts/structs/SwapStructs.sol";
import {
    VotingEscrowOptions,
    VotingEscrowLockSettings,
    VotingEscrowLockOptions,
    VotingEscrowCompoundParams,
    VotingEscrowIncreaseParams
} from "contracts/structs/VotingEscrowStructs.sol";
import {
    IVotingEscrowConnector
} from "contracts/interfaces/IVotingEscrowConnector.sol";
import {
    IVotingEscrowAutomation
} from "contracts/interfaces/IVotingEscrowAutomation.sol";
import {
    IMessageFeeAccount
} from "contracts/interfaces/IMessageFeeAccount.sol";
import {
    INonfungiblePositionManager
} from "contracts/interfaces/external/uniswap/INonfungiblePositionManager.sol";
import {
    INftTransferLib
} from "contracts/interfaces/libraries/INftTransferLib.sol";
import {
    IPositionSettingsLib
} from "contracts/interfaces/libraries/IPositionSettingsLib.sol";
import {
    INftSettingsLib
} from "contracts/interfaces/libraries/INftSettingsLib.sol";
import { ITransferLib } from "contracts/interfaces/libraries/ITransferLib.sol";
import {
    IExactTransferLib
} from "contracts/interfaces/libraries/IExactTransferLib.sol";
import { ISwapLib } from "contracts/interfaces/libraries/ISwapLib.sol";
import { IFeesLib } from "contracts/interfaces/libraries/IFeesLib.sol";
import {
    IPositionSettingsRegistry
} from "contracts/interfaces/IPositionSettingsRegistry.sol";
import {
    INftSettingsRegistry
} from "contracts/interfaces/INftSettingsRegistry.sol";

/// @notice Fee descriptors, the same as FarmStrategy's, charged under this
/// strategy's own fee entries.
library VotingEscrowStrategyFees {
    bytes4 constant Deposit = bytes4(keccak256("FarmDepositFee"));
    bytes4 constant Harvest = bytes4(keccak256("FarmHarvestFee"));
    bytes4 constant Compound = bytes4(keccak256("FarmCompoundFee"));
    bytes4 constant HarvestFor = bytes4(keccak256("FarmHarvestForFee"));
    bytes4 constant CompoundFor = bytes4(keccak256("FarmCompoundForFee"));
}

/// @title VotingEscrowStrategy
/// @notice Holds voting-escrow NFTs (locks, such as sAERO) on their owner's
/// Sickle, and runs everything done with them: votes, claims on the escrow's
/// own chain and on others, compounding into a lock and topping a lock up.
/// The farm is the escrow, with its connector registered against the escrow
/// address.
/// @dev Each lock carries its owner's own settings, as every NFT position
/// does: a record in the NftSettingsRegistry under
/// `NftKey(sickle, escrow, tokenId)` holding the reward choice (off, harvest
/// into a token, or compound) and, in its extraData, the lock that receives
/// its compounded rewards, whether the keeper votes it and its message-fee
/// limit. A lock without a record of its own (one deposited before per-lock
/// settings) follows its account's farm settings in the
/// PositionSettingsRegistry: their reward choice, compounding into itself,
/// votes on, and the account's message-fee limit. Every keeper action checks
/// each lock it names against those settings. The account's VE_VOTE,
/// FARM_HARVEST and FARM_COMPOUND consent is required on top, as for every
/// automation category. The owner can do everything by hand.
/// Message fees come from the Sickle's MessageFeeAccount balance, within each
/// lock's limit and at most once per interval for each lock and action. The
/// strategy holds no state and no funds.
contract VotingEscrowStrategy is StrategyModule, IVotingEscrowAutomation {
    struct Libraries {
        INftTransferLib nftTransferLib;
        IPositionSettingsLib positionSettingsLib;
        INftSettingsLib nftSettingsLib;
        ITransferLib transferLib;
        IExactTransferLib exactTransferLib;
        ISwapLib swapLib;
        IFeesLib feesLib;
    }

    struct Registries {
        IPositionSettingsRegistry positionSettingsRegistry;
        INftSettingsRegistry nftSettingsRegistry;
    }

    /// @dev The account's settings as a default for locks without their own,
    /// read at most once per call.
    struct AccountDefault {
        bool loaded;
        VotingEscrowLockSettings settings;
    }

    /// @dev What the Sickle held before a call, which the call leaves alone:
    /// each swap's input, fee token and sweep token in the order given, and
    /// its native ETH.
    struct Prior {
        uint256[] swaps;
        uint256[] fees;
        uint256[] sweeps;
        uint256 native;
    }

    event SickleDepositedVotingEscrow(
        Sickle indexed sickle, address indexed votingEscrow, uint256[] tokenIds
    );
    event SickleWithdrewVotingEscrow(
        Sickle indexed sickle, address indexed votingEscrow, uint256[] tokenIds
    );
    event SickleVoted(Sickle indexed sickle, address indexed votingEscrow);
    event SickleClaimedRemote(
        Sickle indexed sickle, address indexed votingEscrow
    );
    event SickleHarvestedVotingEscrow(
        Sickle indexed sickle, address indexed votingEscrow, uint256[] tokenIds
    );
    event SickleCompoundedVotingEscrow(
        Sickle indexed sickle,
        address indexed votingEscrow,
        uint256 indexed target,
        uint256[] tokenIds
    );
    event SickleIncreasedVotingEscrowStake(
        Sickle indexed sickle,
        address indexed votingEscrow,
        uint256 indexed tokenId,
        uint256 amount
    );

    error NoLocks();
    error InvalidFarm();
    error InvalidSettingsLength();
    error InvalidLockSettings(uint256 tokenId);
    error LockNotHeld(uint256 tokenId);
    error TargetNotHeld(uint256 target);
    error TargetCannotStake(uint256 target);
    error AutoRewardsNotSet(uint256 tokenId);
    error AutoHarvestNotSet(uint256 tokenId);
    error AutoCompoundNotSet(uint256 tokenId);
    error VoteAutomationNotSet(uint256 tokenId);
    error HarvestTokenMismatch(
        uint256 tokenId, address expected, address actual
    );
    error TargetMismatch(uint256 tokenId, uint256 expected, uint256 actual);
    error SwapNotAllowed(address tokenOut);
    error MessageFeeAboveLimit(uint256 tokenId, uint256 fee, uint256 limit);
    error MessageFeeMismatch(uint256 total, uint256 messageFee);
    error NotFeeAccount();
    error PriorBalanceSpent(address token);

    /// @dev TransferLib's native ETH sentinel; the other is address(0).
    address private constant NATIVE =
        0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE;
    bytes32 private constant VOTE_ACTION =
        bytes32(IVotingEscrowAutomation.voteFor.selector);
    bytes32 private constant CLAIM_ACTION =
        bytes32(IVotingEscrowAutomation.claimRemoteFor.selector);

    INftTransferLib public immutable nftTransferLib;
    IPositionSettingsLib public immutable positionSettingsLib;
    INftSettingsLib public immutable nftSettingsLib;
    ITransferLib public immutable transferLib;
    IExactTransferLib public immutable exactTransferLib;
    ISwapLib public immutable swapLib;
    IFeesLib public immutable feesLib;

    /// @notice Holds each account's farm settings: its options and, for locks
    /// without settings of their own, their default.
    IPositionSettingsRegistry public immutable positionSettingsRegistry;

    /// @notice Holds each lock's own settings.
    INftSettingsRegistry public immutable nftSettingsRegistry;

    IMessageFeeAccount public immutable feeAccount;

    /// @notice Least time between paid keeper votes of one lock. Set to the
    /// escrow's vote cooldown: a remote chain, not the root, enforces that
    /// cooldown, so a sooner vote would still send and pay for messages.
    uint256 public immutable remoteVoteInterval;

    /// @notice Least time between paid keeper claims of one lock.
    uint256 public immutable remoteClaimInterval;

    constructor(
        SickleFactory factory,
        ConnectorRegistry connectorRegistry,
        Libraries memory libraries,
        Registries memory registries,
        IMessageFeeAccount feeAccount_,
        uint256 remoteVoteInterval_,
        uint256 remoteClaimInterval_
    ) StrategyModule(factory, connectorRegistry) {
        nftTransferLib = libraries.nftTransferLib;
        positionSettingsLib = libraries.positionSettingsLib;
        nftSettingsLib = libraries.nftSettingsLib;
        transferLib = libraries.transferLib;
        exactTransferLib = libraries.exactTransferLib;
        swapLib = libraries.swapLib;
        feesLib = libraries.feesLib;
        positionSettingsRegistry = registries.positionSettingsRegistry;
        nftSettingsRegistry = registries.nftSettingsRegistry;
        feeAccount = feeAccount_;
        remoteVoteInterval = remoteVoteInterval_;
        remoteClaimInterval = remoteClaimInterval_;
    }

    /// @dev A keeper action's message fee, paid out by the fee account and
    /// forwarded to the Sickle in the same call.
    receive() external payable {
        if (msg.sender != address(feeAccount)) revert NotFeeAccount();
    }

    /* Owner: custody and settings */

    /**
     * @notice Moves escrow NFTs into the caller's Sickle and sets each one's
     * settings and the account's options. Stake amount, end, permanence and
     * votes are kept.
     * @param farm The escrow, with a registered connector, and pool index.
     * @param tokenIds NFTs to move; the caller must have approved its Sickle.
     * @param settings One entry per NFT, or a single entry for all of them.
     * @param options The account's options (fee reserve, remote recipients).
     * @param approved The address approved to manage automation (used when
     * deploying a new Sickle only).
     * @param referralCode The referral code for tracking purposes (used when
     * deploying a new Sickle only).
     * @dev `msg.value` funds the Sickle's fee account balance.
     */
    function deposit(
        Farm calldata farm,
        uint256[] calldata tokenIds,
        VotingEscrowLockSettings[] calldata settings,
        VotingEscrowOptions calldata options,
        address approved,
        bytes32 referralCode
    ) external payable {
        Sickle sickle = getOrDeploySickle(msg.sender, approved, referralCode);

        _transferIn(sickle, farm, tokenIds);
        _fund(sickle);
        _setOptions(sickle, farm, options);
        _setLockSettings(sickle, farm, tokenIds, settings);
    }

    /**
     * @notice Moves more escrow NFTs into the caller's existing Sickle with
     * their settings. `msg.value` funds the Sickle's fee account balance.
     * @param settings One entry per NFT, or a single entry for all of them.
     */
    function increase(
        Farm calldata farm,
        uint256[] calldata tokenIds,
        VotingEscrowLockSettings[] calldata settings
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        _transferIn(sickle, farm, tokenIds);
        _fund(sickle);
        _setLockSettings(sickle, farm, tokenIds, settings);
    }

    /**
     * @notice Returns escrow NFTs from the caller's Sickle to the caller.
     * Votes and unclaimed rewards stay with each NFT.
     * @dev Calls neither the connector, the escrow's voter nor a settings
     * registry.
     */
    function withdraw(
        Farm calldata farm,
        uint256[] calldata tokenIds
    ) external {
        Sickle sickle = getSickle(msg.sender);

        uint256 length = tokenIds.length;
        address[] memory targets = new address[](length);
        bytes[] memory data = new bytes[](length);
        for (uint256 i; i < length;) {
            targets[i] = address(nftTransferLib);
            data[i] = abi.encodeCall(
                INftTransferLib.transferErc721ToUser,
                (IERC721(farm.stakingContract), tokenIds[i])
            );
            unchecked {
                i++;
            }
        }
        sickle.multicall(targets, data);

        emit SickleWithdrewVotingEscrow(sickle, farm.stakingContract, tokenIds);
    }

    /**
     * @notice Sets the settings of locks the caller's Sickle holds.
     * @param settings One entry per lock, or a single entry for all of them.
     */
    function setLockSettings(
        Farm calldata farm,
        uint256[] calldata tokenIds,
        VotingEscrowLockSettings[] calldata settings
    ) external {
        _setLockSettings(getSickle(msg.sender), farm, tokenIds, settings);
    }

    /// @notice Sets the caller's account options for `farm`, keeping the
    /// default that locks without settings of their own follow.
    function setOptions(
        Farm calldata farm,
        VotingEscrowOptions calldata options
    ) external {
        _setOptions(getSickle(msg.sender), farm, options);
    }

    /* Owner: votes and rewards */

    /**
     * @notice Sets the gauge votes of locks in the caller's Sickle.
     * @param extraData Protocol-specific votes, decoded by the connector.
     * @dev `msg.value` pays message fees to other chains.
     */
    function vote(
        Farm calldata farm,
        bytes calldata extraData
    ) external payable {
        _vote(getSickle(msg.sender), farm, extraData, msg.value);
    }

    /**
     * @notice Claims rewards of locks in the caller's Sickle on other chains,
     * paid there to the owner's recipients.
     * @dev `msg.value` pays the message fees.
     */
    function claimRemote(
        Farm calldata farm,
        bytes calldata extraData
    ) external payable {
        _claimRemote(getSickle(msg.sender), farm, extraData, msg.value);
    }

    /**
     * @notice Claims the rewards of any locks in the caller's Sickle, swaps
     * them as the caller chooses and pays them to the caller.
     * @param params Swaps, the connector's claim list (`extraData`) and the
     * tokens the harvest fee is charged on (`tokensOut`).
     */
    function harvest(
        Farm calldata farm,
        HarvestParams calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        IVotingEscrowConnector connector = _connector(farm);
        _harvest(
            sickle,
            farm,
            connector,
            connector.claimedLocks(farm, params.extraData),
            params,
            sweepTokens,
            VotingEscrowStrategyFees.Harvest
        );
    }

    /// @notice Claims the rewards of any locks in the caller's Sickle and adds
    /// them to any lock it holds that can take more stake.
    function compound(
        Farm calldata farm,
        VotingEscrowCompoundParams calldata params,
        address[] calldata sweepTokens
    ) external {
        Sickle sickle = getSickle(msg.sender);
        IVotingEscrowConnector connector = _connector(farm);
        _compound(
            sickle,
            farm,
            connector,
            connector.claimedLocks(farm, params.claimExtraData),
            params,
            sweepTokens,
            VotingEscrowStrategyFees.Compound
        );
    }

    /// @notice Tops lock `params.tokenId` up from the caller's wallet with
    /// `params.tokensIn` (native ETH included, sent as value), swaps them into
    /// the escrow token and stakes everything the call added, as
    /// FarmStrategy's `increase` does for a farm. A top-up that swaps pays the
    /// deposit fee on every input; one in the escrow token alone is free. The
    /// caller approves its Sickle for each token first.
    /// @dev What the Sickle held before the call stays there. A swap spends
    /// only what the call brought in or an earlier swap produced: an amount
    /// of zero means all of it, and more is refused (`PriorBalanceSpent`).
    /// Only the escrow token the call added is staked, and each sweep token
    /// returns only what the call added to it. A native sweep returns the
    /// call's ETH and WETH; raw ETH left on a Sickle that already held ETH
    /// or WETH cannot be told apart and is refused (`PriorBalanceSpent`).
    function increaseStake(
        Farm calldata farm,
        VotingEscrowIncreaseParams calldata params,
        address[] calldata sweepTokens
    ) external payable {
        Sickle sickle = getSickle(msg.sender);
        IVotingEscrowConnector connector = _connector(farm);
        address token = connector.stakeToken(farm);
        Prior memory prior =
            _prior(sickle, params.swaps, new address[](0), sweepTokens);
        uint256 retained = _balanceOf(sickle, token);

        _sickleCall(
            sickle,
            address(transferLib),
            abi.encodeCall(
                ITransferLib.transferTokensFromUser,
                (
                    params.tokensIn,
                    params.amountsIn,
                    address(this),
                    params.swaps.length != 0
                        ? VotingEscrowStrategyFees.Deposit
                        : bytes4(0)
                )
            ),
            msg.value
        );
        _swapAdded(sickle, params.swaps, prior);
        uint256 added = _balanceOf(sickle, token) - retained;
        _stake(sickle, farm, connector, params.tokenId, retained);
        _sweepAdded(sickle, sweepTokens, prior);

        emit SickleIncreasedVotingEscrowStake(
            sickle, farm.stakingContract, params.tokenId, added
        );
    }

    /* Keeper */

    /// @inheritdoc IVotingEscrowAutomation
    function voteFor(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 messageFee
    ) external override onlyApproved(sickle) {
        (uint256[] memory tokenIds, uint256[] memory fees) =
            _connector(farm).votedLocks(farm, extraData);
        uint256 total = _authorize(sickle, farm, tokenIds, fees, VOTE_ACTION);
        if (total != messageFee) revert MessageFeeMismatch(total, messageFee);
        _vote(sickle, farm, extraData, total);
    }

    /// @inheritdoc IVotingEscrowAutomation
    function claimRemoteFor(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 messageFee
    ) external override onlyApproved(sickle) {
        (uint256[] memory tokenIds, uint256[] memory fees) =
            _connector(farm).remoteClaimedLocks(farm, extraData);
        uint256 total = _authorize(sickle, farm, tokenIds, fees, CLAIM_ACTION);
        if (total != messageFee) revert MessageFeeMismatch(total, messageFee);
        _claimRemote(sickle, farm, extraData, total);
    }

    /// @inheritdoc IVotingEscrowAutomation
    function harvestFor(
        Sickle sickle,
        Farm calldata farm,
        HarvestParams calldata params,
        address[] calldata sweepTokens
    ) external override onlyApproved(sickle) {
        IVotingEscrowConnector connector = _connector(farm);
        uint256[] memory tokenIds =
            connector.claimedLocks(farm, params.extraData);
        address tokenOut = _requireHarvest(sickle, farm, tokenIds);
        _requireSwapsInto(params.swaps, tokenOut);
        _harvest(
            sickle,
            farm,
            connector,
            tokenIds,
            params,
            sweepTokens,
            VotingEscrowStrategyFees.HarvestFor
        );
    }

    /// @inheritdoc IVotingEscrowAutomation
    function compoundFor(
        Sickle sickle,
        Farm calldata farm,
        VotingEscrowCompoundParams calldata params,
        address[] calldata sweepTokens
    ) external override onlyApproved(sickle) {
        IVotingEscrowConnector connector = _connector(farm);
        uint256[] memory tokenIds =
            connector.claimedLocks(farm, params.claimExtraData);
        _requireCompound(sickle, farm, tokenIds, params.target);
        _requireSwapsInto(params.swaps, connector.stakeToken(farm));
        _compound(
            sickle,
            farm,
            connector,
            tokenIds,
            params,
            sweepTokens,
            VotingEscrowStrategyFees.CompoundFor
        );
    }

    /* Views */

    /// @notice The settings the strategy enforces for lock `tokenId` of
    /// `sickle`: its own, or its account's default when it has none.
    /// @return settings With `compoundTarget` resolved (never zero when the
    /// lock compounds).
    /// @return own Whether the lock has settings of its own.
    function lockSettings(
        Sickle sickle,
        Farm calldata farm,
        uint256 tokenId
    )
        external
        view
        returns (VotingEscrowLockSettings memory settings, bool own)
    {
        AccountDefault memory account;
        (settings, own) = _lockSettings(sickle, farm, tokenId, account);
        if (
            settings.rewardConfig.rewardBehavior == RewardBehavior.Compound
                && settings.compoundTarget == 0
        ) {
            settings.compoundTarget = tokenId;
        }
    }

    /* Private: custody and settings */

    function _transferIn(
        Sickle sickle,
        Farm calldata farm,
        uint256[] calldata tokenIds
    ) private {
        // Only escrows with a registered connector can be voted or claimed.
        connectorRegistry.connectorOf(farm.stakingContract);

        uint256 length = tokenIds.length;
        address[] memory targets = new address[](length);
        bytes[] memory data = new bytes[](length);
        for (uint256 i; i < length;) {
            targets[i] = address(nftTransferLib);
            data[i] = abi.encodeCall(
                INftTransferLib.transferErc721FromUser,
                (IERC721(farm.stakingContract), tokenIds[i])
            );
            unchecked {
                i++;
            }
        }
        sickle.multicall(targets, data);

        emit SickleDepositedVotingEscrow(sickle, farm.stakingContract, tokenIds);
    }

    /// @dev Writes the account's options, keeping the reward fields of its
    /// farm settings: they are the default of locks without their own.
    function _setOptions(
        Sickle sickle,
        Farm calldata farm,
        VotingEscrowOptions calldata options
    ) private {
        PositionSettings memory settings =
            positionSettingsRegistry.getPositionSettings(
                _accountKey(sickle, farm)
            );
        settings.extraData = abi.encode(options);

        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = address(positionSettingsLib);
        data[0] = abi.encodeCall(
            IPositionSettingsLib.setPositionSettings,
            (positionSettingsRegistry, farm, settings)
        );
        sickle.multicall(targets, data);
    }

    function _setLockSettings(
        Sickle sickle,
        Farm calldata farm,
        uint256[] calldata tokenIds,
        VotingEscrowLockSettings[] calldata settings
    ) private {
        uint256 length = tokenIds.length;
        if (length == 0) {
            if (settings.length != 0) revert InvalidSettingsLength();
            return;
        }
        if (settings.length != length && settings.length != 1) {
            revert InvalidSettingsLength();
        }

        IVotingEscrowConnector connector = _connector(farm);
        address[] memory targets = new address[](length);
        bytes[] memory data = new bytes[](length);
        for (uint256 i; i < length;) {
            uint256 tokenId = tokenIds[i];
            VotingEscrowLockSettings calldata s =
                settings.length == 1 ? settings[0] : settings[i];
            if (_ownerOf(farm, tokenId) != address(sickle)) {
                revert LockNotHeld(tokenId);
            }
            _checkLockSettings(sickle, farm, connector, tokenId, s);

            targets[i] = address(nftSettingsLib);
            data[i] = abi.encodeCall(
                INftSettingsLib.setNftSettings,
                (
                    nftSettingsRegistry,
                    INonfungiblePositionManager(farm.stakingContract),
                    tokenId,
                    _nftSettings(s)
                )
            );
            unchecked {
                i++;
            }
        }
        sickle.multicall(targets, data);
    }

    /// @dev A target only for a compounding lock; it must be held and able to
    /// take more stake now. The registry checks the token out.
    function _checkLockSettings(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        uint256 tokenId,
        VotingEscrowLockSettings calldata s
    ) private view {
        if (s.rewardConfig.rewardBehavior != RewardBehavior.Compound) {
            if (s.compoundTarget != 0) revert InvalidLockSettings(tokenId);
            return;
        }
        _requireTarget(
            sickle,
            farm,
            connector,
            s.compoundTarget == 0 ? tokenId : s.compoundTarget
        );
    }

    function _nftSettings(
        VotingEscrowLockSettings calldata s
    ) private pure returns (NftSettings memory settings) {
        settings.automateRewards =
            s.rewardConfig.rewardBehavior != RewardBehavior.None;
        settings.rewardConfig = s.rewardConfig;
        settings.extraData = abi.encode(
            VotingEscrowLockOptions({
                compoundTarget: s.compoundTarget,
                automateVotes: s.automateVotes,
                maxMessageFee: s.maxMessageFee
            })
        );
    }

    /// @dev A lock's own settings, or its account's default when it has none.
    /// `compoundTarget` is left unresolved (zero is the lock itself).
    function _lockSettings(
        Sickle sickle,
        Farm calldata farm,
        uint256 tokenId,
        AccountDefault memory account
    )
        private
        view
        returns (VotingEscrowLockSettings memory settings, bool own)
    {
        NftSettings memory
            record = nftSettingsRegistry.getNftSettings(
            NftKey({
                sickle: sickle,
                nftManager: INonfungiblePositionManager(farm.stakingContract),
                tokenId: tokenId
            })
        );
        if (record.extraData.length != 0) {
            VotingEscrowLockOptions memory options =
                abi.decode(record.extraData, (VotingEscrowLockOptions));
            if (record.automateRewards) {
                settings.rewardConfig = record.rewardConfig;
            }
            settings.compoundTarget = options.compoundTarget;
            settings.automateVotes = options.automateVotes;
            settings.maxMessageFee = options.maxMessageFee;
            return (settings, true);
        }

        if (!account.loaded) {
            PositionSettings memory farmSettings =
                positionSettingsRegistry.getPositionSettings(
                    _accountKey(sickle, farm)
                );
            if (farmSettings.automateRewards) {
                account.settings.rewardConfig = farmSettings.rewardConfig;
            }
            account.settings.automateVotes = true;
            if (farmSettings.extraData.length != 0) {
                account.settings.maxMessageFee =
                abi.decode(farmSettings.extraData, (VotingEscrowOptions))
                .maxMessageFee;
            }
            account.loaded = true;
        }
        return (account.settings, false);
    }

    /* Private: keeper checks */

    /// @dev Every claimed lock harvests into the same token, which is
    /// returned.
    function _requireHarvest(
        Sickle sickle,
        Farm calldata farm,
        uint256[] memory tokenIds
    ) private view returns (address tokenOut) {
        uint256 length = tokenIds.length;
        if (length == 0) revert NoLocks();
        AccountDefault memory account;
        for (uint256 i; i < length;) {
            (VotingEscrowLockSettings memory s,) =
                _lockSettings(sickle, farm, tokenIds[i], account);
            if (s.rewardConfig.rewardBehavior != RewardBehavior.Harvest) {
                revert AutoHarvestNotSet(tokenIds[i]);
            }
            if (i == 0) {
                tokenOut = s.rewardConfig.harvestTokenOut;
            } else if (s.rewardConfig.harvestTokenOut != tokenOut) {
                revert HarvestTokenMismatch(
                    tokenIds[i], tokenOut, s.rewardConfig.harvestTokenOut
                );
            }
            unchecked {
                i++;
            }
        }
    }

    /// @dev Every claimed lock compounds into `target`.
    function _requireCompound(
        Sickle sickle,
        Farm calldata farm,
        uint256[] memory tokenIds,
        uint256 target
    ) private view {
        uint256 length = tokenIds.length;
        if (length == 0) revert NoLocks();
        AccountDefault memory account;
        for (uint256 i; i < length;) {
            uint256 tokenId = tokenIds[i];
            (VotingEscrowLockSettings memory s,) =
                _lockSettings(sickle, farm, tokenId, account);
            if (s.rewardConfig.rewardBehavior != RewardBehavior.Compound) {
                revert AutoCompoundNotSet(tokenId);
            }
            uint256 expected =
                s.compoundTarget == 0 ? tokenId : s.compoundTarget;
            if (expected != target) {
                revert TargetMismatch(tokenId, expected, target);
            }
            unchecked {
                i++;
            }
        }
    }

    /// @dev Swaps may only produce `tokenOut`; none when it is unset.
    function _requireSwapsInto(
        SwapParams[] calldata swaps,
        address tokenOut
    ) private pure {
        for (uint256 i; i < swaps.length;) {
            if (tokenOut == address(0) || swaps[i].tokenOut != tokenOut) {
                revert SwapNotAllowed(swaps[i].tokenOut);
            }
            unchecked {
                i++;
            }
        }
    }

    /// @dev Checks each lock's vote or reward automation and takes its
    /// message fees from the Sickle's fee balance. A lock with settings of its
    /// own is held to its own limit, at most once per interval for that lock
    /// and action. Locks without keep today's account-wide rule: their fees
    /// together within the account's limit, at most once per interval for the
    /// account and action.
    /// @return total The fees taken, now held by this contract.
    function _authorize(
        Sickle sickle,
        Farm calldata farm,
        uint256[] memory tokenIds,
        uint256[] memory fees,
        bytes32 action
    ) private returns (uint256 total) {
        uint256 length = tokenIds.length;
        if (length == 0) revert NoLocks();
        AccountDefault memory account;
        uint256 inherited;
        for (uint256 i; i < length;) {
            if (_spendOwn(sickle, farm, tokenIds[i], fees[i], action, account))
            {
                total += fees[i];
            } else {
                inherited += fees[i];
            }
            unchecked {
                i++;
            }
        }
        if (inherited != 0) {
            uint256 limit = account.settings.maxMessageFee;
            if (inherited > limit) {
                revert MessageFeeAboveLimit(0, inherited, limit);
            }
            feeAccount.spend(sickle, inherited, action, _interval(action));
            total += inherited;
        }
    }

    /// @dev Checks lock `tokenId` and, when it has settings of its own, takes
    /// its fee under its own limit and interval.
    /// @return own Whether the lock has settings of its own.
    function _spendOwn(
        Sickle sickle,
        Farm calldata farm,
        uint256 tokenId,
        uint256 fee,
        bytes32 action,
        AccountDefault memory account
    ) private returns (bool own) {
        uint256 limit;
        (limit, own) = _actionLimit(sickle, farm, tokenId, action, account);
        if (!own || fee == 0) return own;
        if (fee > limit) revert MessageFeeAboveLimit(tokenId, fee, limit);
        feeAccount.spend(
            sickle,
            fee,
            keccak256(abi.encode(action, farm.stakingContract, tokenId)),
            _interval(action)
        );
    }

    function _interval(
        bytes32 action
    ) private view returns (uint256) {
        return action == VOTE_ACTION ? remoteVoteInterval : remoteClaimInterval;
    }

    /// @dev Requires lock `tokenId` to allow `action`.
    /// @return limit Its message-fee limit.
    /// @return own Whether the lock has settings of its own.
    function _actionLimit(
        Sickle sickle,
        Farm calldata farm,
        uint256 tokenId,
        bytes32 action,
        AccountDefault memory account
    ) private view returns (uint256 limit, bool own) {
        VotingEscrowLockSettings memory s;
        (s, own) = _lockSettings(sickle, farm, tokenId, account);
        if (action == VOTE_ACTION) {
            if (!s.automateVotes) revert VoteAutomationNotSet(tokenId);
        } else if (s.rewardConfig.rewardBehavior == RewardBehavior.None) {
            revert AutoRewardsNotSet(tokenId);
        }
        return (s.maxMessageFee, own);
    }

    function _requireTarget(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        uint256 target
    ) private view {
        if (_ownerOf(farm, target) != address(sickle)) {
            revert TargetNotHeld(target);
        }
        if (!connector.canStake(farm, target)) {
            revert TargetCannotStake(target);
        }
    }

    /* Private: execution */

    /// @dev Claim, swaps, fees on `tokensOut`, sweep. Only what the claim and
    /// the swaps added is swapped, charged and swept.
    function _harvest(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        uint256[] memory tokenIds,
        HarvestParams calldata params,
        address[] calldata sweepTokens,
        bytes4 fee
    ) private {
        Prior memory prior =
            _prior(sickle, params.swaps, params.tokensOut, sweepTokens);
        _claim(sickle, farm, connector, params.extraData, sweepTokens);
        _swapAdded(sickle, params.swaps, prior);
        _chargeAdded(sickle, params.tokensOut, prior, fee);
        _sweepAdded(sickle, sweepTokens, prior);

        emit SickleHarvestedVotingEscrow(sickle, farm.stakingContract, tokenIds);
    }

    /// @dev Claim, fees on `rewardTokens`, swaps into the escrow token, stake
    /// into `params.target`, sweep. Only what the claim and the swaps added is
    /// charged, swapped, staked and swept.
    function _compound(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        uint256[] memory tokenIds,
        VotingEscrowCompoundParams calldata params,
        address[] calldata sweepTokens,
        bytes4 fee
    ) private {
        _requireTarget(sickle, farm, connector, params.target);
        Prior memory prior =
            _prior(sickle, params.swaps, params.rewardTokens, sweepTokens);
        uint256 retained = _balanceOf(sickle, connector.stakeToken(farm));
        _claim(sickle, farm, connector, params.claimExtraData, sweepTokens);
        _chargeAdded(sickle, params.rewardTokens, prior, fee);
        _swapAdded(sickle, params.swaps, prior);
        _stake(sickle, farm, connector, params.target, retained);
        _sweepAdded(sickle, sweepTokens, prior);

        emit SickleCompoundedVotingEscrow(
            sickle, farm.stakingContract, params.target, tokenIds
        );
    }

    /// @dev A claim must name the tokens it pays out: with none, the rewards
    /// would stay on the Sickle, where later calls leave them alone.
    function _claim(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        bytes calldata extraData,
        address[] calldata sweepTokens
    ) private {
        _sickleCall(
            sickle,
            address(connector),
            abi.encodeCall(
                IVotingEscrowConnector.claimRewards, (farm, extraData)
            ),
            0
        );
        if (sweepTokens.length == 0) revert ITransferLib.TokenOutRequired();
    }

    /// @dev Stakes the Sickle's escrow token above `retained`.
    function _stake(
        Sickle sickle,
        Farm calldata farm,
        IVotingEscrowConnector connector,
        uint256 tokenId,
        uint256 retained
    ) private {
        _sickleCall(
            sickle,
            address(connector),
            abi.encodeCall(
                IVotingEscrowConnector.stake, (farm, tokenId, retained)
            ),
            0
        );
    }

    function _vote(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 value
    ) private {
        _sickleCall(
            sickle,
            address(_connector(farm)),
            abi.encodeCall(IVotingEscrowConnector.vote, (farm, extraData)),
            value
        );
        emit SickleVoted(sickle, farm.stakingContract);
    }

    function _claimRemote(
        Sickle sickle,
        Farm calldata farm,
        bytes calldata extraData,
        uint256 value
    ) private {
        _sickleCall(
            sickle,
            address(_connector(farm)),
            abi.encodeCall(
                IVotingEscrowConnector.claimRemote, (farm, extraData)
            ),
            value
        );
        emit SickleClaimedRemote(sickle, farm.stakingContract);
    }

    /// @dev Reads what the Sickle holds of every token a call may touch.
    function _prior(
        Sickle sickle,
        SwapParams[] calldata swaps,
        address[] memory feeTokens,
        address[] memory sweepTokens
    ) private view returns (Prior memory prior) {
        prior.native = address(sickle).balance;
        prior.swaps = new uint256[](swaps.length);
        for (uint256 i; i < swaps.length; ++i) {
            prior.swaps[i] = _balanceOf(sickle, swaps[i].tokenIn);
        }
        prior.fees = _balancesOf(sickle, feeTokens);
        prior.sweeps = _balancesOf(sickle, sweepTokens);
    }

    /// @dev Runs the swaps in order. Each spends only what the call brought in
    /// or an earlier swap produced: an amount of zero means all of it, and
    /// more is refused.
    function _swapAdded(
        Sickle sickle,
        SwapParams[] calldata swaps,
        Prior memory prior
    ) private {
        for (uint256 i; i < swaps.length; ++i) {
            SwapParams memory swap = swaps[i];
            uint256 available =
                _added(_balanceOf(sickle, swap.tokenIn), prior.swaps[i]);
            if (swap.amountIn == 0) swap.amountIn = available;
            if (swap.amountIn == 0 || swap.amountIn > available) {
                revert PriorBalanceSpent(swap.tokenIn);
            }
            _sickleCall(
                sickle,
                address(swapLib),
                abi.encodeCall(ISwapLib.swap, (swap)),
                0
            );
        }
    }

    /// @dev Charges `fee` on what the call added to each token. For a native
    /// sentinel that is the added WETH, paid in WETH, and the added raw ETH.
    function _chargeAdded(
        Sickle sickle,
        address[] calldata tokens,
        Prior memory prior,
        bytes4 fee
    ) private {
        for (uint256 i; i < tokens.length; ++i) {
            address token = _sweepToken(tokens[i]);
            _charge(
                sickle,
                token,
                _added(_balanceOf(sickle, token), prior.fees[i]),
                fee
            );
            if (token != tokens[i]) {
                _charge(
                    sickle,
                    NATIVE,
                    _added(address(sickle).balance, prior.native),
                    fee
                );
            }
        }
    }

    /// @dev Skips an empty basis: FeesLib reads zero as the whole balance.
    function _charge(
        Sickle sickle,
        address token,
        uint256 basis,
        bytes4 fee
    ) private {
        if (basis == 0) return;
        _sickleCall(
            sickle,
            address(feesLib),
            abi.encodeCall(
                IFeesLib.chargeFee, (address(this), fee, token, basis)
            ),
            0
        );
    }

    function _added(
        uint256 balance,
        uint256 before
    ) private pure returns (uint256) {
        return balance > before ? balance - before : 0;
    }

    /// @dev Returns to the owner what the call added to each sweep token.
    function _sweepAdded(
        Sickle sickle,
        address[] calldata sweepTokens,
        Prior memory prior
    ) private {
        for (uint256 i; i < sweepTokens.length; ++i) {
            address sweep = _sweepToken(sweepTokens[i]);
            uint256 before = prior.sweeps[i];
            uint256 balance = _balanceOf(sickle, sweep);
            bool isNative = sweep != sweepTokens[i];
            if (isNative && address(sickle).balance > prior.native) {
                // Raw ETH the call left goes out with TransferLib's whole
                // native sweep, which is exact only on a Sickle that held no
                // ETH or WETH before.
                if (prior.native != 0 || before != 0) {
                    revert PriorBalanceSpent(sweepTokens[i]);
                }
                _sickleCall(
                    sickle,
                    address(transferLib),
                    abi.encodeCall(ITransferLib.transferTokenToUser, (NATIVE)),
                    0
                );
            } else if (balance > before) {
                _sickleCall(
                    sickle,
                    address(exactTransferLib),
                    isNative
                        ? abi.encodeCall(
                            IExactTransferLib.transferNativeToUser,
                            (balance - before)
                        )
                        : abi.encodeCall(
                            IExactTransferLib.transferERC20ToUser,
                            (sweep, balance - before)
                        ),
                    0
                );
            }
        }
    }

    /// @dev The Sickle's balance of `token`; address(0) is its native ETH,
    /// as in SwapLib.
    function _balanceOf(
        Sickle sickle,
        address token
    ) private view returns (uint256) {
        if (token == address(0)) return address(sickle).balance;
        return IERC20(token).balanceOf(address(sickle));
    }

    /// @dev The Sickle's balance of each token, WETH for a native sentinel.
    function _balancesOf(
        Sickle sickle,
        address[] memory tokens
    ) private view returns (uint256[] memory balances) {
        balances = new uint256[](tokens.length);
        for (uint256 i; i < tokens.length; ++i) {
            balances[i] = _balanceOf(sickle, _sweepToken(tokens[i]));
        }
    }

    /// @dev The token a sweep returns: WETH for either native sentinel, as
    /// TransferLib unwraps it.
    function _sweepToken(
        address token
    ) private view returns (address) {
        if (token == address(0) || token == NATIVE) {
            return address(exactTransferLib.weth());
        }
        return token;
    }

    function _sickleCall(
        Sickle sickle,
        address target,
        bytes memory call,
        uint256 value
    ) private {
        address[] memory targets = new address[](1);
        bytes[] memory data = new bytes[](1);
        targets[0] = target;
        data[0] = call;
        sickle.multicall{ value: value }(targets, data);
    }

    function _fund(
        Sickle sickle
    ) private {
        if (msg.value != 0) feeAccount.deposit{ value: msg.value }(sickle);
    }

    function _connector(
        Farm calldata farm
    ) private view returns (IVotingEscrowConnector) {
        return IVotingEscrowConnector(
            connectorRegistry.connectorOf(farm.stakingContract)
        );
    }

    function _ownerOf(
        Farm calldata farm,
        uint256 tokenId
    ) private view returns (address) {
        return IERC721(farm.stakingContract).ownerOf(tokenId);
    }

    /// @dev An escrow is one account position, `Farm(escrow, 0)`: account
    /// settings are read and written under pool index 0 only.
    function _accountKey(
        Sickle sickle,
        Farm calldata farm
    ) private pure returns (PositionKey memory) {
        if (farm.poolIndex != 0) revert InvalidFarm();
        return PositionKey({
            sickle: sickle,
            stakingContract: farm.stakingContract,
            poolIndex: farm.poolIndex
        });
    }
}
