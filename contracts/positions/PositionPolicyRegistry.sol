// SPDX-License-Identifier: MIT
pragma solidity ^0.8.17;

import { Sickle } from "contracts/Sickle.sol";
import { SickleFactory } from "contracts/SickleFactory.sol";
import { ISettingsModule } from "contracts/interfaces/ISettingsModule.sol";
import { IPositionModule } from "contracts/interfaces/IPositionModule.sol";
import { NftKey } from "contracts/structs/NftSettingsStructs.sol";
import { NftPosition } from "contracts/structs/NftFarmStrategyStructs.sol";
import { Farm } from "contracts/structs/FarmStrategyStructs.sol";
import {
    PositionLink,
    PositionRef
} from "contracts/structs/PositionModuleStructs.sol";
import { PositionKinds } from "contracts/positions/PositionKinds.sol";
import {
    PositionModuleRegistry
} from "contracts/positions/PositionModuleRegistry.sol";

/// @title PositionPolicyRegistry
/// @notice Kind-agnostic per-position automation policy: multi-compound
/// links and exit delays, keyed by (Sickle, namespace, key) where the
/// position's module supplies the namespace and key.
///
/// Links. A source names a destination by its target id, which the
/// destination's module derives. A destination names itself. Ranges whose
/// identity changes (Ekubo) relay their moves; a destination's move takes
/// every link that names it along: each record stores the Sickle's
/// destination-move count when written, and a read follows the first move of
/// its declared destination after that write. Each destination lineage is a
/// group whose current id is updated in place, and lineages that meet merge
/// by size, so reads stay a binary search plus a short walk.
///
/// Predecessors. An unwritten slot reads the previous policy
/// generation, or for generation 1 the frozen typed registries through the
/// kind's module, at epoch 0 so every redirect recorded here applies. Any
/// write, including a disable, marks the slot written and masks the
/// predecessor permanently; moves carry written records, tombstones
/// included.
///
/// Writers: the Sickle owner (setLink, unsetLink, setExitDelay); the
/// recognized Sickle itself or the module registry's relay for that Sickle
/// (moved, closed, retarget); NftSettingsRegistry (onRebalance). Called
/// normally, never delegatecalled.
contract PositionPolicyRegistry is ISettingsModule {
    struct Record {
        bool linkWritten;
        bool enabled;
        bool delayWritten;
        uint8 delayMin;
        uint64 epoch;
        bytes32 targetId;
        bytes32 binding;
    }

    /// @dev One departure of a destination: the Sickle's move count after
    /// it, and the group that followed it.
    struct TargetMove {
        uint64 epoch;
        uint256 group;
    }

    /// @dev A destination lineage. `parent == id` for a root; only a root's
    /// `target` is current.
    struct TargetGroup {
        uint256 parent;
        uint256 size;
        bytes32 target;
    }

    SickleFactory public immutable factory;
    address public immutable moduleRegistry;
    address public immutable nftSettingsRegistry;
    PositionPolicyRegistry public immutable previousRegistry;

    mapping(bytes32 slot => Record) private records;
    mapping(Sickle => uint64) public targetEpoch;
    mapping(bytes32 => TargetMove[]) private targetMoves;
    mapping(bytes32 => uint256) private activeGroup;
    mapping(uint256 => TargetGroup) private groups;
    uint256 private groupCount;

    event LinkSet(
        Sickle indexed sickle,
        bytes32 indexed kind,
        bytes32 indexed slot,
        bool enabled,
        bytes32 targetId,
        bytes32 binding,
        uint64 epoch
    );
    event ExitDelaySet(
        Sickle indexed sickle,
        bytes32 indexed kind,
        bytes32 indexed slot,
        uint8 delayMin
    );
    event PositionMoved(
        Sickle indexed sickle, bytes32 fromSlot, bytes32 toSlot
    );
    event TargetRedirected(
        Sickle indexed sickle,
        bytes32 fromTargetId,
        bytes32 toTargetId,
        uint64 epoch
    );

    error NotSickleOwner();
    error OnlySickle();
    error OnlyNftSettingsRegistry();
    error LinkNotSet();
    error InvalidTarget();
    error InvalidPredecessor();

    constructor(
        SickleFactory factory_,
        PositionModuleRegistry moduleRegistry_,
        address nftSettingsRegistry_,
        PositionPolicyRegistry previous_
    ) {
        if (moduleRegistry_.factory() != factory_) revert InvalidPredecessor();
        if (
            address(previous_) != address(0)
                && (address(previous_).code.length == 0
                    || previous_.factory() != factory_)
        ) revert InvalidPredecessor();
        factory = factory_;
        moduleRegistry = address(moduleRegistry_);
        nftSettingsRegistry = nftSettingsRegistry_;
        previousRegistry = previous_;
    }

    /* Reads */

    /// @notice The position's opt-in with its current destination. A
    /// disabled or absent opt-in reads as all zero.
    function link(
        Sickle sickle,
        PositionRef calldata ref
    ) external view returns (PositionLink memory) {
        (IPositionModule module, bytes32 slot) = _slotOf(sickle, ref);
        return _link(sickle, module, slot, ref);
    }

    function exitDelay(
        Sickle sickle,
        PositionRef calldata ref
    ) external view returns (uint8) {
        (IPositionModule module, bytes32 slot) = _slotOf(sickle, ref);
        return _delay(sickle, module, slot, ref);
    }

    function slotOf(
        Sickle sickle,
        PositionRef calldata ref
    ) external view returns (bytes32 slot) {
        (, slot) = _slotOf(sickle, ref);
    }

    /// @notice Whether this generation or an earlier one wrote the
    /// position's link and its exit delay. Typed legacy entries are not
    /// writes. Never reverts for an unknown kind.
    function written(
        Sickle sickle,
        PositionRef calldata ref
    ) external view returns (bool link_, bool delay_) {
        IPositionModule module =
            PositionModuleRegistry(moduleRegistry).moduleOfAny(ref.kind);
        if (address(module) == address(0)) return (false, false);
        return _written(sickle, _slot(sickle, module, ref.position), ref);
    }

    /// @notice The destination a link naming `targetId`, written at `epoch`,
    /// currently compounds into.
    function resolveTarget(
        Sickle sickle,
        bytes32 targetId,
        uint64 epoch
    ) external view returns (bytes32) {
        return _resolve(sickle, targetId, epoch);
    }

    /* Owner writes */

    /// @notice Opt `source` into multi-compounding into `target`. A
    /// destination opts in by naming itself.
    function setLink(
        Sickle sickle,
        PositionRef calldata source,
        PositionRef calldata target,
        bytes calldata linkInput
    ) external {
        _onlyOwner(sickle);
        PositionModuleRegistry registry = PositionModuleRegistry(moduleRegistry);
        IPositionModule sourceModule = registry.moduleOf(source.kind);
        bytes32 targetId =
            registry.moduleOf(target.kind).targetIdOf(sickle, target.position);
        if (targetId == bytes32(0)) revert InvalidTarget();
        bytes32 binding = sourceModule.sourceBinding(source.position, linkInput);
        _writeLink(
            sickle,
            source.kind,
            _slot(sickle, sourceModule, source.position),
            true,
            targetId,
            binding
        );
    }

    /// @notice Revoke an opt-in. Reverts when none is in force, including on
    /// an obsolete identity whose opt-in already moved, so the caller retries
    /// against the live position instead of reporting an ineffective revoke.
    function unsetLink(
        Sickle sickle,
        PositionRef calldata source
    ) external {
        _onlyOwner(sickle);
        (IPositionModule module, bytes32 slot) = _slotOf(sickle, source);
        if (!_link(sickle, module, slot, source).enabled) revert LinkNotSet();
        _writeLink(sickle, source.kind, slot, false, bytes32(0), bytes32(0));
    }

    /// @notice The advisory delay, in minutes, a keeper waits after the exit
    /// trigger. Zero is no delay, and masks a predecessor's delay.
    function setExitDelay(
        Sickle sickle,
        PositionRef calldata ref,
        uint8 delayMin
    ) external {
        _onlyOwner(sickle);
        (, bytes32 slot) = _slotOf(sickle, ref);
        _writeDelay(sickle, ref.kind, slot, delayMin);
    }

    /* Lifecycle */

    /// @notice A position's identity changed (a rebalance into another
    /// range, a migration into another position). Records written here or
    /// in an earlier generation move with it, tombstones included, and the
    /// old slot is tombstoned. An enabled link is rebound to the new
    /// position's source binding (its farm, for an NFT), as the typed
    /// registries rewrite a migrated config's source. If the position was a
    /// destination naming itself as `fromTargetId`, its lineage moves to
    /// `toTargetId`. Slots no generation wrote stay with the typed
    /// registries, which the migrating library updates itself.
    function moved(
        Sickle sickle,
        PositionRef calldata from,
        PositionRef calldata to,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external {
        _onlySickleOrRelay(sickle);
        PositionModuleRegistry registry = PositionModuleRegistry(moduleRegistry);
        IPositionModule fromModule = registry.moduleOfAny(from.kind);
        IPositionModule toModule = registry.moduleOfAny(to.kind);
        if (
            address(fromModule) == address(0) || address(toModule) == address(0)
        ) {
            return;
        }
        _move(sickle, fromModule, from, toModule, to, fromTargetId, toTargetId);
    }

    /// @notice The position was closed (fully exited); its policy is
    /// tombstoned so it cannot revive if the same identity is funded again.
    function closed(
        Sickle sickle,
        PositionRef calldata ref
    ) external {
        _onlySickleOrRelay(sickle);
        IPositionModule module =
            PositionModuleRegistry(moduleRegistry).moduleOfAny(ref.kind);
        if (address(module) == address(0)) return;
        bytes32 slot = _slot(sickle, module, ref.position);
        _writeLink(sickle, ref.kind, slot, false, bytes32(0), bytes32(0));
        _writeDelay(sickle, ref.kind, slot, 0);
    }

    /// @notice Every link naming `fromTargetId` (written before now) follows
    /// to `toTargetId`.
    function retarget(
        Sickle sickle,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) external {
        _onlySickleOrRelay(sickle);
        if (
            fromTargetId == bytes32(0) || toTargetId == bytes32(0)
                || fromTargetId == toTargetId
        ) revert InvalidTarget();
        _moveTarget(sickle, fromTargetId, toTargetId);
    }

    /// @notice An NFT rebalance moved a position to a new token id. NFT
    /// destinations are identified by farm and pool, not token id, so no
    /// lineage moves. Must not revert: NftSettingsRegistry calls every
    /// module in the rebalance itself.
    function onRebalance(
        NftKey calldata oldKey,
        NftKey calldata newKey
    ) external override {
        if (msg.sender != nftSettingsRegistry) {
            revert OnlyNftSettingsRegistry();
        }
        bytes32 fromSlot = _nftSlot(oldKey);
        bytes32 toSlot = _nftSlot(newKey);
        if (fromSlot == toSlot) return;
        Record memory r = records[fromSlot];
        PositionRef memory oldRef = _nftRef(oldKey);
        PositionRef memory newRef = _nftRef(newKey);
        bool moveLink = r.linkWritten;
        bool moveDelay = r.delayWritten;
        // An earlier generation stops receiving rebalances once it is
        // replaced as a settings module, so carry what it wrote, unless it
        // still receives them and already followed this one. The typed
        // registries follow unwritten slots themselves.
        if (address(previousRegistry) != address(0) && !(moveLink && moveDelay))
        {
            (bool oldLink, bool oldDelay) =
                _previousWritten(oldKey.sickle, oldRef);
            (bool newLink, bool newDelay) =
                _previousWritten(newKey.sickle, newRef);
            moveLink = moveLink || (oldLink && !newLink);
            moveDelay = moveDelay || (oldDelay && !newDelay);
        }
        if (!moveLink && !moveDelay) return;
        PositionLink memory current;
        if (moveLink) current = _carriedLink(oldKey.sickle, r, oldRef);
        uint8 delay = moveDelay ? _carriedDelay(oldKey.sickle, r, oldRef) : 0;
        _transfer(
            oldKey.sickle,
            PositionKinds.NFT,
            fromSlot,
            toSlot,
            newRef,
            moveLink,
            current,
            moveDelay,
            delay
        );
    }

    /* Internal: records */

    function _move(
        Sickle sickle,
        IPositionModule fromModule,
        PositionRef calldata from,
        IPositionModule toModule,
        PositionRef calldata to,
        bytes32 fromTargetId,
        bytes32 toTargetId
    ) private {
        bytes32 fromSlot = _slot(sickle, fromModule, from.position);
        bytes32 toSlot = _slot(sickle, toModule, to.position);
        if (fromSlot == toSlot) return;
        // An earlier generation never sees this move, so what it wrote is
        // carried forward with this generation's own records.
        (bool moveLink, bool moveDelay) = _written(sickle, fromSlot, from);
        if (!moveLink && !moveDelay) return;
        PositionLink memory current;
        if (moveLink) current = _link(sickle, fromModule, fromSlot, from);
        uint8 delay = moveDelay ? _delay(sickle, fromModule, fromSlot, from) : 0;
        if (
            current.enabled && fromTargetId != bytes32(0)
                && current.targetId == fromTargetId && toTargetId != bytes32(0)
                && toTargetId != fromTargetId
        ) {
            _moveTarget(sickle, fromTargetId, toTargetId);
            current.targetId = toTargetId;
        }
        if (current.enabled) current = _rebind(current, toModule, to);
        _transfer(
            sickle,
            to.kind,
            fromSlot,
            toSlot,
            to,
            moveLink,
            current,
            moveDelay,
            delay
        );
    }

    /// @dev The moved link keeps its destination and is bound to the new
    /// position; if the new position's module rejects it, the link is
    /// carried as revoked rather than failing the owner's migration.
    function _rebind(
        PositionLink memory current,
        IPositionModule toModule,
        PositionRef calldata to
    ) private view returns (PositionLink memory) {
        try toModule.sourceBinding(to.position, "") returns (bytes32 binding) {
            current.binding = binding;
            return current;
        } catch {
            return PositionLink(false, bytes32(0), bytes32(0));
        }
    }

    function _written(
        Sickle sickle,
        bytes32 slot,
        PositionRef memory ref
    ) private view returns (bool link_, bool delay_) {
        Record storage r = records[slot];
        link_ = r.linkWritten;
        delay_ = r.delayWritten;
        if (!(link_ && delay_)) {
            (bool previousLink, bool previousDelay) =
                _previousWritten(sickle, ref);
            link_ = link_ || previousLink;
            delay_ = delay_ || previousDelay;
        }
    }

    function _previousWritten(
        Sickle sickle,
        PositionRef memory ref
    ) private view returns (bool, bool) {
        if (address(previousRegistry) == address(0)) return (false, false);
        try previousRegistry.written(sickle, ref) returns (bool l, bool d) {
            return (l, d);
        } catch {
            return (false, false);
        }
    }

    /// @dev The rebalanced position's link, from this generation's record or
    /// an earlier generation's; revoked if the earlier read fails.
    function _carriedLink(
        Sickle sickle,
        Record memory r,
        PositionRef memory ref
    ) private view returns (PositionLink memory l) {
        if (r.linkWritten) {
            if (!r.enabled) return l;
            return PositionLink(
                true, _resolve(sickle, r.targetId, r.epoch), r.binding
            );
        }
        try previousRegistry.link(sickle, ref) returns (PositionLink memory p) {
            l = p;
        } catch {
            return l;
        }
        if (l.enabled) l.targetId = _resolve(sickle, l.targetId, 0);
    }

    function _carriedDelay(
        Sickle sickle,
        Record memory r,
        PositionRef memory ref
    ) private view returns (uint8) {
        if (r.delayWritten) return r.delayMin;
        try previousRegistry.exitDelay(sickle, ref) returns (uint8 d) {
            return d;
        } catch {
            return 0;
        }
    }

    /// @dev Tombstones the moved fields at `fromSlot` and writes their
    /// resolved values to `toSlot` under the current epoch, without letting a
    /// move overwrite an active link on `toSlot` or let a smaller/zero exit
    /// delay weaken a larger active exit delay on `toSlot`.
    function _transfer(
        Sickle sickle,
        bytes32 kind,
        bytes32 fromSlot,
        bytes32 toSlot,
        PositionRef memory toRef,
        bool moveLink,
        PositionLink memory current,
        bool moveDelay,
        uint8 delay
    ) private {
        emit PositionMoved(sickle, fromSlot, toSlot);
        if (moveLink) {
            _writeLink(sickle, kind, fromSlot, false, bytes32(0), bytes32(0));
            if (!_writtenLinkEnabled(sickle, toSlot, toRef)) {
                _writeLink(
                    sickle,
                    kind,
                    toSlot,
                    current.enabled,
                    current.targetId,
                    current.binding
                );
            }
        }
        if (moveDelay) {
            _writeDelay(sickle, kind, fromSlot, 0);
            if (delay >= _writtenDelay(sickle, toSlot, toRef)) {
                _writeDelay(sickle, kind, toSlot, delay);
            }
        }
    }

    function _writtenLinkEnabled(
        Sickle sickle,
        bytes32 slot,
        PositionRef memory ref
    ) private view returns (bool) {
        Record storage r = records[slot];
        if (r.linkWritten) return r.enabled;
        (bool prevLink,) = _previousWritten(sickle, ref);
        if (!prevLink) return false;
        try previousRegistry.link(sickle, ref) returns (PositionLink memory l) {
            return l.enabled;
        } catch {
            return false;
        }
    }

    function _writtenDelay(
        Sickle sickle,
        bytes32 slot,
        PositionRef memory ref
    ) private view returns (uint8) {
        Record storage r = records[slot];
        if (r.delayWritten) return r.delayMin;
        (, bool prevDelay) = _previousWritten(sickle, ref);
        if (!prevDelay) return 0;
        try previousRegistry.exitDelay(sickle, ref) returns (uint8 d) {
            return d;
        } catch {
            return 0;
        }
    }

    function _link(
        Sickle sickle,
        IPositionModule module,
        bytes32 slot,
        PositionRef calldata ref
    ) private view returns (PositionLink memory l) {
        Record storage r = records[slot];
        if (r.linkWritten) {
            if (!r.enabled) return l;
            return PositionLink(
                true, _resolve(sickle, r.targetId, r.epoch), r.binding
            );
        }
        if (address(previousRegistry) != address(0)) {
            l = previousRegistry.link(sickle, ref);
        } else {
            bool found;
            (found, l) = module.legacyLink(sickle, ref.position);
            if (!found || !l.enabled) return PositionLink(false, 0, 0);
        }
        if (l.enabled) l.targetId = _resolve(sickle, l.targetId, 0);
    }

    function _delay(
        Sickle sickle,
        IPositionModule module,
        bytes32 slot,
        PositionRef calldata ref
    ) private view returns (uint8 delay) {
        Record storage r = records[slot];
        if (r.delayWritten) return r.delayMin;
        if (address(previousRegistry) != address(0)) {
            return previousRegistry.exitDelay(sickle, ref);
        }
        (bool found, uint8 legacy) =
            module.legacyExitDelay(sickle, ref.position);
        return found ? legacy : 0;
    }

    function _writeLink(
        Sickle sickle,
        bytes32 kind,
        bytes32 slot,
        bool enabled,
        bytes32 targetId,
        bytes32 binding
    ) private {
        Record storage r = records[slot];
        uint64 epoch = targetEpoch[sickle];
        r.linkWritten = true;
        r.enabled = enabled;
        r.epoch = epoch;
        r.targetId = targetId;
        r.binding = binding;
        emit LinkSet(sickle, kind, slot, enabled, targetId, binding, epoch);
    }

    function _writeDelay(
        Sickle sickle,
        bytes32 kind,
        bytes32 slot,
        uint8 delayMin
    ) private {
        Record storage r = records[slot];
        r.delayWritten = true;
        r.delayMin = delayMin;
        emit ExitDelaySet(sickle, kind, slot, delayMin);
    }

    /* Internal: destination lineages */

    function _resolve(
        Sickle sickle,
        bytes32 targetId,
        uint64 epoch
    ) private view returns (bytes32) {
        TargetMove[] storage moves = targetMoves[_targetKey(sickle, targetId)];
        uint256 low;
        uint256 high = moves.length;
        while (low < high) {
            uint256 middle = (low + high) / 2;
            if (moves[middle].epoch <= epoch) low = middle + 1;
            else high = middle;
        }
        if (low == moves.length) return targetId;
        return groups[_root(moves[low].group)].target;
    }

    function _moveTarget(
        Sickle sickle,
        bytes32 from,
        bytes32 to
    ) private {
        bytes32 fromKey = _targetKey(sickle, from);
        bytes32 toKey = _targetKey(sickle, to);
        uint256 group = _root(activeGroup[fromKey]);
        if (group == 0) {
            group = ++groupCount;
            groups[group].parent = group;
            groups[group].size = 1;
        }
        uint256 other = _root(activeGroup[toKey]);
        if (other != 0 && other != group) {
            if (groups[group].size < groups[other].size) {
                (group, other) = (other, group);
            }
            groups[other].parent = group;
            groups[group].size += groups[other].size;
        }
        groups[group].target = to;
        delete activeGroup[fromKey];
        activeGroup[toKey] = group;
        uint64 epoch = ++targetEpoch[sickle];
        targetMoves[fromKey].push(TargetMove(epoch, group));
        emit TargetRedirected(sickle, from, to, epoch);
    }

    /// @dev Only merges set a parent, and the smaller group goes under the
    /// larger, so the walk is at most log2 of the number of groups.
    function _root(
        uint256 group
    ) private view returns (uint256) {
        while (group != 0 && groups[group].parent != group) {
            group = groups[group].parent;
        }
        return group;
    }

    /* Internal: keys and access */

    function _slotOf(
        Sickle sickle,
        PositionRef calldata ref
    ) private view returns (IPositionModule module, bytes32 slot) {
        module = PositionModuleRegistry(moduleRegistry).moduleOfAny(ref.kind);
        if (address(module) == address(0)) {
            revert PositionModuleRegistry.KindNotRegistered(ref.kind);
        }
        slot = _slot(sickle, module, ref.position);
    }

    function _slot(
        Sickle sickle,
        IPositionModule module,
        bytes calldata position
    ) private view returns (bytes32) {
        (bytes32 ns, bytes32 key) = module.settingsKey(position);
        return keccak256(abi.encode(sickle, ns, key));
    }

    /// @dev NFT and ERC-6909 modules key the shared NFT namespace by
    /// (manager, token id), so a rebalance reaches the slot without a module.
    function _nftSlot(
        NftKey calldata key
    ) private pure returns (bytes32) {
        return keccak256(
            abi.encode(
                key.sickle,
                PositionKinds.NFT_NS,
                keccak256(abi.encode(key.nftManager, key.tokenId))
            )
        );
    }

    /// @dev The NFT namespace keys by (manager, token id); the farm is not
    /// part of the slot.
    function _nftRef(
        NftKey calldata key
    ) private pure returns (PositionRef memory) {
        return PositionRef(
            PositionKinds.NFT,
            abi.encode(
                NftPosition(Farm(address(0), 0), key.nftManager, key.tokenId)
            )
        );
    }

    function _targetKey(
        Sickle sickle,
        bytes32 targetId
    ) private pure returns (bytes32) {
        return keccak256(abi.encode(sickle, targetId));
    }

    function _onlyOwner(
        Sickle sickle
    ) private view {
        if (factory.admins(address(sickle)) != msg.sender) {
            revert NotSickleOwner();
        }
    }

    function _onlySickleOrRelay(
        Sickle sickle
    ) private view {
        if (factory.admins(address(sickle)) == address(0)) revert OnlySickle();
        if (msg.sender != address(sickle) && msg.sender != moduleRegistry) {
            revert OnlySickle();
        }
    }
}
