// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";

import {CampaignUpgrade} from "./CampaignUpgrade.s.sol";

/// @title RollbackProxy
/// @notice Points one proxy back at the implementation it ran before this campaign. The proxy is
///         named by its manifest label in `ROLLBACK_PROXY`.
/// @dev The previous implementations are still deployed, so a rollback is one
///      `upgradeToAndCall` with no deployment and no call. The addresses are constants read from
///      the chain before the campaign, and the fork suite checks them against it.
///
///      The bootstrap owner broadcasts, so a rollback is possible only until it is renounced. A
///      rollback returns code and nothing else: the storage the upgrade calls wrote stays, which
///      the previous code never reads, and the records `DotnsNameEscrow.clearCustodyOnUpgrade`
///      cleared stay cleared. A proxy that has run its upgrade call keeps its initialised
///      version, and the upgrade steps skip that call when it is upgraded again.
///
///      A single rollback leaves the deployment on a mix of both builds. Roll the proxies back
///      in the reverse of the upgrade order, the protocol registry first. A proxy that already
///      runs its previous implementation broadcasts nothing.
/// @custom:security-contact admin@parity.io
contract RollbackProxy is CampaignUpgrade {
    /// @notice Rolls back the proxy named in `ROLLBACK_PROXY` as `msg.sender`.
    function run() external {
        _run(msg.sender, vm.envString("ROLLBACK_PROXY"));
    }

    /// @notice Resolves the manifest and rolls `label` back under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param label Manifest label of the proxy.
    function _run(address owner, string memory label) internal {
        vm.label(owner, "OWNER");

        initDeployment(networkFolder(), vm.toString(block.chainid));
        _requireCampaign(owner);
        _rollback(owner, label, _readAddress(label));

        console.log("=== RollbackProxy complete ===");
    }

    /// @notice Points `proxy` back at its previous implementation under `owner`.
    /// @param owner Bootstrap owner, which broadcasts.
    /// @param label Manifest label of the proxy.
    /// @param proxy Proxy address resolved from the manifest.
    function _rollback(address owner, string memory label, address proxy) internal {
        address previous = _previousImplementation(label);
        require(previous.code.length != 0, "RollbackProxy: previous implementation has no code");

        if (_implementationOf(proxy) == previous) {
            console.log("  already on the previous implementation, skipping", label);
            return;
        }
        require(
            OwnableUpgradeable(proxy).owner() == owner,
            "RollbackProxy: broadcaster is not the owner"
        );

        vm.broadcast(owner);
        UUPSUpgradeable(proxy).upgradeToAndCall(previous, "");

        require(_implementationOf(proxy) == previous, "RollbackProxy: implementation did not move");
        console.log("  rolled back", label, previous);
    }

    /// @notice The implementation `label` ran before the campaign.
    /// @param label Manifest label of the proxy.
    /// @return previous Previous implementation address.
    function _previousImplementation(string memory label) internal pure returns (address previous) {
        bytes32 key = keccak256(bytes(label));
        if (key == keccak256("DotnsRegistry")) return 0x059beA24d79f91581D61C346730E1E056e814A23;
        if (key == keccak256("DotnsResolver")) return 0xb1BDf6Ae3952228476E69d94F6256c377690f140;
        if (key == keccak256("DotnsContentResolver")) {
            return 0xd616268936dBB4962a3595A30fC1493dF8C25aD8;
        }
        if (key == keccak256("DotnsReverseResolver")) {
            return 0x44f966ffd89aF3fEf81f763BD3Bbdb59E7086251;
        }
        if (key == keccak256("DotnsPopResolver")) {
            return 0xeb29aDfdc9014B89fb1ecDF993aC06F5948344EF;
        }
        if (key == keccak256("StoreFactory")) return 0x82EDE029755d5B8D048dddA3b1DcBEFcdb28bAe1;
        if (key == keccak256("PopRules")) return 0xAd9D1d6cBb9DF2000c314d06D766952f60943Ac7;
        if (key == keccak256("DotnsNameWhitelist")) {
            return 0x1E839f32eDE9d63250455E5D2a1db4e760ada07d;
        }
        if (key == keccak256("DotnsRegistrar")) return 0xd3BD10342853C903fbFdE286B61F548ABBEfe5Ab;
        if (key == keccak256("DotnsNameEscrow")) return 0x0FBAaeB9DB7c210E90Fb33F60AAD8E33C9a7f8F3;
        if (key == keccak256("DotnsRegistrarController")) {
            return 0xa0e1FFaaD66142a72d6cde7352F3D0D2eFF0CDb9;
        }
        if (key == keccak256("DotnsPopController")) {
            return 0x698b60F3F9Da3a6F8796Ce396ceC22f761FDbA25;
        }
        if (key == keccak256("DotnsProtocolRegistry")) {
            return 0x1151570283ceb8320D7e0feA7caD33246F13a145;
        }
        revert("RollbackProxy: ROLLBACK_PROXY is not a proxy this campaign upgrades");
    }
}
