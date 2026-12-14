// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";
import {IDotnsNameEscrow} from "../../contracts/escrow/IDotnsNameEscrow.sol";
import {DotnsNameEscrow} from "../../contracts/escrow/DotnsNameEscrow.sol";
import {DotnsNameWhitelist} from "../../contracts/whitelist/DotnsNameWhitelist.sol";

/// @title UpgradeFollowers
/// @notice Upgrades every proxy that reads its owner from the protocol registry, twelve in all,
///         to this build. The protocol registry itself is upgraded by
///         @custom:contract UpgradeProtocolRegistry.
/// @dev The order puts a contract before the ones that call into it. `DotnsRegistry` goes before
///      `DotnsNameEscrow` for a reason the upgrade itself depends on: the escrow's upgrade call
///      clears the records of every name it holds through `DotnsRegistry.clear`, which only this
///      build of the registry has.
///
///      Two proxies run a call in the same transaction as their swap:
///      `DotnsNameWhitelist.initializeGrantExpiry`, which gives the grants that predate grant
///      expiry one full grant duration from the upgrade, and
///      `DotnsNameEscrow.clearCustodyOnUpgrade`, passed only while the escrow holds a released
///      name. Both are guarded by `reinitializer(2)`, so each is passed only while the proxy's
///      initialised version is below two.
///
///      Between the first swap and the last, the deployment runs a mix of both builds, and a call
///      that crosses from one to the other can revert. The run is one step so that window is as
///      short as the broadcasts allow. A proxy that already runs this build is skipped, so a run
///      that died part way is finished by running it again.
/// @custom:security-contact admin@parity.io
contract UpgradeFollowers is CampaignUpgrade {
    /// @notice Upgrades every follower proxy as `msg.sender`.
    function run() external {
        _run(msg.sender);
    }

    /// @notice Resolves the manifest and upgrades every follower proxy under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _run(address owner) internal {
        vm.label(owner, "OWNER");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        _requireCampaign(owner);
        _upgradeFollowers(owner);

        console.log("=== UpgradeFollowers complete ===");
    }

    /// @notice Upgrades the twelve follower proxies in order under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    function _upgradeFollowers(address owner) internal {
        _upgradeProxy(owner, "DotnsRegistry", "");
        _upgradeProxy(owner, "DotnsResolver", "");
        _upgradeProxy(owner, "DotnsContentResolver", "");
        _upgradeProxy(owner, "DotnsReverseResolver", "");
        _upgradeProxy(owner, "DotnsPopResolver", "");
        _upgradeProxy(owner, "StoreFactory", "");
        _upgradeProxy(owner, "PopRules", "");
        _upgradeProxy(owner, "DotnsNameWhitelist", _whitelistUpgradeCall());
        _upgradeProxy(owner, "DotnsRegistrar", "");
        _upgradeProxy(owner, "DotnsNameEscrow", _escrowUpgradeCall());
        _upgradeProxy(owner, "DotnsRegistrarController", "");
        _upgradeProxy(owner, "DotnsPopController", "");
    }

    /// @notice The call `DotnsNameWhitelist` runs with its swap.
    /// @return upgradeCall `initializeGrantExpiry()`, or empty once the proxy has run it.
    function _whitelistUpgradeCall() internal view returns (bytes memory upgradeCall) {
        if (_initializedVersion(_readAddress("DotnsNameWhitelist")) >= REINITIALIZED_VERSION) {
            return "";
        }
        return abi.encodeCall(DotnsNameWhitelist.initializeGrantExpiry, ());
    }

    /// @notice The call `DotnsNameEscrow` runs with its swap.
    /// @dev An escrow holding no released name needs no clearing and keeps its initialised
    ///      version, as the release describes.
    /// @return upgradeCall `clearCustodyOnUpgrade()`, or empty when there is nothing to clear or
    ///         the proxy has run it.
    function _escrowUpgradeCall() internal view returns (bytes memory upgradeCall) {
        address escrow = _readAddress("DotnsNameEscrow");
        if (_initializedVersion(escrow) >= REINITIALIZED_VERSION) return "";
        if (IDotnsNameEscrow(escrow).releasedTokenCount() == 0) return "";
        return abi.encodeCall(DotnsNameEscrow.clearCustodyOnUpgrade, ());
    }
}
