// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {Options} from "openzeppelin-foundry-upgrades/Options.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {BaseDeployer} from "./BaseDeployer.s.sol";

/// @title CampaignUpgrade
/// @notice Shared body of the steps that upgrade Paseo Asset Hub Next in place to this build:
///         one proxy swap that validates the storage layout against the proxy's `Old.sol`
///         snapshot, skips a proxy that already runs this build, and checks the result.
/// @dev Every step is broadcast by the bootstrap owner, the account that owns every proxy and the
///      protocol registry until it is renounced. A proxy upgraded to this build reads its owner
///      from the protocol registry it was initialised with, so `owner()` answering the same
///      account after the swap also shows that the proxy is bound to this deployment's registry.
/// @custom:security-contact admin@parity.io
abstract contract CampaignUpgrade is BaseDeployer {
    /// @notice Chain id of Paseo Asset Hub Next, the only network this campaign describes.
    uint256 internal constant PASEO_CHAIN_ID = 420420417;

    /// @notice ERC-7201 slot of OpenZeppelin's `Initializable` storage, whose low eight bytes hold
    ///         the initialised version.
    bytes32 internal constant INITIALIZABLE_SLOT =
        0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;

    /// @notice Initialised version a proxy holds once its upgrade call has run.
    uint64 internal constant REINITIALIZED_VERSION = 2;

    /// @notice Reverts unless the run targets Paseo Asset Hub Next and `owner` is the bootstrap
    ///         owner of the protocol registry.
    /// @param owner Broadcasting account.
    /// @return protocolRegistry Protocol registry proxy read from the manifest.
    function _requireCampaign(address owner) internal view returns (address protocolRegistry) {
        require(block.chainid == PASEO_CHAIN_ID, "Campaign: Paseo Asset Hub Next only");
        protocolRegistry = _readAddress("DotnsProtocolRegistry");
        require(
            OwnableUpgradeable(protocolRegistry).owner() == owner,
            "Campaign: broadcaster is not the bootstrap owner"
        );
    }

    /// @notice Upgrades the proxy recorded under `label` to this build of `name`.
    /// @dev The layout diff against `<name>Old` runs first with no override, so an incompatible
    ///      layout aborts before anything is broadcast. A proxy that already runs this build
    ///      broadcasts nothing, so a step that died part way is finished by running it again.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param label Manifest label of the proxy, which is also its contract name.
    /// @param upgradeCall Call the proxy runs in the same transaction as the swap, or empty.
    /// @return upgraded True when this run swapped the implementation.
    function _upgradeProxy(
        address owner,
        string memory label,
        bytes memory upgradeCall
    )
        internal
        returns (bool upgraded)
    {
        address proxy = _readAddress(label);
        string memory artefact = string.concat(label, ".sol:", label);

        Options memory opts;
        opts.referenceContract = string.concat(label, "Old.sol:", label, "Old");
        Upgrades.validateUpgrade(artefact, opts);

        if (_runsThisBuild(_implementationOf(proxy), artefact)) {
            console.log("  already runs this build, skipping", label);
            return false;
        }
        require(
            OwnableUpgradeable(proxy).owner() == owner,
            string.concat("Campaign: broadcaster does not own ", label)
        );

        vm.startBroadcast(owner);
        Upgrades.upgradeProxy(proxy, artefact, upgradeCall, opts);
        vm.stopBroadcast();

        require(
            _runsThisBuild(_implementationOf(proxy), artefact),
            string.concat("Campaign: implementation did not move for ", label)
        );
        require(
            OwnableUpgradeable(proxy).owner() == owner,
            string.concat("Campaign: owner changed across the upgrade of ", label)
        );
        console.log("  upgraded", label, proxy);
        return true;
    }

    /// @notice Whether `implementation` holds the runtime code this build produces for `artefact`.
    /// @dev Immutable ranges are zeroed on the deployed side, because `UUPSUpgradeable.__self`
    ///      holds the implementation's own address and `vm.getDeployedCode` reports it as zero.
    ///      The trailing compiler metadata is left out, so a retry from a later commit of the
    ///      same logic still recognises its own earlier deployment.
    /// @param implementation Address whose runtime code is compared.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @return matches True when the logic is this build's.
    function _runsThisBuild(
        address implementation,
        string memory artefact
    )
        internal
        view
        returns (bool matches)
    {
        bytes memory built = vm.getDeployedCode(artefact);
        bytes memory deployed = implementation.code;
        if (deployed.length != built.length || built.length < 2) return false;

        ImmutableRef[] memory refs = _immutableRanges(artefact);
        for (uint256 i; i < refs.length; ++i) {
            for (uint256 k; k < refs[i].len; ++k) {
                deployed[refs[i].start + k] = 0;
            }
        }

        uint256 metadataLength = (uint256(uint8(built[built.length - 2])) << 8)
            | uint256(uint8(built[built.length - 1]));
        if (metadataLength + 2 > built.length) return false;
        uint256 logicLength = built.length - 2 - metadataLength;
        bytes32 deployedLogic;
        bytes32 builtLogic;
        assembly ("memory-safe") {
            deployedLogic := keccak256(add(deployed, 0x20), logicLength)
            builtLogic := keccak256(add(built, 0x20), logicLength)
        }
        return deployedLogic == builtLogic;
    }

    /// @notice Reads the implementation behind an ERC-1967 proxy.
    /// @param proxy Proxy to read.
    /// @return implementation Current implementation address.
    function _implementationOf(address proxy) internal view returns (address implementation) {
        implementation = address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }

    /// @notice Reads the initialised version of a proxy.
    /// @dev A reinitialiser guarded by `reinitializer(2)` reverts once this reads two or more, so
    ///      a step passes its upgrade call only below that.
    /// @param proxy Proxy to read.
    /// @return version Initialised version held in the `Initializable` namespace.
    function _initializedVersion(address proxy) internal view returns (uint64 version) {
        version = uint64(uint256(vm.load(proxy, INITIALIZABLE_SLOT)));
    }
}
