// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {Options} from "openzeppelin-foundry-upgrades/Options.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";
import {IStoreFactory} from "../../contracts/store/IStoreFactory.sol";
import {LabelStore} from "../../contracts/store/LabelStore.sol";
import {UserStore} from "../../contracts/store/UserStore.sol";

/// @title UpgradeStoreBeacons
/// @notice Points every store beacon of the deployment at this build's `LabelStore` and
///         `UserStore`: the two beacons of `StoreFactory`, and the two of `StoreFactoryLegacy`.
/// @dev One implementation of each store is deployed and shared by both factories. Each factory
///      owns its beacons and moves them through `upgradeLabelStoreImplementation` and
///      `upgradeUserStoreImplementation`, which the bootstrap owner calls on `StoreFactory` and
///      the factory's own owner on `StoreFactoryLegacy`. On Paseo Asset Hub Next both are the
///      broadcaster.
///
///      The label stores that follow the legacy beacon were deployed by `StoreFactoryLegacy`,
///      with the same storage as today's and bound to this deployment's protocol registry. Its
///      user store beacon has no store behind it.
///
///      The layout diff against `LabelStoreOld` and `UserStoreOld` runs before anything is
///      broadcast. A beacon whose implementation already runs this build is left alone, and an
///      implementation is deployed only when a beacon needs it, so a run that died part way is
///      finished by running it again. `StoreFactory` must run this build first, so the
///      beacons move through this build's checks.
/// @custom:security-contact admin@parity.io
contract UpgradeStoreBeacons is CampaignUpgrade {
    /// @notice Artefact of this build's label store.
    string internal constant LABEL_STORE = "LabelStore.sol:LabelStore";

    /// @notice Artefact of this build's user store.
    string internal constant USER_STORE = "UserStore.sol:UserStore";

    /// @notice Upgrades the store beacons as `msg.sender`.
    function run() external {
        _run(msg.sender);
    }

    /// @notice Resolves the manifest and upgrades the store beacons under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _run(address owner) internal {
        vm.label(owner, "OWNER");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        _requireCampaign(owner);
        require(
            _runsThisBuild(
                _implementationOf(_readAddress("StoreFactory")), "StoreFactory.sol:StoreFactory"
            ),
            "UpgradeStoreBeacons: upgrade StoreFactory first"
        );
        _upgradeBeacons(owner);

        console.log("=== UpgradeStoreBeacons complete ===");
    }

    /// @notice Validates both store layouts, then moves the four beacons under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _upgradeBeacons(address owner) internal {
        Options memory opts;
        opts.referenceContract = "LabelStoreOld.sol:LabelStoreOld";
        Upgrades.validateUpgrade(LABEL_STORE, opts);
        opts.referenceContract = "UserStoreOld.sol:UserStoreOld";
        Upgrades.validateUpgrade(USER_STORE, opts);

        address[2] memory factories =
            [_readAddress("StoreFactory"), _readAddress("StoreFactoryLegacy")];
        address labelStore;
        address userStore;
        for (uint256 i; i < factories.length; ++i) {
            IStoreFactory factory = IStoreFactory(factories[i]);
            require(
                OwnableUpgradeable(address(factory)).owner() == owner,
                "UpgradeStoreBeacons: broadcaster does not own a store factory"
            );

            address labelBeacon = factory.labelStoreBeacon();
            if (!_runsBuildOf(_beaconTarget(labelBeacon), vm.getDeployedCode(LABEL_STORE))) {
                if (labelStore == address(0)) {
                    vm.broadcast(owner);
                    labelStore = address(new LabelStore());
                }
                vm.broadcast(owner);
                factory.upgradeLabelStoreImplementation(labelStore);
                console.log("  label store beacon", labelBeacon, labelStore);
            }

            address userBeacon = factory.userStoreBeacon();
            if (!_runsBuildOf(_beaconTarget(userBeacon), vm.getDeployedCode(USER_STORE))) {
                if (userStore == address(0)) {
                    vm.broadcast(owner);
                    userStore = address(new UserStore());
                }
                vm.broadcast(owner);
                factory.upgradeUserStoreImplementation(userStore);
                console.log("  user store beacon", userBeacon, userStore);
            }

            require(
                _runsBuildOf(_beaconTarget(labelBeacon), vm.getDeployedCode(LABEL_STORE))
                    && _runsBuildOf(_beaconTarget(userBeacon), vm.getDeployedCode(USER_STORE)),
                "UpgradeStoreBeacons: a beacon did not move"
            );
        }
    }

    /// @notice The implementation a beacon serves.
    /// @param beacon Store beacon to read.
    /// @return implementation Address every store behind the beacon delegates to.
    function _beaconTarget(address beacon) internal view returns (address implementation) {
        implementation = UpgradeableBeacon(beacon).implementation();
    }
}
