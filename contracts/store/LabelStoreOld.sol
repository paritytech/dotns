// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";

import {IDotnsStore} from "./IDotnsStore.sol";
import {ILabelStoreOld} from "./ILabelStoreOld.sol";
import {IDotnsProtocolRegistryOld} from "../registry/IDotnsProtocolRegistryOld.sol";
import {StoreAuthOld} from "../utils/StoreAuthOld.sol";

/// @title LabelStore
/// @notice Permanent per-user dotNS label store.
/// @dev One instance per user, deployed as a `BeaconProxy` by `StoreFactory` during registration.
///      Bound to its user forever: `_owner` and `_protocolRegistry` are set once at `initialize`
///      and never mutate. Writes are gated to the registrar, an authorised controller or the
///      registry, rather than to anything the protocol registry happens to hold
///      (@custom:function StoreAuth.isStoreWriter); every labelhash is single-write and
///      permanently locked on first use.
/// @dev Labels-only by invariant: this store holds registration records only. Every other
///      per-name category (reverse, content, forward address, chat key, device link) lives on a
///      dedicated resolver, never here.
/// @dev Storage collision: the `BeaconProxy` stores the beacon address at EIP-1967 slot
///      `keccak256("eip1967.proxy.beacon") - 1`, which is non-sequential and cannot collide
///      with this contract's sequential storage slots.
/// @custom:security-contact admin@parity.io
contract LabelStoreOld is Initializable, ILabelStoreOld {
    /// @dev Permanent user this store belongs to. Set in `initialize`.
    address private _owner;

    /// @dev Canonical dotNS protocol registry. Set in `initialize`.
    address private _protocolRegistry;

    /// @dev labelhash => stored label string.
    mapping(bytes32 labelhash => string label) private _labels;

    /// @dev Insertion-order list of all stored labelhashes. Append-only.
    bytes32[] private _labelList;

    /// @dev labelhash => 1-indexed position in `_labelList` (zero means "not present").
    /// Doubles as the permanent-lock sentinel: a non-zero index proves the label was written and
    /// the contract has no deletion path, so the index is also the locked flag.
    mapping(bytes32 labelhash => uint256 indexPlusOne) private _labelIndex;

    /// @dev Reserved storage space to allow for layout changes in future beacon upgrades.
    // forge-lint: disable-next-line(mixed-case-variable)
    uint256[50] private __gap;

    /// @notice Restricts writes to the protocol components named in @custom:function
    /// StoreAuth.isStoreWriter.
    modifier onlyAuthorisedProtocol() {
        _onlyAuthorisedProtocol();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc ILabelStoreOld
    function initialize(address user_, address protocolRegistry_) external override initializer {
        require(user_ != address(0), InvalidUser(user_));
        require(protocolRegistry_ != address(0), InvalidProtocolRegistry(protocolRegistry_));
        _owner = user_;
        _protocolRegistry = protocolRegistry_;
    }

    /// @inheritdoc ILabelStoreOld
    function storeLabel(
        bytes32 labelhash,
        string calldata label
    )
        external
        override
        onlyAuthorisedProtocol
    {
        require(labelhash != bytes32(0), InvalidLabel(labelhash));
        require(_labelIndex[labelhash] == 0, LabelAlreadyExists(labelhash));

        // Cache `length + 1` before `push` so the post-push length SLOAD is avoided; the value is
        // also the 1-indexed position we are about to write.
        uint256 newIndex = _labelList.length + 1;
        _labels[labelhash] = label;
        _labelList.push(labelhash);
        _labelIndex[labelhash] = newIndex;

        emit LabelStored(_owner, labelhash, label);
    }

    /// @inheritdoc IDotnsStore
    function owner() external view override returns (address owner_) {
        return _owner;
    }

    /// @inheritdoc ILabelStoreOld
    function protocolRegistry() external view override returns (address protocolRegistry_) {
        return _protocolRegistry;
    }

    /// @inheritdoc ILabelStoreOld
    function hasLabel(bytes32 labelhash) external view override returns (bool exists) {
        return _labelIndex[labelhash] != 0;
    }

    /// @inheritdoc ILabelStoreOld
    function isLocked(bytes32 labelhash) external view override returns (bool locked) {
        return _labelIndex[labelhash] != 0;
    }

    /// @inheritdoc ILabelStoreOld
    function getLabel(bytes32 labelhash) external view override returns (string memory label) {
        return _labels[labelhash];
    }

    /// @inheritdoc ILabelStoreOld
    function getLabelCount() external view override returns (uint256 count) {
        return _labelList.length;
    }

    /// @inheritdoc ILabelStoreOld
    function getLabelAt(uint256 index) external view override returns (string memory label) {
        return _labels[_labelList[index]];
    }

    /// @inheritdoc ILabelStoreOld
    function getLabelhashAt(uint256 index) external view override returns (bytes32 labelhash) {
        return _labelList[index];
    }

    /// @inheritdoc ILabelStoreOld
    function getLabels(
        uint256 offset,
        uint256 limit
    )
        external
        view
        override
        returns (string[] memory labels)
    {
        uint256 total = _labelList.length;
        if (offset >= total) return new string[](0);

        uint256 available = total - offset;
        uint256 count = limit < available ? limit : available;

        labels = new string[](count);
        for (uint256 i; i < count; ++i) {
            labels[i] = _labels[_labelList[offset + i]];
        }
    }

    /// @inheritdoc ILabelStoreOld
    function getLabelhashes(
        uint256 offset,
        uint256 limit
    )
        external
        view
        override
        returns (bytes32[] memory labelhashes)
    {
        uint256 total = _labelList.length;
        if (offset >= total) return new bytes32[](0);

        uint256 available = total - offset;
        uint256 count = limit < available ? limit : available;

        labelhashes = new bytes32[](count);
        for (uint256 i; i < count; ++i) {
            labelhashes[i] = _labelList[offset + i];
        }
    }

    /// @notice Returns the release this network declares it runs, read live from the protocol
    ///         registry so every dotNS contract reports one synchronised value.
    /// @dev Mirror of `IDotnsProtocolRegistry.protocolVersion`, kept under the historical
    ///      `version()` selector for ABI compatibility. It reports the network's declaration,
    ///      not this contract's build; per-contract identity is the codehash declared on the
    ///      registry.
    /// @return versionString Declared release as bare semver, empty when never declared.
    function version() external view virtual returns (string memory versionString) {
        versionString = IDotnsProtocolRegistryOld(_protocolRegistry).protocolVersion();
    }

    /// @notice Internal authorisation check deferred from the `onlyAuthorisedProtocol` modifier.
    function _onlyAuthorisedProtocol() internal view {
        require(
            StoreAuthOld.isStoreWriter(_protocolRegistry, msg.sender), NotAuthorised(msg.sender)
        );
    }
}
