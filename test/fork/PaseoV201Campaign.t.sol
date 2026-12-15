// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {Vm} from "forge-std/Vm.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import {BasePopFork} from "./BasePopFork.t.sol";
import {UpgradeFollowers} from "../../scripts/deploy/UpgradeFollowers.s.sol";
import {UpgradeStoreBeacons} from "../../scripts/deploy/UpgradeStoreBeacons.s.sol";
import {UpgradeProtocolRegistry} from "../../scripts/deploy/UpgradeProtocolRegistry.s.sol";
import {MigrateCostModelRegistry} from "../../scripts/deploy/MigrateCostModelRegistry.s.sol";
import {RenounceBootstrapOwner} from "../../scripts/deploy/RenounceBootstrapOwner.s.sol";
import {RollbackProxy} from "../../scripts/deploy/RollbackProxy.s.sol";
import {DeclareRelease} from "../../scripts/deploy/DeclareRelease.s.sol";
import {IDotnsCostModelRegistry} from "../../contracts/pop/IDotnsCostModelRegistry.sol";
import {IDotnsNameEscrow} from "../../contracts/escrow/IDotnsNameEscrow.sol";
import {IDotnsPopController} from "../../contracts/registrars/IDotnsPopController.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {IDotnsRegistry} from "../../contracts/registry/IDotnsRegistry.sol";
import {ILabelStore} from "../../contracts/store/ILabelStore.sol";
import {IStoreFactory} from "../../contracts/store/IStoreFactory.sol";
import {DotnsNameWhitelist} from "../../contracts/whitelist/DotnsNameWhitelist.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @notice Exposes @custom:contract UpgradeFollowers to a fork test.
contract UpgradeFollowersHarness is UpgradeFollowers {
    /// @notice Runs the step under `owner`.
    /// @param owner Bootstrap owner.
    function runAs(address owner) external {
        _run(owner);
    }
}

/// @notice Exposes @custom:contract UpgradeStoreBeacons to a fork test.
contract UpgradeStoreBeaconsHarness is UpgradeStoreBeacons {
    /// @notice Runs the step under `owner`.
    /// @param owner Bootstrap owner.
    function runAs(address owner) external {
        _run(owner);
    }
}

/// @notice Exposes @custom:contract UpgradeProtocolRegistry to a fork test.
contract UpgradeProtocolRegistryHarness is UpgradeProtocolRegistry {
    /// @notice Runs the step under `owner`.
    /// @param owner Bootstrap owner.
    function runAs(address owner) external {
        _run(owner);
    }
}

/// @notice Exposes @custom:contract MigrateCostModelRegistry to a fork test, without the manifest
///         write.
contract MigrateCostModelRegistryHarness is MigrateCostModelRegistry {
    /// @notice Migrates under `owner` and leaves the manifest on disk as it is.
    /// @param owner Bootstrap owner.
    /// @return current Cost model registry the key points at afterwards.
    function migrateAs(address owner) external returns (address current) {
        initDeployment(networkFolder(), vm.toString(block.chainid));
        current = _migrate(owner, _requireCampaign(owner));
    }
}

/// @notice Exposes @custom:contract DeclareRelease to a fork test.
contract DeclareReleaseHarness is DeclareRelease {
    /// @notice Declares under `owner`.
    /// @param owner Bootstrap owner.
    function declareAs(address owner) external {
        _declare(owner);
    }

    /// @dev The migrated cost model registry is read from its key, because the fork test does
    ///      not write the manifest the step would.
    /// @inheritdoc DeclareRelease
    function _manifestAddresses() internal view override returns (Addresses memory addr) {
        addr = _loadAddresses();
        addr.costModelRegistry =
            IDotnsProtocolRegistry(addr.protocolRegistry).get(DotnsConstants.COST_MODEL);
    }
}

/// @notice Exposes @custom:contract RenounceBootstrapOwner to a fork test.
contract RenounceBootstrapOwnerHarness is RenounceBootstrapOwner {
    /// @notice Replaced cost model registry, which the fork test's manifest does not record.
    address internal immutable LEGACY_COST_MODEL;

    /// @param legacyCostModel Replaced cost model registry.
    constructor(address legacyCostModel) {
        LEGACY_COST_MODEL = legacyCostModel;
    }

    /// @notice Renounces under `owner`.
    /// @param owner Bootstrap owner.
    function runAs(address owner) external {
        _run(owner);
    }

    /// @inheritdoc RenounceBootstrapOwner
    function _legacyAddress(string memory label) internal view override returns (address legacy) {
        if (keccak256(bytes(label)) == keccak256(bytes(LEGACY_COST_MODEL_LABEL))) {
            return LEGACY_COST_MODEL;
        }
        return super._legacyAddress(label);
    }
}

/// @notice Exposes @custom:contract RollbackProxy to a fork test.
contract RollbackProxyHarness is RollbackProxy {
    /// @notice Rolls `label` back under `owner`.
    /// @param owner Bootstrap owner.
    /// @param label Manifest label of the proxy.
    function runAs(address owner, string memory label) external {
        _run(owner, label);
    }

    /// @notice The implementation `label` ran before the campaign.
    /// @param label Manifest label of the proxy.
    /// @return previous Previous implementation address.
    function previous(string memory label) external pure returns (address) {
        return _previousImplementation(label);
    }
}

/// @title PaseoV201CampaignForkTest
/// @notice Runs the v2.0.1 campaign against a fork of Paseo Asset Hub Next, step by step and in
///         order, and checks what the deployment holds and does afterwards.
/// @custom:security-contact admin@parity.io
contract PaseoV201CampaignForkTest is BasePopFork {
    /// @notice Release the deployment declares before the campaign.
    string internal constant PREVIOUS_TAG = "1.1.0";

    /// @notice Release the campaign declares.
    string internal constant RELEASE_TAG = "2.0.1";

    /// @notice Labels read from each end of a legacy store's list.
    uint256 internal constant LABEL_WINDOW = 16;

    /// @notice Bootstrap owner of the deployment.
    address internal owner;

    /// @notice Protocol registry of the deployment.
    IDotnsProtocolRegistry internal registry;

    /// @notice Name registry of the deployment.
    IDotnsRegistry internal names;

    /// @notice DotnsPopController proxy.
    address internal controller;

    function setUp() public override {
        super.setUp();
        vm.setEnv("DOTNS_RELEASE_TAG", RELEASE_TAG);
        vm.setEnv("DOTNS_TLD", "paseo");
        registry = IDotnsProtocolRegistry(_live("DotnsProtocolRegistry"));
        names = IDotnsRegistry(_live("DotnsRegistry"));
        controller = _live("DotnsPopController");
        owner = _ownerOf(address(registry));
    }

    function test_campaign_ends_on_a_verified_release_governed_by_root() public {
        assertEq(registry.protocolVersion(), PREVIOUS_TAG, "starts on 1.1.0");
        address legacyCostModel = _live("DotnsCostModelRegistry");
        uint256 userStores = IStoreFactory(_live("StoreFactory")).getUserStoreCount();
        uint256 labelStores = IStoreFactory(_live("StoreFactory")).getLabelStoreCount();
        uint64 reservationDuration = IDotnsPopController(controller).reservationDuration();

        _upgradeEverything();
        address costModel = new MigrateCostModelRegistryHarness().migrateAs(owner);
        new DeclareReleaseHarness().declareAs(owner);

        assertEq(registry.protocolVersion(), RELEASE_TAG, "declares 2.0.1");
        assertEq(registry.get(DotnsConstants.COST_MODEL), costModel, "the key follows");
        assertTrue(costModel != legacyCostModel, "a new cost model registry");
        assertEq(
            address(IDotnsCostModelRegistry(costModel).current()),
            address(IDotnsCostModelRegistry(legacyCostModel).current()),
            "the same pricing model"
        );
        assertEq(
            IStoreFactory(_live("StoreFactory")).getUserStoreCount(), userStores, "user stores"
        );
        assertEq(
            IStoreFactory(_live("StoreFactory")).getLabelStoreCount(), labelStores, "label stores"
        );
        assertEq(
            IDotnsPopController(controller).reservationDuration(),
            reservationDuration,
            "reservation duration"
        );
        assertEq(_ownerOf(controller), owner, "the bootstrap owner still governs");

        _lowerWhitelistCapsAsRoot();
        vm.clearMockedCalls();
        new RenounceBootstrapOwnerHarness(legacyCostModel).runAs(owner);

        string[13] memory proxies = _proxies();
        for (uint256 i; i < proxies.length; ++i) {
            assertEq(_ownerOf(_live(proxies[i])), address(0), proxies[i]);
        }
        assertEq(_ownerOf(costModel), address(0), "cost model registry");
        assertEq(_ownerOf(legacyCostModel), address(0), "replaced cost model registry");
        assertEq(_ownerOf(_live("StoreFactoryLegacy")), address(0), "legacy store factory");

        address implementation = _implementationOf(controller);
        vm.prank(owner);
        vm.expectRevert();
        UUPSUpgradeable(controller).upgradeToAndCall(implementation, "");

        bytes32 personhoodNode = _issueLinkedPair(controller);
        assertEq(names.owner(personhoodNode), popUser, "issuance works end to end");
        UUPSUpgradeable(controller).upgradeToAndCall(implementation, "");
    }

    function test_legacy_label_stores_keep_their_state() public {
        IStoreFactory legacy = IStoreFactory(_live("StoreFactoryLegacy"));
        address[] memory stores = legacy.getLabelStores(0, legacy.getLabelStoreCount());
        assertGt(stores.length, 0, "legacy stores exist");
        address[] memory owners = new address[](stores.length);
        bytes32[] memory lists = new bytes32[](stores.length);
        for (uint256 i; i < stores.length; ++i) {
            owners[i] = ILabelStore(stores[i]).owner();
            lists[i] = _labelsDigest(stores[i]);
        }
        address previous = UpgradeableBeacon(legacy.labelStoreBeacon()).implementation();

        new UpgradeFollowersHarness().runAs(owner);
        new UpgradeStoreBeaconsHarness().runAs(owner);

        assertTrue(
            UpgradeableBeacon(legacy.labelStoreBeacon()).implementation() != previous,
            "the legacy beacon moved"
        );
        assertEq(
            UpgradeableBeacon(legacy.labelStoreBeacon()).implementation(),
            UpgradeableBeacon(IStoreFactory(_live("StoreFactory")).labelStoreBeacon())
                .implementation(),
            "both label beacons serve one implementation"
        );
        for (uint256 i; i < stores.length; ++i) {
            assertEq(ILabelStore(stores[i]).owner(), owners[i], "owner");
            assertEq(ILabelStore(stores[i]).protocolRegistry(), address(registry), "registry");
            assertEq(_labelsDigest(stores[i]), lists[i], "labels");
        }
    }

    function test_escrow_custody_is_cleared_with_the_upgrade() public {
        IDotnsNameEscrow escrow = IDotnsNameEscrow(_live("DotnsNameEscrow"));
        uint256 released = escrow.releasedTokenCount();
        assertGt(released, 0, "the escrow holds released names");

        new UpgradeFollowersHarness().runAs(owner);

        assertEq(escrow.releasedTokenCount(), released, "the released names stay listed");
        assertEq(_ownerOf(address(escrow)), owner, "the owner is read from the registry");
    }

    function test_upgrade_steps_rerun_as_no_ops() public {
        _upgradeEverything();
        address costModel = new MigrateCostModelRegistryHarness().migrateAs(owner);

        vm.recordLogs();
        _upgradeEverything();
        assertEq(new MigrateCostModelRegistryHarness().migrateAs(owner), costModel, "same registry");
        assertEq(vm.getRecordedLogs().length, 0, "a rerun emits nothing");
    }

    function test_cost_model_migration_carries_every_registered_model() public {
        address legacyCostModel = _live("DotnsCostModelRegistry");
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("CostModelRegistered(uint256,address)");
        uint256 campaignFork = vm.activeFork();
        vm.createSelectFork(_historyUrl());
        Vm.EthGetLogs[] memory registrations =
            vm.eth_getLogs(0, block.number, legacyCostModel, topics);
        vm.selectFork(campaignFork);
        assertEq(registrations.length, 1, "models the deployed registry registered");
        assertEq(
            address(uint160(uint256(registrations[0].topics[2]))),
            _live("DotnsFlatPricing"),
            "the registered model"
        );

        _upgradeEverything();
        address costModel = new MigrateCostModelRegistryHarness().migrateAs(owner);

        uint256 version = uint256(registrations[0].topics[1]);
        assertEq(IDotnsCostModelRegistry(costModel).currentVersion(), version, "current version");
        assertEq(
            address(IDotnsCostModelRegistry(costModel).modelOf(version)),
            _live("DotnsFlatPricing"),
            "model"
        );
    }

    function test_beacons_and_cost_model_wait_for_their_predecessors() public {
        UpgradeStoreBeaconsHarness beacons = new UpgradeStoreBeaconsHarness();
        vm.expectRevert(bytes("UpgradeStoreBeacons: upgrade StoreFactory first"));
        beacons.runAs(owner);

        MigrateCostModelRegistryHarness migration = new MigrateCostModelRegistryHarness();
        vm.expectRevert(bytes("MigrateCostModelRegistry: upgrade the protocol registry first"));
        migration.migrateAs(owner);
    }

    function test_renounce_waits_for_the_declaration_and_for_root() public {
        _upgradeEverything();
        address legacyCostModel = _live("DotnsCostModelRegistry");
        new MigrateCostModelRegistryHarness().migrateAs(owner);
        RenounceBootstrapOwnerHarness renounce = new RenounceBootstrapOwnerHarness(legacyCostModel);

        vm.expectRevert(bytes("RenounceBootstrapOwner: run DeclareRelease first"));
        renounce.runAs(owner);

        new DeclareReleaseHarness().declareAs(owner);
        vm.expectRevert(bytes("RenounceBootstrapOwner: Root has not lowered the whitelist caps"));
        renounce.runAs(owner);
    }

    function test_every_proxy_rolls_back_to_the_implementation_it_ran() public {
        RollbackProxyHarness rollback = new RollbackProxyHarness();
        string[13] memory proxies = _proxies();
        for (uint256 i; i < proxies.length; ++i) {
            assertEq(
                _implementationOf(_live(proxies[i])),
                rollback.previous(proxies[i]),
                string.concat("recorded implementation of ", proxies[i])
            );
        }

        _upgradeEverything();
        for (uint256 i = proxies.length; i > 0; --i) {
            rollback.runAs(owner, proxies[i - 1]);
            assertEq(
                _implementationOf(_live(proxies[i - 1])),
                rollback.previous(proxies[i - 1]),
                string.concat("rolled back ", proxies[i - 1])
            );
        }
        assertEq(_ownerOf(controller), owner, "the owner survives the round trip");

        _upgradeEverything();
        assertEq(_ownerOf(controller), owner, "and a second upgrade");
    }

    /// @notice Runs the three upgrade steps in runbook order.
    /// @notice The endpoint that answers log queries over the network's whole history.
    /// @dev The adapter `fork-tests.sh` and CI start keeps receipts for its most recent blocks
    ///      only, so a log query from the first block goes to the hosted endpoint, which keeps
    ///      them all. `PASEO_HISTORY_RPC` overrides it.
    /// @return url Endpoint to query logs from.
    function _historyUrl() internal view returns (string memory url) {
        url = vm.envOr("PASEO_HISTORY_RPC", string("https://eth-rpc-paseo-next.polkadot.io"));
    }

    function _upgradeEverything() internal {
        new UpgradeFollowersHarness().runAs(owner);
        new UpgradeStoreBeaconsHarness().runAs(owner);
        new UpgradeProtocolRegistryHarness().runAs(owner);
    }

    /// @notice Sets the whitelist caps the way Root does after the upgrade.
    function _lowerWhitelistCapsAsRoot() internal {
        DotnsNameWhitelist whitelist = DotnsNameWhitelist(_live("DotnsNameWhitelist"));
        _mockRootOrigin();
        whitelist.setMaxClaimants(DotnsConstants.WHITELIST_DEFAULT_MAX_CLAIMANTS);
        whitelist.setMaxGrantBatch(DotnsConstants.WHITELIST_DEFAULT_MAX_GRANT_BATCH);
    }

    /// @notice Digest of a store's label count and of the labels at both ends of its list.
    /// @dev Every label read is one storage slot fetched from the fork, and the stores hold
    ///      thousands between them. A window at each end covers a short list whole and bounds
    ///      the fetches for a long one.
    /// @param store Label store to read.
    /// @return digest Hash over the count and the two windows.
    function _labelsDigest(address store) internal view returns (bytes32 digest) {
        uint256 count = ILabelStore(store).getLabelCount();
        digest = keccak256(abi.encode(count, ILabelStore(store).getLabels(0, LABEL_WINDOW)));
        if (count > LABEL_WINDOW) {
            uint256 tail = count - LABEL_WINDOW < LABEL_WINDOW ? LABEL_WINDOW : count - LABEL_WINDOW;
            digest = keccak256(abi.encode(digest, ILabelStore(store).getLabels(tail, LABEL_WINDOW)));
        }
    }

    /// @notice Manifest labels of the proxies the campaign upgrades, in upgrade order.
    /// @return labels The twelve followers, then the protocol registry.
    function _proxies() internal pure returns (string[13] memory labels) {
        labels = [
            "DotnsRegistry",
            "DotnsResolver",
            "DotnsContentResolver",
            "DotnsReverseResolver",
            "DotnsPopResolver",
            "StoreFactory",
            "PopRules",
            "DotnsNameWhitelist",
            "DotnsRegistrar",
            "DotnsNameEscrow",
            "DotnsRegistrarController",
            "DotnsPopController",
            "DotnsProtocolRegistry"
        ];
    }
}
