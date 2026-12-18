// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import {BaseUpgradeFork} from "./BaseUpgradeFork.t.sol";
import {RootUpgrade} from "../../scripts/deploy/RootUpgrade.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @notice A step whose plan a fork test chooses.
/// @dev The deployment already runs this build, so a plan would hold no upgrade. A forced
///      harness treats every proxy and beacon as due, which makes its plan deploy a second copy
///      of the same implementation and swap to it.
contract RootUpgradeHarness is RootUpgrade {
    string internal name;
    string[] internal proxies;
    string[] internal factories;
    string internal tag;
    bool internal forced;

    /// @param name_ Name of the step.
    /// @param proxies_ Manifest labels of the proxies to upgrade.
    /// @param factories_ Manifest labels of the store factories whose beacons move.
    /// @param tag_ Release to declare, or empty to declare nothing.
    /// @param forced_ True to plan upgrades the deployment does not need.
    constructor(
        string memory name_,
        string[] memory proxies_,
        string[] memory factories_,
        string memory tag_,
        bool forced_
    ) {
        name = name_;
        proxies = proxies_;
        factories = factories_;
        tag = tag_;
        forced = forced_;
    }

    /// @inheritdoc RootUpgrade
    function stepName() public view override returns (string memory) {
        return name;
    }

    /// @notice Builds the plan and stops before it is applied and written.
    /// @param deployer Account that deploys the implementations.
    function plan(address deployer) external {
        _begin();
        _plan(deployer);
    }

    /// @notice Runs the step as `run()` does, with `deployer` deploying.
    /// @param deployer Account that deploys the implementations.
    function step(address deployer) external {
        _begin();
        _plan(deployer);
        _finish();
    }

    /// @notice The planned calls.
    /// @return dest Contract each call targets.
    /// @return data Calldata of each call.
    function calls() external view returns (address[] memory dest, bytes[] memory data) {
        return (planDest, planData);
    }

    /// @notice The rollback calls, which exist once the step ran.
    /// @return dest Contract each call targets.
    /// @return data Calldata of each call.
    function rollbackCalls() external view returns (address[] memory dest, bytes[] memory data) {
        return (rollbackDest, rollbackData);
    }

    /// @notice The planned upgrades.
    /// @return proxy Each upgraded proxy or beacon.
    /// @return implementation Implementation each one serves after the plan.
    /// @return previous Implementation each one served before the plan.
    function upgrades()
        external
        view
        returns (address[] memory proxy, address[] memory implementation, address[] memory previous)
    {
        return (planProxy, planImplementation, planPrevious);
    }

    /// @inheritdoc RootUpgrade
    function _plan(address deployer) internal override {
        for (uint256 i; i < proxies.length; ++i) {
            _planProxyUpgrade(deployer, proxies[i], "");
        }
        for (uint256 i; i < factories.length; ++i) {
            _planBeaconUpgrade(deployer, factories[i], true);
            _planBeaconUpgrade(deployer, factories[i], false);
        }
        if (bytes(tag).length != 0) _planDeclarations(tag);
    }

    /// @inheritdoc RootUpgrade
    function _alreadyUpgraded(
        address implementation,
        string memory artefact
    )
        internal
        view
        override
        returns (bool)
    {
        return !forced && super._alreadyUpgraded(implementation, artefact);
    }
}

/// @title RootUpgradePathForkTest
/// @notice Runs the Root upgrade path against a fork of Paseo Asset Hub Next: a plan is built,
///         its calls are made as Root, and the deployment is checked afterwards.
/// @custom:security-contact admin@parity.io
contract RootUpgradePathForkTest is BaseUpgradeFork {
    /// @notice Account that deploys implementations, which holds no role on the deployment.
    address internal deployer = makeAddr("deployer");

    IDotnsProtocolRegistry internal registry;
    string internal declared;

    /// @dev A step writes its plan to disk, so each test names its own and removes it.
    modifier withPlan(string memory name) {
        _removePlan(name);
        _;
        _removePlan(name);
    }

    function setUp() public override {
        super.setUp();
        vm.setEnv("DOTNS_TLD", "paseo");
        registry = IDotnsProtocolRegistry(_live("DotnsProtocolRegistry"));
        declared = registry.protocolVersion();
    }

    function test_step_upgrades_proxies_and_declares_their_codehashes()
        public
        withPlan("ForkTestUpgrade")
    {
        address registrar = registry.get(DotnsConstants.REGISTRAR);
        RootUpgradeHarness harness = _proxyStep("ForkTestUpgrade", declared, true);
        harness.step(deployer);

        (address[] memory proxy, address[] memory implementation, address[] memory previous) =
            harness.upgrades();
        assertEq(proxy.length, 2);
        for (uint256 i; i < proxy.length; ++i) {
            assertEq(_implementationOf(proxy[i]), implementation[i]);
            assertTrue(implementation[i] != previous[i]);
            assertEq(registry.expectedCodehash(_keyOf(proxy[i])), implementation[i].codehash);
        }
        assertEq(registry.get(DotnsConstants.REGISTRAR), registrar);
        assertEq(registry.protocolVersion(), declared);
        assertTrue(vm.exists(_planFile("ForkTestUpgrade")));
    }

    function test_plan_holds_one_upgrade_and_one_declaration_per_proxy() public {
        RootUpgradeHarness harness = _proxyStep("ForkTestCount", declared, true);
        harness.plan(deployer);
        (address[] memory dest,) = harness.calls();
        assertEq(dest.length, 4);
    }

    function test_planned_call_reverts_for_a_caller_that_is_not_root() public {
        RootUpgradeHarness harness = _proxyStep("ForkTestGate", declared, true);
        harness.plan(deployer);
        (address[] memory dest, bytes[] memory data) = harness.calls();
        for (uint256 i; i < dest.length; ++i) {
            (bool ok,) = dest[i].call(data[i]);
            assertFalse(ok);
        }
    }

    function test_rollback_restores_implementations_declarations_and_version()
        public
        withPlan("ForkTestRollback")
    {
        bytes32 registryCodehash = registry.expectedCodehash(DotnsConstants.REGISTRY);
        RootUpgradeHarness harness = _proxyStep("ForkTestRollback", "99.0.0", true);
        harness.step(deployer);
        assertEq(registry.protocolVersion(), "99.0.0");

        (address[] memory dest, bytes[] memory data) = harness.rollbackCalls();
        assertEq(dest.length, 5);
        _applyAsRoot(dest, data);

        (address[] memory proxy,, address[] memory previous) = harness.upgrades();
        for (uint256 i; i < proxy.length; ++i) {
            assertEq(_implementationOf(proxy[i]), previous[i]);
            assertEq(registry.expectedCodehash(_keyOf(proxy[i])), previous[i].codehash);
        }
        assertEq(registry.expectedCodehash(DotnsConstants.REGISTRY), registryCodehash);
        assertEq(registry.protocolVersion(), declared);
    }

    function test_store_beacons_move_and_roll_back() public withPlan("ForkTestBeacons") {
        string[] memory factories = new string[](1);
        factories[0] = "StoreFactory";
        RootUpgradeHarness harness =
            new RootUpgradeHarness("ForkTestBeacons", new string[](0), factories, "", true);
        harness.step(deployer);

        (address[] memory beacon, address[] memory implementation, address[] memory previous) =
            harness.upgrades();
        assertEq(beacon.length, 2);
        for (uint256 i; i < beacon.length; ++i) {
            assertEq(UpgradeableBeacon(beacon[i]).implementation(), implementation[i]);
            assertTrue(implementation[i] != previous[i]);
        }

        (address[] memory dest, bytes[] memory data) = harness.rollbackCalls();
        _applyAsRoot(dest, data);
        for (uint256 i; i < beacon.length; ++i) {
            assertEq(UpgradeableBeacon(beacon[i]).implementation(), previous[i]);
        }
    }

    function test_step_reuses_the_implementations_of_its_committed_plan()
        public
        withPlan("ForkTestReuse")
    {
        RootUpgradeHarness first = _proxyStep("ForkTestReuse", declared, true);
        first.step(deployer);
        (, address[] memory deployed,) = first.upgrades();

        RootUpgradeHarness second = _proxyStep("ForkTestReuse", declared, true);
        second.plan(deployer);
        (, address[] memory reused,) = second.upgrades();
        assertEq(reused, deployed);
    }

    function test_step_run_after_its_dispatch_keeps_the_plan_and_verifies()
        public
        withPlan("ForkTestRerun")
    {
        _proxyStep("ForkTestRerun", declared, true).step(deployer);
        string memory written = vm.readFile(_planFile("ForkTestRerun"));

        RootUpgradeHarness again = _proxyStep("ForkTestRerun", declared, false);
        again.step(deployer);
        (address[] memory dest,) = again.calls();
        assertEq(dest.length, 0);
        assertEq(vm.readFile(_planFile("ForkTestRerun")), written);

        _proxyStep("ForkTestRerun", declared, false).verify();
    }

    function test_step_that_would_replace_a_dispatched_plan_reverts()
        public
        withPlan("ForkTestReplace")
    {
        _proxyStep("ForkTestReplace", declared, true).step(deployer);

        RootUpgradeHarness again = _proxyStep("ForkTestReplace", "99.0.0", false);
        vm.expectRevert(
            "RootUpgrade: the committed plan was dispatched; plan further changes in a new step"
        );
        again.step(deployer);
    }

    function test_verify_rejects_a_plan_that_was_not_dispatched()
        public
        withPlan("ForkTestUndispatched")
    {
        uint256 before = vm.snapshotState();
        _proxyStep("ForkTestUndispatched", declared, true).step(deployer);
        vm.revertToState(before);

        RootUpgradeHarness verifier = _proxyStep("ForkTestUndispatched", declared, false);
        vm.expectRevert("RootUpgrade: implementation did not move for DotnsRegistry");
        verifier.verify();
    }

    function test_declaration_alone_plans_only_a_new_version() public {
        RootUpgradeHarness unchanged = _declaration("ForkTestSameVersion", declared);
        unchanged.plan(deployer);
        (address[] memory none,) = unchanged.calls();
        assertEq(none.length, 0);

        RootUpgradeHarness next = _declaration("ForkTestNewVersion", "99.0.0");
        next.plan(deployer);
        (address[] memory dest, bytes[] memory data) = next.calls();
        assertEq(dest.length, 1);
        assertEq(dest[0], address(registry));

        _applyAsRoot(dest, data);
        assertEq(registry.protocolVersion(), "99.0.0");
    }

    function _proxyStep(
        string memory name,
        string memory tag,
        bool forced
    )
        internal
        returns (RootUpgradeHarness harness)
    {
        string[] memory labels = new string[](2);
        labels[0] = "DotnsRegistry";
        labels[1] = "DotnsProtocolRegistry";
        harness = new RootUpgradeHarness(name, labels, new string[](0), tag, forced);
    }

    function _declaration(
        string memory name,
        string memory tag
    )
        internal
        returns (RootUpgradeHarness harness)
    {
        harness = new RootUpgradeHarness(name, new string[](0), new string[](0), tag, false);
    }

    function _keyOf(address proxy) internal view returns (bytes32 key) {
        return
            proxy == address(registry) ? DotnsConstants.PROTOCOL_REGISTRY : DotnsConstants.REGISTRY;
    }

    function _planFile(string memory name) internal pure returns (string memory path) {
        return string.concat("root-calls/paseo-assethub/", name, ".json");
    }

    function _removePlan(string memory name) internal {
        if (vm.exists(_planFile(name))) vm.removeFile(_planFile(name));
    }
}
