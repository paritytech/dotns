// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {IDotnsRegistryOld} from "./IDotnsRegistryOld.sol";
import {IDotnsController} from "../registrars/IDotnsController.sol";
import {IDotnsRegistrarOld} from "../registrars/IDotnsRegistrarOld.sol";
import {IStoreFactoryOld} from "../store/IStoreFactoryOld.sol";
import {StoreUtilsOld} from "../utils/StoreUtilsOld.sol";
import {LabelUtils} from "../utils/LabelUtils.sol";
import {IDotnsProtocolRegistryOld} from "./IDotnsProtocolRegistryOld.sol";
import {StringUtils} from "../utils/StringUtils.sol";
import {DotnsConstantsOld} from "../utils/DotnsConstantsOld.sol";

/// @title dotNS Registry
/// @author Parity
/// @notice Upgradeable on-chain registry for hierarchical name ownership and resolution.
/// @dev Tokenised second-level nodes store `owner == address(0)` as a sentinel and defer to
///      `IDotnsRegistrar.ownerOf`; subnodes carry an explicit owner address in `records`.
/// @custom:security-contact admin@parity.io
contract DotnsRegistryOld is Initializable, UUPSUpgradeable, OwnableUpgradeable, IDotnsRegistryOld {
    using StoreUtilsOld for IStoreFactoryOld;
    using StringUtils for *;

    /// @notice Mapping of node identifiers to records.
    mapping(bytes32 node => Record record) private records;

    /// @notice Protocol-level address registry for all dotNS contracts.
    IDotnsProtocolRegistryOld public protocolRegistry;

    uint256[50] private __gap;

    /// @notice Restricts access to the current owner of `node`.
    modifier authorised(bytes32 node) {
        _authorised(node);
        _;
    }

    /// @notice Restricts access to the configured registrar controller.
    modifier onlyRegistrarController() {
        _onlyRegistrarController();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialises the registry.
    /// @dev Callable exactly once via `Initializable`, otherwise
    ///      @custom:reverts InvalidInitialization. `registry` must be non-zero, otherwise
    ///      @custom:reverts NotAllowed.
    /// @param initialOwner Address that owns the contract once initialised.
    /// @param registry Protocol-level address registry used to resolve sibling contracts.
    function initialize(
        address initialOwner,
        IDotnsProtocolRegistryOld registry
    )
        external
        initializer
    {
        __Ownable_init(initialOwner);

        require(address(registry) != address(0), NotAllowed());
        protocolRegistry = registry;
    }

    /// @inheritdoc IDotnsRegistryOld
    function setSubnodeOwner(SubnodeRecord calldata record)
        external
        override
        authorised(record.parentNode)
        returns (bytes32 subnode)
    {
        address newOwner = record.owner;
        require(newOwner != address(0), NotAllowed());

        // Deferring the store write (persist == false) is a controller workflow: the deferred label
        // is backfilled later by an authorised writer, and only a registered controller drives that
        // path. Every other caller must persist eagerly rather than strand an unindexed label.
        if (!record.persist) {
            _onlyRegistrarController();
        }

        bytes32 parentNode = record.parentNode;
        string calldata subLabel = record.subLabel;
        string calldata parentLabel = record.parentLabel;
        require(subLabel.isSingleLabel(), InvalidLabel());
        require(parentLabel.isNamePath(), ParentLabelMismatch());
        require(_parentNamehash(parentLabel) == parentNode, ParentLabelMismatch());

        bytes32 labelhash = LabelUtils.labelhash(subLabel);
        subnode = LabelUtils.namehashUnder(parentNode, labelhash);

        Record storage existing = records[subnode];
        address reverseResolver = protocolRegistry.get(DotnsConstantsOld.REVERSE_RESOLVER);
        if (existing.exists) {
            address previousOwner = existing.owner;
            // Reset the resolver pointer on reassignment so the prior subnode owner's resolver
            // (and any malicious wiring they staged before losing the subnode) cannot be inherited
            // by the new holder. Records keyed by `subnode` on other resolver contracts are not
            // wiped here; consumers should gate reads on current ownership. Skip the resolver
            // write when it already matches the default to avoid a redundant SSTORE on no-op
            // refresh paths.
            existing.owner = newOwner;
            if (existing.resolver != reverseResolver) {
                existing.resolver = reverseResolver;
                emit NewResolver(subnode, reverseResolver);
            }

            if (record.persist && newOwner != previousOwner) {
                string memory fullName =
                    string.concat(subLabel, ".", parentLabel, protocolRegistry.tld());
                _writeSubnodeToStore(newOwner, subnode, fullName);
            }
        } else {
            records[subnode] = Record({owner: newOwner, resolver: reverseResolver, exists: true});
            if (record.persist) {
                string memory fullName =
                    string.concat(subLabel, ".", parentLabel, protocolRegistry.tld());
                _writeSubnodeToStore(newOwner, subnode, fullName);
            }
        }

        emit NewOwner(parentNode, labelhash, newOwner);
    }

    /// @inheritdoc IDotnsRegistryOld
    function setOwner(bytes32 node, address newOwner) external override onlyRegistrarController {
        require(newOwner != address(0), NotAllowed());
        IDotnsRegistrarOld registrar =
            IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        require(registrar.ownerOf(uint256(node)) == newOwner, NotAuthorised());

        // The resolver pointer is reset to the default reverse resolver on every call to this
        // function, which the controller drives on registration and on reclaim from escrow, so a
        // prior owner's resolver cannot follow the name across that recycle. This does not cover a
        // secondary-market ERC-721 `transferFrom`: that path does not call the registry, so a name
        // sold directly carries the seller's resolver pointer until the buyer overwrites it.
        // Nor does it cover the nodes beneath: a subname carries its own owner in `records`,
        // and `_isAuthorised` returns on that owner before it ever consults the registrar, so a
        // seller keeps write authority over every subname whose stored owner is still the
        // seller, until the buyer reassigns each one through `setSubnodeOwner`. A subname
        // created for someone else stays with that owner and leaves the seller no write path.
        // The set is derivable from this contract's `NewOwner` events, which index the parent.
        // Owner remains the zero sentinel so reads delegate to the registrar's ERC-721 holder.
        records[node] = Record({
            owner: address(0),
            resolver: protocolRegistry.get(DotnsConstantsOld.REVERSE_RESOLVER),
            exists: true
        });

        emit NodeTransferred(node, newOwner);
    }

    /// @inheritdoc IDotnsRegistryOld
    function setResolver(bytes32 node, address newResolver) external override authorised(node) {
        records[node].resolver = newResolver;
        emit NewResolver(node, newResolver);
    }

    /// @inheritdoc IDotnsRegistryOld
    function setSubnodeResolver(SubnodeResolverRecord calldata record)
        external
        override
        authorised(record.parentNode)
    {
        string calldata subLabel = record.subLabel;
        string calldata parentLabel = record.parentLabel;
        require(subLabel.isSingleLabel(), InvalidLabel());
        require(parentLabel.isNamePath(), ParentLabelMismatch());
        require(_parentNamehash(parentLabel) == record.parentNode, ParentLabelMismatch());

        bytes32 subnode =
            LabelUtils.namehashUnder(record.parentNode, LabelUtils.labelhash(subLabel));
        Record storage existing = records[subnode];
        require(existing.exists, NotAuthorised());

        existing.resolver = record.resolver;
        emit NewResolver(subnode, record.resolver);
    }

    /// @inheritdoc IDotnsRegistryOld
    function owner(bytes32 node) external view override returns (address) {
        Record storage record = records[node];
        // Read `owner` first: a non-zero stored owner proves the record exists and is a subnode,
        // collapsing the lookup to a single SLOAD. The slower `exists` SLOAD only runs on the
        // tokenised-or-missing branch.
        address storedOwner = record.owner;
        if (storedOwner != address(0)) return storedOwner;
        if (!record.exists) return address(0);
        IDotnsRegistrarOld registrar =
            IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        return registrar.ownerOf(uint256(node));
    }

    /// @inheritdoc IDotnsRegistryOld
    function resolver(bytes32 node) external view override returns (address) {
        return records[node].resolver;
    }

    /// @inheritdoc IDotnsRegistryOld
    function recordExists(bytes32 node) external view override returns (bool) {
        return records[node].exists;
    }

    /// @inheritdoc IDotnsRegistryOld
    function isAuthorised(
        bytes32 node,
        address account
    )
        external
        view
        override
        returns (bool authorisedFlag)
    {
        authorisedFlag = _isAuthorised(node, account);
    }

    /// @notice Writes subnode registration to the owner's `LabelStore`.
    /// @dev Keys the entry by `node` (full namehash) rather than labelhash so a single store
    ///      lookup yields the canonical full name without re-walking the parent chain.
    function _writeSubnodeToStore(
        address storeOwner,
        bytes32 node,
        string memory fullName
    )
        internal
    {
        IStoreFactoryOld factory =
            IStoreFactoryOld(protocolRegistry.get(DotnsConstantsOld.STORE_FACTORY));
        factory.writeNewLabel(storeOwner, node, fullName);
    }

    /// @notice Computes the namehash of `parentLabel` rooted at the network's TLD node.
    /// @dev Walks the label right-to-left in calldata using memory-safe assembly to avoid the
    ///      cost of slicing into intermediate `bytes` and to keep gas linear in the label depth.
    ///      Reads the TLD node from the protocol registry, so it is a view rather than pure.
    function _parentNamehash(string calldata parentLabel) internal view returns (bytes32 node) {
        bytes calldata labels = bytes(parentLabel);
        uint256 end = labels.length;
        require(end != 0, ParentLabelMismatch());

        node = protocolRegistry.tldNode();

        while (true) {
            uint256 start = end;
            while (start > 0 && labels[start - 1] != bytes1(0x2e)) {
                unchecked {
                    --start;
                }
            }

            require(start != end, ParentLabelMismatch());

            bytes32 labelhash;
            assembly ("memory-safe") {
                let pointer := mload(0x40)
                let len := sub(end, start)
                calldatacopy(pointer, add(labels.offset, start), len)
                labelhash := keccak256(pointer, len)
                mstore(pointer, node)
                mstore(add(pointer, 0x20), labelhash)
                node := keccak256(pointer, 0x40)
            }

            if (start == 0) return node;
            end = start - 1;
        }
    }

    /// @notice Internal authorisation check for node ownership.
    /// @dev Reverts with NotAuthorised when `msg.sender` is not authorised for `node`.
    function _authorised(bytes32 node) internal view {
        require(_isAuthorised(node, msg.sender), NotAuthorised());
    }

    /// @notice Canonical authorisation rule for a node, parameterised by `account`.
    /// @dev Honours the sentinel-zero pattern: if the registry has no explicit owner, fall back
    ///      to the registrar's ERC-721 owner / approved / operator-for-all chain. This is the
    ///      single source of truth `_authorised` and `isAuthorised` both delegate to.
    function _isAuthorised(bytes32 node, address account) internal view returns (bool) {
        Record storage record = records[node];

        // Read `owner` first: a non-zero stored owner means this is a subnode with an explicit
        // owner and the existence flag is implied. Skipping the `exists` SLOAD on the common
        // subnode path saves one slot read.
        address storedOwner = record.owner;
        if (storedOwner != address(0)) {
            return storedOwner == account;
        }

        if (!record.exists) return false;

        IDotnsRegistrarOld registrar =
            IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        uint256 tokenId = uint256(node);
        address tokenOwner = registrar.ownerOf(tokenId);
        if (account == tokenOwner) return true;
        // Operator-for-all is the common marketplace / escrow delegation path; check it before
        // the single-token approval so the common case terminates on one STATICCALL.
        if (registrar.isApprovedForAll(tokenOwner, account)) return true;
        return registrar.getApproved(tokenId) == account;
    }

    /// @notice Internal check for registrar-authorised controller privileges.
    /// @dev The registry trusts every controller the registrar trusts. Routing controller
    ///      authorisation through the registrar's `controllers` mapping keeps the trust list
    ///      in one place and lets commit-reveal and PoP controllers coexist without registry
    ///      reconfiguration on each addition.
    function _onlyRegistrarController() internal view {
        IDotnsRegistrarOld registrar =
            IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        require(registrar.controllers(IDotnsController(msg.sender)), NotAuthorised());
    }

    /// @notice Returns the release this network declares it runs, read live from the protocol
    ///         registry so every dotNS contract reports one synchronised value.
    /// @dev Mirror of `IDotnsProtocolRegistry.protocolVersion`, kept under the historical
    ///      `version()` selector for ABI compatibility. It reports the network's declaration,
    ///      not this contract's build; per-contract identity is the codehash declared on the
    ///      registry.
    /// @return versionString Declared release as bare semver, empty when never declared.
    function version() external view virtual returns (string memory versionString) {
        versionString = protocolRegistry.protocolVersion();
    }
    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
