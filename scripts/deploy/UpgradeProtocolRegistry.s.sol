// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @title UpgradeProtocolRegistry
/// @notice Upgrades the `DotnsProtocolRegistry` proxy to this build and records the keys it
///         already holds in its key listing.
/// @dev The registry goes after every follower: it holds the bootstrap owner all of them read,
///      and its `renounceOwnership` walks the key listing this step fills. The swap runs
///      `initializeKeys()` in the same transaction, which lists every known key that is set. It
///      is guarded by `reinitializer(2)`, so it is passed only while the proxy's initialised
///      version is below two. A proxy that already runs this build is skipped.
/// @custom:security-contact admin@parity.io
contract UpgradeProtocolRegistry is CampaignUpgrade {
    /// @notice Upgrades the protocol registry as `msg.sender`.
    function run() external {
        _run(msg.sender);
    }

    /// @notice Resolves the manifest and upgrades the protocol registry under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _run(address owner) internal {
        vm.label(owner, "OWNER");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        address protocolRegistry = _requireCampaign(owner);
        _upgradeProtocolRegistry(owner, protocolRegistry);

        console.log("=== UpgradeProtocolRegistry complete ===");
    }

    /// @notice Upgrades `protocolRegistry` under `owner` and checks its key listing.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param protocolRegistry Protocol registry proxy read from the manifest.
    function _upgradeProtocolRegistry(address owner, address protocolRegistry) internal {
        bytes memory upgradeCall;
        if (_initializedVersion(protocolRegistry) < REINITIALIZED_VERSION) {
            upgradeCall = abi.encodeCall(IDotnsProtocolRegistry.initializeKeys, ());
        }
        _upgradeProxy(owner, "DotnsProtocolRegistry", upgradeCall);

        _requireEveryKeyListed(IDotnsProtocolRegistry(protocolRegistry));
    }

    /// @notice Reverts unless the key listing holds every known key that is set.
    /// @param registry Upgraded protocol registry.
    function _requireEveryKeyListed(IDotnsProtocolRegistry registry) internal view {
        bytes32[] memory known = DotnsConstants.registryKeys();
        bytes32[] memory listed = registry.keys();
        for (uint256 i; i < known.length; ++i) {
            if (registry.get(known[i]) == address(0)) continue;
            bool found;
            for (uint256 k; k < listed.length && !found; ++k) {
                found = listed[k] == known[i];
            }
            require(found, "UpgradeProtocolRegistry: a key that is set is not listed");
        }
        console.log("  keys listed", listed.length);
    }
}
