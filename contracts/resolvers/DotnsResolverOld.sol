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

import {IDotnsResolverOld} from "./IDotnsResolverOld.sol";
import {IDotnsRegistryOld} from "../registry/IDotnsRegistryOld.sol";
import {IDotnsProtocolRegistryOld} from "../registry/IDotnsProtocolRegistryOld.sol";
import {DotnsConstantsOld} from "../utils/DotnsConstantsOld.sol";

/// @title dotNS Resolver
/// @notice Stores forward-resolution address records for dotNS nodes
/// @dev Writes are gated on node ownership in the forward registry, not on a
///      privileged writer address. Address records describe where a name points
///      and only the current node owner has the authority to set that target.
/// @custom:security-contact admin@parity.io
contract DotnsResolverOld is
    Initializable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    ERC165Upgradeable,
    IDotnsResolverOld
{
    /// @notice Protocol-level address registry for all dotNS contracts.
    IDotnsProtocolRegistryOld public protocolRegistry;

    /// @dev Reserved storage space to allow for layout changes in the future.
    // forge-lint: disable-next-line(mixed-case-variable)
    uint256[50] private __gap;

    /// @notice Node => resolved address.
    mapping(bytes32 node => address owner) private addresses;

    /// @notice Restricts access to the owner of `node` as recorded in the registry.
    /// @param node Node identifier.
    modifier onlyNodeOwner(bytes32 node) {
        _onlyNodeOwner(node);
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialises the resolver.
    /// @dev Runs once through the UUPS proxy; a repeat call reverts with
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

    /// @inheritdoc IDotnsResolverOld
    function setAddress(bytes32 node, address value) external override onlyNodeOwner(node) {
        addresses[node] = value;
        emit AddressSet(node, value);
    }

    /// @inheritdoc IDotnsResolverOld
    function addressOf(bytes32 node) external view override returns (address value) {
        return addresses[node];
    }

    /// @inheritdoc ERC165Upgradeable
    function supportsInterface(bytes4 interfaceId) public view override returns (bool) {
        return
            interfaceId == type(IDotnsResolverOld).interfaceId
                || super.supportsInterface(interfaceId);
    }

    /// @notice Internal ownership check for a registry node.
    /// @dev Resolves the registry lazily through `protocolRegistry` so a registry
    ///      upgrade or rewire is picked up automatically without a resolver upgrade.
    /// @param node Node identifier.
    function _onlyNodeOwner(bytes32 node) internal view {
        IDotnsRegistryOld _registry =
            IDotnsRegistryOld(protocolRegistry.get(DotnsConstantsOld.REGISTRY));
        require(_registry.owner(node) == msg.sender, NotAuthorised(node, msg.sender));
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
