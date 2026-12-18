// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {Options} from "openzeppelin-foundry-upgrades/Options.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";

import {WireDeployments} from "./WireDeployments.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {IStoreFactory} from "../../contracts/store/IStoreFactory.sol";
import {ISystem} from "../../contracts/external/revive/ISystem.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @title RootUpgrade
/// @notice Shared body of the steps that change Paseo Asset Hub Next, whose contracts accept
///         Root alone. A step deploys what any account may deploy, and writes the calls Root has
///         to make as a plan.
/// @dev Root is a Substrate origin, so no key a script holds can broadcast a governance call. A
///      step therefore has two halves. The broadcast half deploys implementations, which is
///      permissionless. The plan half lists, in order, every `(dest, data)` pair Root dispatches
///      as a `Revive.call`, and the calls that undo them. `scripts/js/root-call.mjs` turns a plan
///      into one `Utility.batch_all`, dry-runs it as Root against the live chain and prints the
///      call to hand to the account that can dispatch as Root.
///
///      A step names itself in @custom:function stepName and builds its plan in
///      @custom:function _plan. `run()` plans, and `verify()` checks a dispatched plan.
///
///      Before a plan is written, the step applies it to the simulated chain state with
///      `ISystem.callerIsRoot` answering true, checks the result, then applies the rollback and
///      checks that too. A plan that would revert here never reaches the disk. The simulation
///      answers true to every frame and runs on forge's EVM, so the dry run `root-call.mjs`
///      makes on the chain itself is the check that decides.
///
///      A plan is the record a rollback and the verification read: it names each proxy and
///      beacon with the implementation it served before and the one it serves after.
/// @custom:security-contact admin@parity.io
abstract contract RootUpgrade is WireDeployments {
    /// @notice Chain id of Paseo Asset Hub Next, the only network these steps describe.
    uint256 internal constant PASEO_CHAIN_ID = 420420417;

    /// @notice Folder the plans are written to, one subfolder per network.
    string internal constant PLAN_FOLDER = "root-calls";

    /// @notice Artefact of this build's label store.
    string internal constant LABEL_STORE = "LabelStore.sol:LabelStore";

    /// @notice Artefact of this build's user store.
    string internal constant USER_STORE = "UserStore.sol:UserStore";

    /// @notice Name of the plan this run holds, which is the name of its step.
    string internal planName;

    /// @notice Contract each planned call targets, in dispatch order.
    address[] internal planDest;

    /// @notice Calldata of each planned call.
    bytes[] internal planData;

    /// @notice What each planned call does, for the operator who reads the plan.
    string[] internal planNote;

    /// @notice Contract each rollback call targets, in dispatch order: the reverse of the order
    ///         the plan made the changes in.
    address[] internal rollbackDest;

    /// @notice Calldata of each rollback call.
    bytes[] internal rollbackData;

    /// @notice What each rollback call does.
    string[] internal rollbackNote;

    /// @notice Name of each upgrade: the manifest label of a proxy, or the label of a store
    ///         factory followed by `.labelStore` or `.userStore` for one of its beacons.
    string[] internal planLabel;

    /// @notice Each proxy or beacon the plan upgrades.
    address[] internal planProxy;

    /// @notice Whether each upgraded contract is a beacon.
    bool[] internal planBeacon;

    /// @notice Implementation each one serves once the plan is dispatched.
    address[] internal planImplementation;

    /// @notice Codehash of each planned implementation, as this run saw it.
    bytes32[] internal planCodehash;

    /// @notice Implementation each one served before the plan, which a rollback returns it to.
    address[] internal planPrevious;

    /// @notice Release the plan declares, or empty when it declares none.
    string internal planVersion;

    /// @notice Plan an earlier run of the same step wrote, or empty.
    string private earlierPlan;

    /// @notice Whether the chain already holds an upgrade the earlier plan describes.
    bool private earlierDispatched;

    /// @notice Calls that undo the plan, in the order the plan made the changes.
    address[] private undoDest;
    bytes[] private undoData;
    string[] private undoNote;

    /// @notice Declarations the registry held before the plan, which a rollback restores.
    bytes32[] private priorKey;
    bytes32[] private priorCodehash;
    string private priorVersion;

    /// @notice Name of the step, which names its plan file. It is the name of the script.
    /// @return name The step's name.
    function stepName() public view virtual returns (string memory name);

    /// @notice Builds the step's plan with the `_plan*` functions.
    /// @param deployer Account that broadcasts the deployments.
    function _plan(address deployer) internal virtual;

    /// @notice Checks what the step's own calls leave on chain. It runs after the simulation and
    ///         in `verify()`.
    /// @dev The shared checks read the upgrades and the declarations. A step that plans another
    ///      kind of call with @custom:function _planCall overrides this, reverts when the state
    ///      lacks what the call sets, and returns true.
    /// @return checked True when the step checked something.
    function _requireStep() internal view virtual returns (bool checked) {
        return false;
    }

    /// @notice Deploys what the step needs as `msg.sender`, and writes the plan for Root.
    function run() external virtual override {
        _begin();
        _plan(msg.sender);
        _finish();
    }

    /// @notice Checks, after Root dispatched the step's plan, that the chain holds what the plan
    ///         describes. Reads the committed plan and broadcasts nothing.
    function verify() external {
        require(block.chainid == PASEO_CHAIN_ID, "RootUpgrade: Paseo Asset Hub Next only");
        initDeployment(networkFolder(), vm.toString(block.chainid));
        _loadPlan(stepName());
        _requireApplied();
        console.log("=== plan is applied on chain:", planName, "===");
    }

    /// @notice Starts a plan: checks the network, loads the manifest and reads the plan an
    ///         earlier run of this step wrote.
    function _begin() internal {
        require(block.chainid == PASEO_CHAIN_ID, "RootUpgrade: Paseo Asset Hub Next only");
        initDeployment(networkFolder(), vm.toString(block.chainid));
        planName = stepName();
        string memory path = _planPath(planName);
        if (!vm.exists(path)) return;

        earlierPlan = vm.readFile(path);
        address[] memory proxies = vm.parseJsonAddressArray(earlierPlan, ".proxy");
        address[] memory implementations = vm.parseJsonAddressArray(earlierPlan, ".implementation");
        bool[] memory beacons = vm.parseJsonBoolArray(earlierPlan, ".beacon");
        for (uint256 i; i < proxies.length; ++i) {
            if (_served(proxies[i], beacons[i]) == implementations[i]) earlierDispatched = true;
        }
    }

    /// @notice Appends one call for Root to the plan.
    /// @dev The rollback does not undo it unless the step records how with
    ///      @custom:function _planUndo.
    /// @param dest Contract Root calls. It must be the dotNS contract itself: a Root call
    ///        relayed through another contract reaches the gate with the relay as its caller.
    /// @param data Calldata of the call.
    /// @param note What the call does.
    function _planCall(address dest, bytes memory data, string memory note) internal {
        planDest.push(dest);
        planData.push(data);
        planNote.push(note);
    }

    /// @notice Records the call that undoes the change the plan made last.
    /// @param dest Contract Root calls.
    /// @param data Calldata of the call.
    /// @param note What the call does.
    function _planUndo(address dest, bytes memory data, string memory note) internal {
        undoDest.push(dest);
        undoData.push(data);
        undoNote.push(note);
    }

    /// @notice Plans the upgrade of the proxy recorded under `label` to this build of `label`.
    /// @dev The layout diff against `<label>Old` runs first, so an incompatible layout aborts
    ///      before anything is broadcast. A proxy that already runs this build plans nothing. The
    ///      implementation recorded in the committed plan of this step is used again, so a step
    ///      that is run again after its plan was committed writes the same plan.
    /// @param deployer Account that broadcasts the implementation deployment.
    /// @param label Manifest label of the proxy, which is also its contract name.
    /// @param upgradeCall Call the proxy runs in the same transaction as the swap, or empty.
    /// @return planned True when the plan gained an upgrade.
    function _planProxyUpgrade(
        address deployer,
        string memory label,
        bytes memory upgradeCall
    )
        internal
        returns (bool planned)
    {
        address proxy = _readAddress(label);
        string memory artefact = string.concat(label, ".sol:", label);

        Options memory opts;
        opts.referenceContract = string.concat(label, "Old.sol:", label, "Old");
        Upgrades.validateUpgrade(artefact, opts);

        address previous = _implementationOf(proxy);
        if (_alreadyUpgraded(previous, artefact)) {
            console.log("  already runs this build, skipping", label);
            return false;
        }

        address implementation = _implementationFor(deployer, label, artefact, opts);
        _recordUpgrade(label, proxy, false, implementation, previous);
        _planCall(
            proxy,
            abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (implementation, upgradeCall)),
            string.concat("upgrade ", label, " to ", vm.toString(implementation))
        );
        _planUndo(
            proxy,
            abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (previous, "")),
            string.concat("return ", label, " to ", vm.toString(previous))
        );
        console.log("  planned upgrade", label, implementation);
        return true;
    }

    /// @notice Plans the move of one store beacon of the factory recorded under `factoryLabel`
    ///         to this build of the store.
    /// @dev The factory owns its beacons and moves them through its own upgrade entrypoints, so
    ///      Root calls the factory. The layout diff against the store's `Old` snapshot runs
    ///      first. A beacon that already serves this build plans nothing. Two factories that
    ///      need the same store share one implementation.
    /// @param deployer Account that broadcasts the implementation deployment.
    /// @param factoryLabel Manifest label of the store factory.
    /// @param labelStore True for the label store beacon, false for the user store beacon.
    /// @return planned True when the plan gained an upgrade.
    function _planBeaconUpgrade(
        address deployer,
        string memory factoryLabel,
        bool labelStore
    )
        internal
        returns (bool planned)
    {
        IStoreFactory factory = IStoreFactory(_readAddress(factoryLabel));
        string memory artefact = labelStore ? LABEL_STORE : USER_STORE;
        string memory label = string.concat(factoryLabel, labelStore ? ".labelStore" : ".userStore");

        Options memory opts;
        opts.referenceContract =
            labelStore ? "LabelStoreOld.sol:LabelStoreOld" : "UserStoreOld.sol:UserStoreOld";
        Upgrades.validateUpgrade(artefact, opts);

        address beacon = labelStore ? factory.labelStoreBeacon() : factory.userStoreBeacon();
        address previous = UpgradeableBeacon(beacon).implementation();
        if (_alreadyUpgraded(previous, artefact)) {
            console.log("  already serves this build, skipping", label);
            return false;
        }

        address implementation = _plannedStore(artefact);
        if (implementation == address(0)) {
            implementation = _implementationFor(deployer, label, artefact, opts);
        }
        _recordUpgrade(label, beacon, true, implementation, previous);
        _planCall(
            address(factory),
            labelStore
                ? abi.encodeCall(factory.upgradeLabelStoreImplementation, (implementation))
                : abi.encodeCall(factory.upgradeUserStoreImplementation, (implementation)),
            string.concat("move ", label, " to ", vm.toString(implementation))
        );
        _planUndo(
            address(factory),
            labelStore
                ? abi.encodeCall(factory.upgradeLabelStoreImplementation, (previous))
                : abi.encodeCall(factory.upgradeUserStoreImplementation, (previous)),
            string.concat("return ", label, " to ", vm.toString(previous))
        );
        console.log("  planned beacon move", label, implementation);
        return true;
    }

    /// @notice Plans the declaration of the release: every codehash that differs from the code
    ///         its key executes once the plan is dispatched, then the version.
    /// @dev Call it after every upgrade is planned. A key the manifest names and the registry
    ///      leaves unset is set first. A key that points away from the manifest reverts, because
    ///      declaring over it would hide drift. The version is a claim about the whole
    ///      deployment, so it comes last. The rollback restores each declaration to what the
    ///      registry held before.
    /// @param tag Bare semver the registry stores, for example `2.0.1`.
    function _planDeclarations(string memory tag) internal {
        Addresses memory addr = _loadAddresses();
        IDotnsProtocolRegistry registry = IDotnsProtocolRegistry(addr.protocolRegistry);
        RegistryEntry[] memory entries = _registryEntries(addr);

        for (uint256 i; i < entries.length; ++i) {
            bytes32 key = entries[i].key;
            address current = registry.get(key);
            bytes32 declared = registry.expectedCodehash(key);
            bytes32 codehash = _plannedCodehash(entries[i].target);

            if (current == address(0)) {
                _planCall(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.set, (key, entries[i].target)),
                    string.concat("set the ", entries[i].label, " key")
                );
                _planUndo(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.remove, (key)),
                    string.concat("remove the ", entries[i].label, " key")
                );
                _planCall(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.setExpectedCodehash, (key, codehash)),
                    string.concat("declare the codehash of ", entries[i].label)
                );
                continue;
            }
            require(
                current == entries[i].target,
                string.concat(
                    "RootUpgrade: key ", entries[i].label, " points away from the manifest"
                )
            );
            priorKey.push(key);
            priorCodehash.push(declared);
            if (declared == codehash) continue;

            _planCall(
                addr.protocolRegistry,
                abi.encodeCall(registry.setExpectedCodehash, (key, codehash)),
                string.concat("declare the codehash of ", entries[i].label)
            );
            _planUndo(
                addr.protocolRegistry,
                abi.encodeCall(registry.setExpectedCodehash, (key, declared)),
                string.concat("restore the declared codehash of ", entries[i].label)
            );
        }

        priorVersion = registry.protocolVersion();
        if (keccak256(bytes(priorVersion)) != keccak256(bytes(tag))) {
            _planCall(
                addr.protocolRegistry,
                abi.encodeCall(registry.setProtocolVersion, (tag)),
                string.concat("declare release ", tag)
            );
            // The registry refuses an empty version, so a first declaration has no undo.
            if (bytes(priorVersion).length != 0) {
                _planUndo(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.setProtocolVersion, (priorVersion)),
                    string.concat("restore release ", priorVersion)
                );
            }
        }
        planVersion = tag;
    }

    /// @notice Applies the plan to the simulated state as Root and checks the result, does the
    ///         same for the rollback, and writes the plan. The state is left as the plan leaves
    ///         it.
    function _finish() internal {
        for (uint256 i = undoDest.length; i > 0; --i) {
            rollbackDest.push(undoDest[i - 1]);
            rollbackData.push(undoData[i - 1]);
            rollbackNote.push(undoNote[i - 1]);
        }

        _simulate(planDest, planData, planNote);
        _requireApplied();

        uint256 applied = vm.snapshotState();
        _simulate(rollbackDest, rollbackData, rollbackNote);
        _requireRolledBack();
        vm.revertToState(applied);

        _writePlan();
        console.log("=== plan complete:", planName, "===");
        console.log("  calls for Root:", planDest.length);
    }

    /// @notice Makes every call of a list against the simulated state with Root as the caller.
    /// @dev The revive System precompile is mocked from here on, so each gate sees Root. The calls
    ///      are simulated and never broadcast.
    /// @param dest Contract each call targets.
    /// @param data Calldata of each call.
    /// @param note What each call does.
    function _simulate(
        address[] storage dest,
        bytes[] storage data,
        string[] storage note
    )
        private
    {
        vm.mockCall(
            DotnsConstants.REVIVE_SYSTEM,
            abi.encodeWithSelector(ISystem.callerIsRoot.selector),
            abi.encode(true)
        );
        for (uint256 i; i < dest.length; ++i) {
            (bool ok, bytes memory returned) = dest[i].call(data[i]);
            if (!ok) {
                console.log("  call reverts under Root:", note[i]);
                assembly ("memory-safe") {
                    revert(add(returned, 0x20), mload(returned))
                }
            }
        }
    }

    /// @notice Reverts unless the state holds what the plan describes: each proxy and beacon on
    ///         its planned implementation, that implementation holding the code the plan was
    ///         built from, for a plan that declares a release a deployment that verifies under
    ///         that version, and whatever the step checks itself.
    /// @dev A plan with calls that none of these checks can read reverts: it would pass before
    ///      and after its dispatch alike.
    function _requireApplied() internal view {
        for (uint256 i; i < planProxy.length; ++i) {
            require(
                _served(planProxy[i], planBeacon[i]) == planImplementation[i],
                string.concat("RootUpgrade: implementation did not move for ", planLabel[i])
            );
            require(
                planImplementation[i].codehash == planCodehash[i],
                string.concat(
                    "RootUpgrade: implementation code differs from the plan for ", planLabel[i]
                )
            );
        }
        bool checked = planProxy.length != 0;

        if (bytes(planVersion).length != 0) {
            Addresses memory addr = _loadAddresses();
            _verifyDeployment(addr, address(0));
            require(
                keccak256(bytes(IDotnsProtocolRegistry(addr.protocolRegistry).protocolVersion()))
                    == keccak256(bytes(planVersion)),
                "RootUpgrade: declared version does not match the plan"
            );
            checked = true;
        }

        checked = _requireStep() || checked;
        require(
            checked || planDest.length == 0,
            "RootUpgrade: no check reads what the plan's calls set; override _requireStep"
        );
    }

    /// @notice Reverts unless the rollback returned each proxy and beacon to its previous
    ///         implementation and the registry to the declarations it held before the plan.
    function _requireRolledBack() private view {
        for (uint256 i; i < planProxy.length; ++i) {
            require(
                _served(planProxy[i], planBeacon[i]) == planPrevious[i],
                string.concat("RootUpgrade: rollback did not return ", planLabel[i])
            );
        }
        if (bytes(planVersion).length == 0) return;

        IDotnsProtocolRegistry registry = IDotnsProtocolRegistry(_loadAddresses().protocolRegistry);
        for (uint256 i; i < priorKey.length; ++i) {
            require(
                registry.expectedCodehash(priorKey[i]) == priorCodehash[i],
                "RootUpgrade: rollback did not restore a declared codehash"
            );
        }
        require(
            bytes(priorVersion).length == 0
                || keccak256(bytes(registry.protocolVersion())) == keccak256(bytes(priorVersion)),
            "RootUpgrade: rollback did not restore the declared version"
        );
    }

    /// @notice Loads the plan named `name` from disk into this run's plan.
    /// @param name Name of the step that wrote the plan.
    function _loadPlan(string memory name) internal {
        string memory json = vm.readFile(_planPath(name));
        require(
            vm.parseJsonUint(json, ".chainId") == block.chainid,
            "RootUpgrade: plan is for another chain"
        );
        require(
            keccak256(bytes(vm.parseJsonString(json, ".script"))) == keccak256(bytes(name)),
            "RootUpgrade: plan belongs to another step"
        );
        planName = name;
        planDest = vm.parseJsonAddressArray(json, ".dest");
        planData = vm.parseJsonBytesArray(json, ".data");
        planNote = vm.parseJsonStringArray(json, ".note");
        rollbackDest = vm.parseJsonAddressArray(json, ".rollbackDest");
        rollbackData = vm.parseJsonBytesArray(json, ".rollbackData");
        rollbackNote = vm.parseJsonStringArray(json, ".rollbackNote");
        planLabel = vm.parseJsonStringArray(json, ".label");
        planProxy = vm.parseJsonAddressArray(json, ".proxy");
        planBeacon = vm.parseJsonBoolArray(json, ".beacon");
        planImplementation = vm.parseJsonAddressArray(json, ".implementation");
        planCodehash = vm.parseJsonBytes32Array(json, ".codehash");
        planPrevious = vm.parseJsonAddressArray(json, ".previous");
        planVersion = vm.parseJsonString(json, ".protocolVersion");

        require(
            planData.length == planDest.length && planNote.length == planDest.length,
            "RootUpgrade: the plan's call lists differ in length"
        );
        require(
            rollbackData.length == rollbackDest.length
                && rollbackNote.length == rollbackDest.length,
            "RootUpgrade: the plan's rollback lists differ in length"
        );
        uint256 upgrades = planLabel.length;
        require(
            planProxy.length == upgrades && planBeacon.length == upgrades
                && planImplementation.length == upgrades && planCodehash.length == upgrades
                && planPrevious.length == upgrades,
            "RootUpgrade: the plan's upgrade lists differ in length"
        );
    }

    /// @notice Writes the plan to `root-calls/<network>/<name>.json`.
    /// @dev Every list is positional: entry `i` of `dest`, `data` and `note` is one call, entry
    ///      `i` of the `rollback` lists is one rollback call, and entry `i` of `label`, `proxy`,
    ///      `beacon`, `implementation`, `codehash` and `previous` is one upgrade.
    ///
    ///      The committed plan of a dispatched step is the record its rollback reads. A run that
    ///      finds nothing left to do keeps it, and a run that would replace it reverts.
    function _writePlan() internal {
        if (bytes(earlierPlan).length != 0) {
            uint256 earlierCalls = vm.parseJsonAddressArray(earlierPlan, ".dest").length;
            if (planDest.length == 0 && earlierCalls != 0) {
                console.log("  nothing left to plan, kept", _planPath(planName));
                return;
            }
            require(
                !earlierDispatched,
                "RootUpgrade: the committed plan was dispatched; plan further changes in a new step"
            );
        }

        string memory object = "rootPlan";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeString(object, "script", planName);
        vm.serializeString(object, "protocolVersion", planVersion);
        vm.serializeAddress(object, "dest", planDest);
        vm.serializeBytes(object, "data", planData);
        vm.serializeString(object, "note", planNote);
        vm.serializeAddress(object, "rollbackDest", rollbackDest);
        vm.serializeBytes(object, "rollbackData", rollbackData);
        vm.serializeString(object, "rollbackNote", rollbackNote);
        vm.serializeString(object, "label", planLabel);
        vm.serializeAddress(object, "proxy", planProxy);
        vm.serializeBool(object, "beacon", planBeacon);
        vm.serializeAddress(object, "implementation", planImplementation);
        vm.serializeBytes32(object, "codehash", planCodehash);
        string memory json = vm.serializeAddress(object, "previous", planPrevious);

        vm.createDir(string.concat(PLAN_FOLDER, "/", networkFolder()), true);
        vm.writeJson(json, _planPath(planName));
        console.log("  plan written to", _planPath(planName));
    }

    /// @notice Path of the plan named `name` for this network.
    /// @param name Name of the step.
    /// @return path Path relative to the repository root.
    function _planPath(string memory name) internal view returns (string memory path) {
        path = string.concat(PLAN_FOLDER, "/", networkFolder(), "/", name, ".json");
    }

    /// @notice Whether a proxy or beacon on `implementation` needs no upgrade to this build of
    ///         `artefact`.
    /// @param implementation Implementation it serves now.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @return upgraded True when it already serves this build.
    function _alreadyUpgraded(
        address implementation,
        string memory artefact
    )
        internal
        view
        virtual
        returns (bool upgraded)
    {
        upgraded = _runsThisBuild(implementation, artefact);
    }

    /// @notice Codehash of the code that executes for `target` once the plan is dispatched.
    /// @param target Contract a registry key holds.
    /// @return codehash Codehash of its planned implementation when the plan upgrades it, and of
    ///         the code it executes now otherwise.
    function _plannedCodehash(address target) internal view returns (bytes32 codehash) {
        for (uint256 i; i < planProxy.length; ++i) {
            if (planProxy[i] == target) return planImplementation[i].codehash;
        }
        return _executingCodehash(target);
    }

    /// @notice Appends one upgrade to the plan's record.
    function _recordUpgrade(
        string memory label,
        address proxy,
        bool beacon,
        address implementation,
        address previous
    )
        private
    {
        planLabel.push(label);
        planProxy.push(proxy);
        planBeacon.push(beacon);
        planImplementation.push(implementation);
        planCodehash.push(implementation.codehash);
        planPrevious.push(previous);
    }

    /// @notice The implementation to plan for `label`: the one the committed plan records when
    ///         it holds this build, and a new deployment otherwise.
    /// @param deployer Account that broadcasts the deployment.
    /// @param label Name of the upgrade.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @param opts Options carrying the reference contract of the layout diff.
    /// @return implementation Address of the implementation.
    function _implementationFor(
        address deployer,
        string memory label,
        string memory artefact,
        Options memory opts
    )
        private
        returns (address implementation)
    {
        implementation = _earlierImplementation(label);
        if (implementation != address(0) && _runsThisBuild(implementation, artefact)) {
            return implementation;
        }
        vm.startBroadcast(deployer);
        implementation = Upgrades.deployImplementation(artefact, opts);
        vm.stopBroadcast();
    }

    /// @notice Implementation this plan already holds for a store artefact.
    /// @param artefact Fully-qualified artefact name of the store.
    /// @return implementation The planned implementation, or zero when there is none yet.
    function _plannedStore(string memory artefact) private view returns (address implementation) {
        for (uint256 i; i < planProxy.length; ++i) {
            if (planBeacon[i] && _runsThisBuild(planImplementation[i], artefact)) {
                return planImplementation[i];
            }
        }
    }

    /// @notice Implementation the committed plan of this step records for `label`.
    /// @param label Name of the upgrade.
    /// @return implementation The recorded implementation, or zero when there is none.
    function _earlierImplementation(string memory label)
        internal
        view
        returns (address implementation)
    {
        if (bytes(earlierPlan).length == 0) return address(0);
        string[] memory labels = vm.parseJsonStringArray(earlierPlan, ".label");
        address[] memory implementations = vm.parseJsonAddressArray(earlierPlan, ".implementation");
        for (uint256 i; i < labels.length; ++i) {
            if (keccak256(bytes(labels[i])) == keccak256(bytes(label))) return implementations[i];
        }
    }

    /// @notice Whether `implementation` holds the runtime code this build produces for `artefact`.
    /// @dev An immutable range must hold the implementation's own address, which is what
    ///      `UUPSUpgradeable.__self` holds and `vm.getDeployedCode` reports as zero. Code with
    ///      any other immutable value does not match, so an artefact that carries one needs its
    ///      own comparison. The trailing compiler metadata is left out, so a retry from a later
    ///      commit of the same logic still recognises its own earlier deployment.
    /// @param implementation Address whose runtime code is compared.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @return matches True when the logic is this build's.
    function _runsThisBuild(
        address implementation,
        string memory artefact
    )
        internal
        view
        returns (bool matches)
    {
        bytes memory built = vm.getDeployedCode(artefact);
        bytes memory deployed = implementation.code;
        if (deployed.length != built.length || built.length < 2) return false;

        ImmutableRef[] memory refs = _immutableRanges(artefact);
        for (uint256 i; i < refs.length; ++i) {
            if (refs[i].len != 32) return false;
            uint256 word;
            uint256 start = refs[i].start;
            assembly ("memory-safe") {
                word := mload(add(add(deployed, 0x20), start))
                mstore(add(add(deployed, 0x20), start), 0)
            }
            if (word != uint256(uint160(implementation))) return false;
        }

        uint256 metadataLength = (uint256(uint8(built[built.length - 2])) << 8)
            | uint256(uint8(built[built.length - 1]));
        if (metadataLength + 2 > built.length) return false;
        uint256 logicLength = built.length - 2 - metadataLength;
        bytes32 deployedLogic;
        bytes32 builtLogic;
        assembly ("memory-safe") {
            deployedLogic := keccak256(add(deployed, 0x20), logicLength)
            builtLogic := keccak256(add(built, 0x20), logicLength)
        }
        return deployedLogic == builtLogic;
    }

    /// @notice The implementation a proxy or a beacon serves.
    /// @param target Proxy or beacon to read.
    /// @param beacon True when `target` is a beacon.
    /// @return implementation Current implementation address.
    function _served(address target, bool beacon) internal view returns (address implementation) {
        implementation =
            beacon ? UpgradeableBeacon(target).implementation() : _implementationOf(target);
    }

    /// @notice Reads the implementation behind an ERC-1967 proxy.
    /// @param proxy Proxy to read.
    /// @return implementation Current implementation address.
    function _implementationOf(address proxy) internal view returns (address implementation) {
        implementation = address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }
}
