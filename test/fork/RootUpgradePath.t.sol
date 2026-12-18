// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {BaseUpgradeFork} from "./BaseUpgradeFork.t.sol";
import {RootUpgrade} from "../../scripts/deploy/RootUpgrade.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @notice Exposes @custom:contract RootUpgrade to a fork test.
/// @dev The deployment already runs this build, so a plan would hold no upgrade. The harness
///      treats every proxy as due, which makes each plan deploy a second copy of the same
///      implementation and swap to it.
contract RootUpgradeHarness is RootUpgrade {
    /// @notice Plans the upgrade of `labels` and the declaration of `tag`, without applying it.
    /// @param deployer Account that deploys the implementations.
    /// @param labels Manifest labels of the proxies to upgrade.
    /// @param tag Release to declare.
    function plan(address deployer, string[] memory labels, string memory tag) public {
        _begin("ForkTest");
        for (uint256 i; i < labels.length; ++i) {
            _planProxyUpgrade(deployer, labels[i], "");
        }
        _planDeclarations(tag);
    }

    /// @notice Plans as @custom:function plan does, then applies and checks the plan as a step
    ///         does before it writes it.
    /// @param deployer Account that deploys the implementations.
    /// @param labels Manifest labels of the proxies to upgrade.
    /// @param tag Release to declare.
    function planAndFinish(address deployer, string[] memory labels, string memory tag) external {
        plan(deployer, labels, tag);
        _finish();
    }

    /// @notice Reverts unless the state holds what the plan describes.
    function requireApplied() external view {
        _requireApplied();
    }

    /// @notice The planned calls.
    /// @return dest Contract each call targets.
    /// @return data Calldata of each call.
    function calls() external view returns (address[] memory dest, bytes[] memory data) {
        return (planDest, planData);
    }

    /// @notice The planned upgrades.
    /// @return proxy Each upgraded proxy.
    /// @return implementation Implementation each proxy runs after the plan.
    /// @return previous Implementation each proxy ran before the plan.
    function upgrades()
        external
        view
        returns (address[] memory proxy, address[] memory implementation, address[] memory previous)
    {
        return (planProxy, planImplementation, planPrevious);
    }

    /// @inheritdoc RootUpgrade
    function _alreadyUpgraded(address, string memory) internal pure override returns (bool) {
        return false;
    }

    /// @dev A fork test leaves the plan folder as it is.
    /// @inheritdoc RootUpgrade
    function _writePlan() internal override {}
}

/// @title RootUpgradePathForkTest
/// @notice Runs the Root upgrade path against a fork of Paseo Asset Hub Next: a plan is built,
///         its calls are made as Root, and the deployment is checked afterwards.
/// @custom:security-contact admin@parity.io
contract RootUpgradePathForkTest is BaseUpgradeFork {
    /// @notice Account that deploys implementations, which holds no role on the deployment.
    address internal deployer = makeAddr("deployer");

    RootUpgradeHarness internal harness;
    IDotnsProtocolRegistry internal registry;
    string internal declared;

    function setUp() public override {
        super.setUp();
        vm.setEnv("DOTNS_TLD", "paseo");
        harness = new RootUpgradeHarness();
        registry = IDotnsProtocolRegistry(_live("DotnsProtocolRegistry"));
        declared = registry.protocolVersion();
    }

    function test_plan_upgrades_proxies_and_declares_their_codehashes() public {
        address registrar = registry.get(DotnsConstants.REGISTRAR);
        (address[] memory proxy, address[] memory implementation, address[] memory previous) =
            _planAndApply();

        assertEq(proxy.length, 2);
        for (uint256 i; i < proxy.length; ++i) {
            assertEq(_implementationOf(proxy[i]), implementation[i]);
            assertTrue(implementation[i] != previous[i]);
            assertEq(registry.expectedCodehash(_keyOf(proxy[i])), implementation[i].codehash);
        }
        assertEq(registry.get(DotnsConstants.REGISTRAR), registrar);
        assertEq(registry.protocolVersion(), declared);
        harness.requireApplied();
    }

    function test_plan_holds_one_upgrade_and_one_declaration_per_proxy() public {
        harness.plan(deployer, _labels(), declared);
        (address[] memory dest,) = harness.calls();
        assertEq(dest.length, 4);
    }

    function test_planned_call_reverts_for_a_caller_that_is_not_root() public {
        harness.plan(deployer, _labels(), declared);
        (address[] memory dest, bytes[] memory data) = harness.calls();
        for (uint256 i; i < dest.length; ++i) {
            (bool ok,) = dest[i].call(data[i]);
            assertFalse(ok);
        }
    }

    function test_rollback_returns_each_proxy_to_its_previous_implementation() public {
        (address[] memory proxy,, address[] memory previous) = _planAndApply();

        address[] memory dest = new address[](proxy.length);
        bytes[] memory data = new bytes[](proxy.length);
        for (uint256 i; i < proxy.length; ++i) {
            uint256 last = proxy.length - 1 - i;
            dest[i] = proxy[last];
            data[i] = abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (previous[last], ""));
        }
        _applyAsRoot(dest, data);

        for (uint256 i; i < proxy.length; ++i) {
            assertEq(_implementationOf(proxy[i]), previous[i]);
        }
    }

    function test_step_applies_and_checks_its_own_plan() public {
        harness.planAndFinish(deployer, _labels(), declared);
        (address[] memory proxy, address[] memory implementation,) = harness.upgrades();
        for (uint256 i; i < proxy.length; ++i) {
            assertEq(_implementationOf(proxy[i]), implementation[i]);
        }
    }

    function test_declaration_alone_plans_only_a_new_version() public {
        harness.plan(deployer, new string[](0), declared);
        (address[] memory unchanged,) = harness.calls();
        assertEq(unchanged.length, 0);

        RootUpgradeHarness next = new RootUpgradeHarness();
        next.plan(deployer, new string[](0), "99.0.0");
        (address[] memory dest, bytes[] memory data) = next.calls();
        assertEq(dest.length, 1);
        assertEq(dest[0], address(registry));

        _applyAsRoot(dest, data);
        assertEq(registry.protocolVersion(), "99.0.0");
    }

    function _planAndApply()
        internal
        returns (address[] memory proxy, address[] memory implementation, address[] memory previous)
    {
        harness.plan(deployer, _labels(), declared);
        (address[] memory dest, bytes[] memory data) = harness.calls();
        _applyAsRoot(dest, data);
        return harness.upgrades();
    }

    function _labels() internal pure returns (string[] memory labels) {
        labels = new string[](2);
        labels[0] = "DotnsRegistry";
        labels[1] = "DotnsProtocolRegistry";
    }

    function _keyOf(address proxy) internal view returns (bytes32 key) {
        return
            proxy == address(registry) ? DotnsConstants.PROTOCOL_REGISTRY : DotnsConstants.REGISTRY;
    }
}
