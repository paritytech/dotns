// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {
    ERC165Upgradeable
} from "@openzeppelin/contracts-upgradeable/utils/introspection/ERC165Upgradeable.sol";
import {IDotnsReverseResolver} from "./IDotnsReverseResolver.sol";
import {IDotnsProtocolRegistryOld} from "../registry/IDotnsProtocolRegistryOld.sol";
import {IDotnsRegistryOld} from "../registry/IDotnsRegistryOld.sol";
import {DotnsConstantsOld} from "../utils/DotnsConstantsOld.sol";
import {LabelUtils} from "../utils/LabelUtils.sol";
import {SubnodeUtilsOld} from "../utils/SubnodeUtilsOld.sol";
import {StringUtils} from "../utils/StringUtils.sol";

/// @title dotNS Reverse Resolver
/// @notice Resolves an address to its associated name under the network TLD.
/// @dev Writes are gated on a fixed writer address resolved from the protocol
///      registry (the registrar or its controller), not on node ownership.
///      Reverse records bind to an EOA rather than a registry node, so authority
///      is delegated to the contract that mints names on the user's behalf.
/// @custom:security-contact admin@parity.io
contract DotnsReverseResolverOld is
    Initializable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    ERC165Upgradeable,
    IDotnsReverseResolver
{
    /// @dev Mapping from address to its reverse name. An empty string indicates
    ///      that no reverse name is set.
    mapping(address owner => string name) private reverseNames;

    /// @notice Protocol-level address registry for all dotNS contracts.
    IDotnsProtocolRegistryOld public protocolRegistry;

    /// @dev Reserved storage space to allow for layout changes in the future.
    // forge-lint: disable-next-line(mixed-case-variable)
    uint256[50] private __gap;

    /// @notice Restricts access to the configured registrar.
    modifier onlyRegistrar() {
        _onlyRegistrar();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialises the reverse resolver.
    /// @dev May only be called once per proxy; a repeat call reverts with
    ///      @custom:reverts InvalidInitialization. Emits @custom:emits OwnershipTransferred when
    ///      `msg.sender` is recorded as the initial owner and @custom:emits Initialized once
    ///      setup completes.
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
        __ERC165_init();
        protocolRegistry = registry;
    }

    /// @inheritdoc IDotnsReverseResolver
    function setReverseName(address addr, string calldata name) external override onlyRegistrar {
        reverseNames[addr] = name;
        emit ReverseNameSet(addr, name);
    }

    /// @inheritdoc IDotnsReverseResolver
    function claimReverseRecord(string calldata label) external override {
        bytes32 node = _nodeOf(label);
        require(_registry().owner(node) == msg.sender, NotNameOwner(msg.sender, uint256(node)));

        string memory fullName = string.concat(label, protocolRegistry.tld());
        reverseNames[msg.sender] = fullName;
        emit ReverseNameSet(msg.sender, fullName);
    }

    /// @inheritdoc IDotnsReverseResolver
    function nameOf(address addr) external view override returns (string memory name) {
        string memory stored = reverseNames[addr];
        if (bytes(stored).length == 0) return "";

        // Strip the TLD suffix and validate against current ownership so a transferred-away
        // name never resolves under a stale reverse record.
        string memory label = LabelUtils.stripTld(protocolRegistry.tld(), stored);
        if (bytes(label).length == 0) return "";

        if (_registry().owner(_nodeOf(label)) != addr) return "";
        return stored;
    }

    /// @notice Resolves the node a name maps to, whether tokenised or a device-name subname.
    /// @dev A device name is `stem` beneath its numeric container, so it hashes as a subnode; any
    ///      other name hashes as a second-level label under the TLD. Ownership of either is read
    ///      through the registry, which delegates a tokenised name to the registrar and holds a
    ///      subname directly.
    /// @param label Bare label without the TLD, e.g. `alice` or `alice.01`.
    /// @return node The node the name resolves to.
    function _nodeOf(string memory label) internal view returns (bytes32 node) {
        bytes32 tldNode = protocolRegistry.tldNode();
        if (StringUtils.isDeviceLabelMemory(label)) {
            return SubnodeUtilsOld.deviceSubnodeOf(tldNode, label);
        }
        node = LabelUtils.namehashUnder(tldNode, LabelUtils.labelhashMemory(label));
    }

    /// @notice Resolves the registry via the protocol registry.
    function _registry() internal view returns (IDotnsRegistryOld) {
        return IDotnsRegistryOld(protocolRegistry.get(DotnsConstantsOld.REGISTRY));
    }

    /// @inheritdoc ERC165Upgradeable
    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC165Upgradeable)
        returns (bool supported)
    {
        return interfaceId == type(IDotnsReverseResolver).interfaceId
            || super.supportsInterface(interfaceId);
    }

    /// @notice Internal check enforcing registrar-only access.
    function _onlyRegistrar() internal view {
        address controller = protocolRegistry.get(DotnsConstantsOld.CONTROLLER);
        address registrar = protocolRegistry.get(DotnsConstantsOld.REGISTRAR);
        require(
            msg.sender == controller || msg.sender == registrar, NotRegistrarController(msg.sender)
        );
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
