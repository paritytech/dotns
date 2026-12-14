// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";
import {IDotnsCostModelRegistry} from "../../contracts/pop/IDotnsCostModelRegistry.sol";
import {IDotnsPricing} from "../../contracts/pop/IDotnsPricing.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @title MigrateCostModelRegistry
/// @notice Deploys this build's `DotnsCostModelRegistry`, registers in it every pricing model the
///         deployed one serves, and points the `COST_MODEL` key at it.
/// @dev The cost model registry is not upgradeable, and this build's reads its owner from the
///      protocol registry, so it replaces the deployed one. The deployed one keeps an owner of
///      its own, and `DotnsProtocolRegistry.renounceOwnership` reverts while it sits under the
///      key.
///
///      The new registry is deployed with CREATE3 at the second salt version of its label,
///      because the first is the address the deployed one holds. A registry keys each model by
///      the model's own `version()` and keeps no list of them, so the models to carry over are
///      named here by manifest label: `DotnsFlatPricing`, the only model Paseo's registry has
///      registered, which the fork suite checks against the registry's log. They are registered
///      in ascending version order, and the current version is then set to the one the deployed
///      registry serves. The run reverts unless the two registries serve the same current model
///      and price the probe lengths identically.
///
///      Every leg is skipped once done: the deployment adopts the registry already at its
///      address, a model already registered is left alone, and the key is written only while it
///      points elsewhere. The manifest then records the new registry under
///      `DotnsCostModelRegistry` and the replaced one under `DotnsCostModelRegistryLegacy`. The
///      run needs this build of the protocol registry behind the proxy, so it goes after
///      @custom:contract UpgradeProtocolRegistry.
/// @custom:security-contact admin@parity.io
contract MigrateCostModelRegistry is CampaignUpgrade {
    /// @notice Manifest label of the cost model registry the `COST_MODEL` key points at.
    string internal constant LABEL = "DotnsCostModelRegistry";

    /// @notice Manifest label the replaced cost model registry is kept under.
    string internal constant LEGACY_LABEL = "DotnsCostModelRegistryLegacy";

    /// @notice Artefact of this build's cost model registry.
    string internal constant ARTEFACT = "DotnsCostModelRegistry.sol:DotnsCostModelRegistry";

    /// @notice Longest base name length the two registries are compared at.
    uint256 internal constant MAX_PROBE_LENGTH = 16;

    /// @notice Migrates the cost model registry as `msg.sender`.
    function run() external {
        _run(msg.sender);
    }

    /// @notice Resolves the manifest, migrates the cost model registry under `owner` and writes
    ///         the manifest.
    /// @param owner Bootstrap owner, which broadcasts.
    function _run(address owner) internal {
        vm.label(owner, "OWNER");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        address protocolRegistry = _requireCampaign(owner);
        _migrate(owner, protocolRegistry);
        saveDeployments();

        console.log("=== MigrateCostModelRegistry complete ===");
    }

    /// @notice Deploys, fills and wires the new cost model registry under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param protocolRegistry Protocol registry proxy read from the manifest.
    /// @return current Cost model registry the `COST_MODEL` key points at after the run.
    function _migrate(address owner, address protocolRegistry) internal returns (address current) {
        require(
            _runsThisBuild(
                _implementationOf(protocolRegistry),
                "DotnsProtocolRegistry.sol:DotnsProtocolRegistry"
            ),
            "MigrateCostModelRegistry: upgrade the protocol registry first"
        );

        bytes32 salt =
            keccak256(abi.encodePacked(CREATE3_SALT_NAMESPACE, ":", LABEL, ":contract:2"));
        address legacy = _legacyRegistry(_create3Factory().predict(salt));
        current = _deploy(owner, protocolRegistry, salt);

        _copyModels(owner, IDotnsCostModelRegistry(legacy), IDotnsCostModelRegistry(current));
        _requireSamePrices(IDotnsCostModelRegistry(legacy), IDotnsCostModelRegistry(current));

        IDotnsProtocolRegistry registry = IDotnsProtocolRegistry(protocolRegistry);
        if (registry.get(DotnsConstants.COST_MODEL) != current) {
            vm.broadcast(owner);
            registry.set(DotnsConstants.COST_MODEL, current);
        }
        require(
            registry.get(DotnsConstants.COST_MODEL) == current,
            "MigrateCostModelRegistry: the key did not move"
        );

        logDeployment(LEGACY_LABEL, legacy);
        console.log("  cost model registry", current);
        console.log("  replaced", legacy);
    }

    /// @notice The cost model registry being replaced.
    /// @dev It sits under the main label until a manifest written by this step is committed,
    ///      and under the legacy label afterwards.
    /// @param replacement Address this step deploys the new registry at.
    /// @return legacy Address of the deployed registry with an owner of its own.
    function _legacyRegistry(address replacement) internal view returns (address legacy) {
        legacy = _readAddress(LABEL);
        if (legacy == replacement) legacy = _readAddress(LEGACY_LABEL);
    }

    /// @notice Deploys this build's cost model registry, or adopts it when already deployed.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param protocolRegistry Protocol registry the new registry reads its owner from.
    /// @param salt CREATE3 salt of the new registry.
    /// @return deployed Address of the new cost model registry.
    function _deploy(
        address owner,
        address protocolRegistry,
        bytes32 salt
    )
        internal
        returns (address deployed)
    {
        deployed =
            _broadcastDeployCreate3(owner, ARTEFACT, abi.encode(protocolRegistry), LABEL, salt);

        require(
            address(IDotnsCostModelRegistryBinding(deployed).protocolRegistry())
                == protocolRegistry,
            "MigrateCostModelRegistry: bound to a foreign protocol registry"
        );
    }

    /// @notice Registers in `current` every model `legacy` serves, then sets the same current
    ///         version.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param legacy Registry being replaced.
    /// @param current Registry being filled.
    function _copyModels(
        address owner,
        IDotnsCostModelRegistry legacy,
        IDotnsCostModelRegistry current
    )
        internal
    {
        uint256 live = legacy.currentVersion();
        string[] memory labels = _pricingModelLabels();

        uint256 previous;
        for (uint256 i; i < labels.length; ++i) {
            IDotnsPricing model = IDotnsPricing(_readAddress(labels[i]));
            uint256 version = model.version();
            require(version > previous, "MigrateCostModelRegistry: models out of version order");
            previous = version;
            require(
                legacy.modelOf(version) == model,
                "MigrateCostModelRegistry: the deployed registry does not serve a listed model"
            );
            if (address(current.modelOf(version)) == address(0)) {
                vm.broadcast(owner);
                current.register(model);
            }
            require(current.modelOf(version) == model, "MigrateCostModelRegistry: model mismatch");
        }
        if (current.currentVersion() != live) {
            vm.broadcast(owner);
            current.setCurrentVersion(live);
        }
        require(
            current.currentVersion() == live, "MigrateCostModelRegistry: current version mismatch"
        );
    }

    /// @notice Manifest labels of the pricing models the deployed registry serves, in ascending
    ///         version order.
    /// @return labels Labels of the models to register in the new registry.
    function _pricingModelLabels() internal pure returns (string[] memory labels) {
        labels = new string[](1);
        labels[0] = "DotnsFlatPricing";
    }

    /// @notice Reverts unless both registries serve the same model and the same prices.
    /// @param legacy Registry being replaced.
    /// @param current Registry that replaces it.
    function _requireSamePrices(
        IDotnsCostModelRegistry legacy,
        IDotnsCostModelRegistry current
    )
        internal
        view
    {
        require(
            legacy.current() == current.current(), "MigrateCostModelRegistry: current model differs"
        );
        for (uint256 length = 1; length <= MAX_PROBE_LENGTH; ++length) {
            require(
                legacy.priceForBaseLength(length) == current.priceForBaseLength(length),
                "MigrateCostModelRegistry: price differs"
            );
        }
    }
}

/// @notice The binding a cost model registry of this build reports.
interface IDotnsCostModelRegistryBinding {
    /// @notice Protocol registry the cost model registry reads its owner from.
    /// @return registry Protocol registry fixed at construction.
    function protocolRegistry() external view returns (IDotnsProtocolRegistry registry);
}
