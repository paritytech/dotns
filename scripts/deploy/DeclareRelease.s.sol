// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {RootUpgrade} from "./RootUpgrade.s.sol";

/// @title DeclareRelease
/// @notice Plans the Root calls that declare, on chain, what code each well-known key executes
///         and which release the network runs.
/// @dev The declaration half of `WireDeployments`, as a plan for Root. It shares that pipeline's
///      key list, so a release that adds a key is declared by an upgrade as well as by a fresh
///      deploy.
///
///      The codehashes come from the chain. Declaring from artefacts would let a swap that did
///      not happen be covered by a declaration saying it did. Only a codehash that differs from
///      the declared one is planned, so on a deployment that already verifies the plan holds the
///      version alone, or nothing.
///
///      A step that upgrades proxies plans its declarations itself, in the same plan as its
///      upgrades, with @custom:function RootUpgrade._planDeclarations. This script serves a
///      declaration on its own, for example after a contract was replaced outside a campaign.
/// @custom:security-contact admin@parity.io
contract DeclareRelease is RootUpgrade {
    /// @notice Plans the declaration of `DOTNS_RELEASE_TAG`, the bare semver the registry
    ///         stores, for example `2.0.1`.
    function run() external override {
        _plan();
    }

    /// @notice Body of @custom:function run.
    function _plan() internal {
        _begin("DeclareRelease");
        _planDeclarations(vm.envString("DOTNS_RELEASE_TAG"));
        _finish();
    }
}
