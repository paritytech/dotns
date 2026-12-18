// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";

import {RootUpgrade} from "./RootUpgrade.s.sol";

/// @title VerifyRootUpgrade
/// @notice Checks, after Root dispatched a plan, that the chain holds what the plan describes.
/// @dev Reads the plan named in `PLAN` and broadcasts nothing. Every proxy the plan upgrades must
///      run its planned implementation. A plan that declares a release must also leave a
///      deployment that verifies: every key bound to this protocol registry, every declared
///      codehash equal to the code executing for its key, and the planned version declared.
/// @custom:security-contact admin@parity.io
contract VerifyRootUpgrade is RootUpgrade {
    /// @notice Verifies the plan named in `PLAN` against the chain.
    function run() external override {
        require(block.chainid == PASEO_CHAIN_ID, "RootUpgrade: Paseo Asset Hub Next only");
        initDeployment(networkFolder(), vm.toString(block.chainid));
        _loadPlan(vm.envString("PLAN"));
        _requireApplied();
        console.log("=== plan is applied on chain:", planName, "===");
    }
}
