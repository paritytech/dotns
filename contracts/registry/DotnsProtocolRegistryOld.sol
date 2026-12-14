// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {IDotnsProtocolRegistryOld} from "./IDotnsProtocolRegistryOld.sol";
import {LabelUtils} from "../utils/LabelUtils.sol";
import {StringUtils} from "../utils/StringUtils.sol";

/// @title dotNS Protocol Registry
/// @author Parity
/// @notice Upgradeable address registry for all dotNS protocol contracts, and the authority for
///         the network's top-level domain.
/// @dev Single source of truth for sibling-contract lookups. All siblings resolve each other via
///      well-known `bytes32` constants in `DotnsConstants` rather than holding direct addresses,
///      so an upgrade or rewire only mutates this contract. The TLD node and suffix are set once
///      at initialisation and read live by every consumer, so a network runs one TLD without
///      recompiling its contracts.
/// @custom:security-contact admin@parity.io
contract DotnsProtocolRegistryOld is
    Initializable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    IDotnsProtocolRegistryOld
{
    using StringUtils for string;

    /// @notice Address stored for each well-known protocol key.
    mapping(bytes32 key => address addr) private _addresses;

    /// @notice Reference count per address, incremented for every key it is registered under.
    /// @dev Lets `isRegisteredAddress` answer in O(1) and survive a contract being mapped to
    ///      multiple keys without being treated as deregistered when only one key is rewired.
    mapping(address addr => uint256 refcount) private _registeredRefcount;

    /// @notice Namehash of the TLD node, `namehash(0, keccak256(bytes(tldLabel)))`.
    bytes32 private _tldNode;

    /// @notice TLD suffix including the leading dot, e.g. `.dot`.
    string private _tld;

    /// @notice Codehash declared for the code that executes for each well-known key.
    mapping(bytes32 key => bytes32 codehash) private _expectedCodehash;

    /// @notice Release tag the network was last declared to run, bare semver (e.g. `0.8.0`).
    string private _protocolVersion;

    /// @dev Reserved storage space to allow for layout changes in future upgrades. The declaration
    ///      fields above consume two of the reserved slots, so the gap holds 48 and the contract
    ///      keeps the 54-slot footprint the deployed proxy already uses. Sized this way rather than
    ///      left at 50 because the gap would otherwise start two slots later than on chain, which
    ///      the storage-layout diff rejects and which would put any future appended field on a slot
    ///      the live proxy does not expect.
    uint256[48] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialises the protocol registry and fixes the network's TLD.
    /// @dev Callable exactly once via `Initializable`, otherwise
    ///      @custom:reverts InvalidInitialization. Sets `initialOwner` as owner. `tldLabel` is the
    ///      bare label without a dot (e.g. `dot`, `paseo`); it must be a single DNS label,
    ///      otherwise @custom:reverts InvalidTld. The TLD is fixed here because changing it after
    ///      names exist would reroot every node.
    /// @param initialOwner Address that owns the contract once initialised.
    /// @param tldLabel Bare TLD label, without the leading dot.
    function initialize(address initialOwner, string calldata tldLabel) external initializer {
        __Ownable_init(initialOwner);

        require(tldLabel.isSingleLabel(), InvalidTld());
        _tldNode = LabelUtils.namehashUnder(bytes32(0), LabelUtils.labelhash(tldLabel));
        _tld = string.concat(".", tldLabel);
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function get(bytes32 key) external view override returns (address addr) {
        return _addresses[key];
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function set(bytes32 key, address addr) external override onlyOwner {
        require(addr != address(0), ZeroAddress());

        address previousAddress = _addresses[key];
        if (previousAddress == addr) return;

        if (previousAddress != address(0)) {
            --_registeredRefcount[previousAddress];
        }
        ++_registeredRefcount[addr];

        _addresses[key] = addr;
        emit AddressUpdated(key, addr);
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function remove(bytes32 key) external override onlyOwner {
        address previousAddress = _addresses[key];
        require(previousAddress != address(0), KeyNotRegistered());

        --_registeredRefcount[previousAddress];
        delete _addresses[key];
        // A codehash declared for a key nothing resolves any more describes nothing; leaving it
        // would make a later re-registration under this key start out with a stale claim.
        delete _expectedCodehash[key];

        emit AddressRemoved(key, previousAddress);
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function isRegisteredAddress(address addr) external view override returns (bool registered) {
        return addr != address(0) && _registeredRefcount[addr] > 0;
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function tldNode() external view override returns (bytes32 node) {
        return _tldNode;
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function tld() external view override returns (string memory suffix) {
        return _tld;
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function protocolVersion() external view override returns (string memory semver) {
        return _protocolVersion;
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function setProtocolVersion(string calldata semver) external override onlyOwner {
        bytes calldata raw = bytes(semver);
        require(raw.length != 0 && raw[0] >= "0" && raw[0] <= "9", InvalidProtocolVersion());
        for (uint256 i = 1; i < raw.length; ++i) {
            bytes1 char = raw[i];
            bool allowed = (char >= "0" && char <= "9") || (char >= "a" && char <= "z")
                || (char >= "A" && char <= "Z") || char == "." || char == "-";
            require(allowed, InvalidProtocolVersion());
        }

        _protocolVersion = semver;
        emit ProtocolVersionSet(semver);
    }

    /// @notice Returns the declared release, mirroring `protocolVersion` under the historical
    ///         `version()` selector every dotNS contract exposes.
    /// @dev Sibling contracts mirror the same stored value by reading it from here, so
    ///      `version()` answers identically network-wide; this contract is where the value
    ///      lives, so it reads its own storage.
    /// @return versionString Declared release as bare semver, empty when never declared.
    function version() external view virtual returns (string memory versionString) {
        versionString = _protocolVersion;
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function expectedCodehash(bytes32 key) external view override returns (bytes32 codehash) {
        return _expectedCodehash[key];
    }

    /// @inheritdoc IDotnsProtocolRegistryOld
    function setExpectedCodehash(bytes32 key, bytes32 codehash) external override onlyOwner {
        require(_addresses[key] != address(0), KeyNotRegistered());

        _expectedCodehash[key] = codehash;
        emit ExpectedCodehashSet(key, codehash);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
