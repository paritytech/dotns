// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {DotnsNameWhitelist} from "../../contracts/whitelist/DotnsNameWhitelist.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @title RenounceBootstrapOwner
/// @notice Gives up the bootstrap owner's powers over the whole deployment, which leaves Root as
///         its only governance. Irreversible.
/// @dev One call, `DotnsProtocolRegistry.renounceOwnership`, ends the bootstrap everywhere: every
///      other contract reads its owner from the protocol registry. The registry reverts while a
///      contract under one of its keys still answers an owner of its own.
///
///      After this step no account can upgrade, roll back or configure anything, so it refuses
///      to run until the campaign is complete and Root is known to work:
///
///      - the registry declares the release named in `DOTNS_RELEASE_TAG`, which
///        @custom:contract DeclareRelease writes only after verifying the deployment;
///      - the whitelist caps sit within this build's limits. The stored values exceed them
///        until they are lowered, and the bootstrap owner cannot lower them: only Root passes
///        that gate while no maintainer is set. Values within the limits therefore show that a
///        Root call reached a proxy of this deployment and passed.
///
///      Two contracts outside the registry's keys keep an owner of their own, and their
///      ownership is renounced first, so the broadcaster holds no power there either: the cost
///      model registry this campaign replaced, which nothing reads any more, and
///      `StoreFactoryLegacy`, which owns the beacons the oldest label stores follow. With no
///      owner, those beacons stay on the implementation they serve, for good: no account, Root
///      included, can move them again. A deployment whose owner is already renounced broadcasts
///      nothing.
/// @custom:security-contact admin@parity.io
contract RenounceBootstrapOwner is CampaignUpgrade {
    /// @notice Manifest label the replaced cost model registry is kept under.
    string internal constant LEGACY_COST_MODEL_LABEL = "DotnsCostModelRegistryLegacy";

    /// @notice Manifest label of the store factory that owns the legacy store beacons.
    string internal constant LEGACY_STORE_FACTORY_LABEL = "StoreFactoryLegacy";

    /// @notice Renounces the bootstrap owner as `msg.sender`.
    function run() external {
        _run(msg.sender);
    }

    /// @notice Resolves the manifest and renounces the bootstrap owner held by `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _run(address owner) internal {
        vm.label(owner, "OWNER");
        require(block.chainid == PASEO_CHAIN_ID, "Campaign: Paseo Asset Hub Next only");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        address protocolRegistry = _readAddress("DotnsProtocolRegistry");
        if (OwnableUpgradeable(protocolRegistry).owner() == address(0)) {
            console.log("  the bootstrap owner is already renounced, skipping");
            return;
        }
        _requireCampaign(owner);
        _requireReleaseDeclared(IDotnsProtocolRegistry(protocolRegistry));
        _requireRootHasActed();

        _renounceLegacy(owner, LEGACY_COST_MODEL_LABEL);
        _renounceLegacy(owner, LEGACY_STORE_FACTORY_LABEL);

        vm.broadcast(owner);
        OwnableUpgradeable(protocolRegistry).renounceOwnership();

        _requireNoOwner(IDotnsProtocolRegistry(protocolRegistry));
        console.log("=== RenounceBootstrapOwner complete ===");
    }

    /// @notice Reverts unless the registry declares the release in `DOTNS_RELEASE_TAG`.
    /// @param registry Protocol registry of the deployment.
    function _requireReleaseDeclared(IDotnsProtocolRegistry registry) internal view {
        string memory releaseTag = vm.envString("DOTNS_RELEASE_TAG");
        require(
            keccak256(bytes(registry.protocolVersion())) == keccak256(bytes(releaseTag)),
            "RenounceBootstrapOwner: run DeclareRelease first"
        );
    }

    /// @notice Reverts unless the whitelist caps are within this build's limits.
    function _requireRootHasActed() internal view {
        DotnsNameWhitelist whitelist = DotnsNameWhitelist(_readAddress("DotnsNameWhitelist"));
        require(
            whitelist.maxClaimants() <= DotnsConstants.WHITELIST_MAX_CLAIMANTS_LIMIT
                && whitelist.maxGrantBatch() <= DotnsConstants.WHITELIST_MAX_GRANT_BATCH_LIMIT,
            "RenounceBootstrapOwner: Root has not lowered the whitelist caps"
        );
    }

    /// @notice Renounces the ownership of the legacy contract under `label` while `owner` holds
    ///         it.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param label Manifest label of a contract with an owner of its own.
    function _renounceLegacy(address owner, string memory label) internal {
        address legacy = _legacyAddress(label);
        address legacyOwner = OwnableUpgradeable(legacy).owner();
        if (legacyOwner == address(0)) return;
        require(
            legacyOwner == owner,
            string.concat("RenounceBootstrapOwner: another account owns ", label)
        );

        vm.broadcast(owner);
        OwnableUpgradeable(legacy).renounceOwnership();
        console.log("  renounced", label, legacy);
    }

    /// @notice The legacy contract recorded under `label`.
    /// @dev Read from the manifest on disk. A fork test that leaves the manifest unwritten
    ///      overrides it.
    /// @param label Manifest label of a legacy contract.
    /// @return legacy Address recorded under the label.
    function _legacyAddress(string memory label) internal view virtual returns (address legacy) {
        legacy = _readAddress(label);
    }

    /// @notice Reverts unless every contract under a registry key answers no owner.
    /// @param registry Protocol registry of the deployment.
    function _requireNoOwner(IDotnsProtocolRegistry registry) internal view {
        bytes32[] memory listed = registry.keys();
        for (uint256 i; i < listed.length; ++i) {
            address target = registry.get(listed[i]);
            (bool ok, bytes memory answer) =
                target.staticcall(abi.encodeCall(OwnableUpgradeable.owner, ()));
            if (!ok || answer.length != 32) continue;
            require(
                abi.decode(answer, (address)) == address(0),
                "RenounceBootstrapOwner: a contract still answers an owner"
            );
        }
        console.log("  no contract under a registry key answers an owner");
    }
}
