// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {console} from "forge-std/Script.sol";
import {Options} from "openzeppelin-foundry-upgrades/Options.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";

import {WireDeployments} from "./WireDeployments.s.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {ISystem} from "../../contracts/external/revive/ISystem.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";

/// @title RootUpgrade
/// @notice Shared body of the steps that change Paseo Asset Hub Next, whose contracts accept
///         Root alone. A step deploys what any account may deploy, and writes the calls Root has
///         to make as a plan.
/// @dev Root is a Substrate origin, so no key a script holds can broadcast a governance call. A
///      step therefore has two halves. The broadcast half deploys implementations, which is
///      permissionless. The plan half lists, in order, every `(dest, data)` pair Root dispatches
///      as a `Revive.call`. `scripts/js/root-call.mjs` turns a plan into one `Utility.batch_all`,
///      dry-runs it as Root against the live chain and prints the call to hand to the account
///      that can dispatch as Root.
///
///      Before a plan is written, the step applies it to the simulated chain state with
///      `ISystem.callerIsRoot` answering true, and checks the result. A plan that would revert,
///      or leave a proxy on other code than this build, never reaches the disk.
///
///      A plan is the record a rollback and the verification read: it names each proxy with the
///      implementation it ran before and the one it runs after.
/// @custom:security-contact admin@parity.io
abstract contract RootUpgrade is WireDeployments {
    /// @notice Chain id of Paseo Asset Hub Next, the only network these steps describe.
    uint256 internal constant PASEO_CHAIN_ID = 420420417;

    /// @notice Folder the plans are written to, one subfolder per network.
    string internal constant PLAN_FOLDER = "root-calls";

    /// @notice Name of the plan this run writes, which is the name of its script.
    string internal planName;

    /// @notice Contract each planned call targets, in dispatch order.
    address[] internal planDest;

    /// @notice Calldata of each planned call.
    bytes[] internal planData;

    /// @notice What each planned call does, for the operator who reads the plan.
    string[] internal planNote;

    /// @notice Manifest label of each proxy the plan upgrades, in upgrade order.
    string[] internal planLabel;

    /// @notice Each proxy the plan upgrades.
    address[] internal planProxy;

    /// @notice Implementation each proxy runs once the plan is dispatched.
    address[] internal planImplementation;

    /// @notice Implementation each proxy runs before the plan, which a rollback returns it to.
    address[] internal planPrevious;

    /// @notice Release the plan declares, or empty when it declares none.
    string internal planVersion;

    /// @notice Plan an earlier run of the same step wrote, or empty.
    string private earlierPlan;

    /// @notice Starts a plan: checks the network, loads the manifest and reads the plan an
    ///         earlier run of this step wrote.
    /// @param name Name of the step, which names the plan file.
    function _begin(string memory name) internal {
        require(block.chainid == PASEO_CHAIN_ID, "RootUpgrade: Paseo Asset Hub Next only");
        initDeployment(networkFolder(), vm.toString(block.chainid));
        planName = name;
        string memory path = _planPath(name);
        if (vm.exists(path)) earlierPlan = vm.readFile(path);
    }

    /// @notice Appends one call for Root to the plan.
    /// @param dest Contract Root calls. It must be the dotNS contract itself: a Root call
    ///        relayed through another contract reaches the gate with the relay as its caller.
    /// @param data Calldata of the call.
    /// @param note What the call does.
    function _planCall(address dest, bytes memory data, string memory note) internal {
        planDest.push(dest);
        planData.push(data);
        planNote.push(note);
    }

    /// @notice Plans the upgrade of the proxy recorded under `label` to this build of `label`.
    /// @dev The layout diff against `<label>Old` runs first, so an incompatible layout aborts
    ///      before anything is broadcast. A proxy that already runs this build plans nothing. The
    ///      implementation an earlier run deployed is used again, so a step that is run twice
    ///      writes the same plan.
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

        address implementation = _earlierImplementation(label);
        if (implementation == address(0) || !_runsThisBuild(implementation, artefact)) {
            vm.startBroadcast(deployer);
            implementation = Upgrades.deployImplementation(artefact, opts);
            vm.stopBroadcast();
        }

        planLabel.push(label);
        planProxy.push(proxy);
        planImplementation.push(implementation);
        planPrevious.push(previous);
        _planCall(
            proxy,
            abi.encodeCall(UUPSUpgradeable.upgradeToAndCall, (implementation, upgradeCall)),
            string.concat("upgrade ", label, " to ", vm.toString(implementation))
        );
        console.log("  planned upgrade", label, implementation);
        return true;
    }

    /// @notice Plans the declaration of the release: every codehash that differs from the code
    ///         its key executes once the plan is dispatched, then the version.
    /// @dev A key the manifest names and the registry leaves unset is set first. A key that
    ///      points away from the manifest reverts, because declaring over it would hide drift.
    ///      The version is a claim about the whole deployment, so it comes last.
    /// @param tag Bare semver the registry stores, for example `2.0.1`.
    function _planDeclarations(string memory tag) internal {
        Addresses memory addr = _loadAddresses();
        IDotnsProtocolRegistry registry = IDotnsProtocolRegistry(addr.protocolRegistry);
        RegistryEntry[] memory entries = _registryEntries(addr);

        for (uint256 i; i < entries.length; ++i) {
            address current = registry.get(entries[i].key);
            if (current == address(0)) {
                _planCall(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.set, (entries[i].key, entries[i].target)),
                    string.concat("set the ", entries[i].label, " key")
                );
            } else {
                require(
                    current == entries[i].target,
                    string.concat(
                        "RootUpgrade: key ", entries[i].label, " points away from the manifest"
                    )
                );
            }

            bytes32 codehash = _plannedCodehash(entries[i].target);
            if (registry.expectedCodehash(entries[i].key) != codehash) {
                _planCall(
                    addr.protocolRegistry,
                    abi.encodeCall(registry.setExpectedCodehash, (entries[i].key, codehash)),
                    string.concat("declare the codehash of ", entries[i].label)
                );
            }
        }

        if (keccak256(bytes(registry.protocolVersion())) != keccak256(bytes(tag))) {
            _planCall(
                addr.protocolRegistry,
                abi.encodeCall(registry.setProtocolVersion, (tag)),
                string.concat("declare release ", tag)
            );
        }
        planVersion = tag;
    }

    /// @notice Applies the plan to the simulated state as Root, checks the result and writes the
    ///         plan.
    function _finish() internal {
        _simulate();
        _requireApplied();
        _writePlan();
        console.log("=== plan complete:", planName, "===");
        console.log("  calls for Root:", planDest.length);
    }

    /// @notice Runs every planned call against the simulated state with Root as the caller.
    /// @dev The revive System precompile is mocked from here on, so each gate sees Root. The calls
    ///      are simulated and never broadcast.
    function _simulate() internal {
        vm.mockCall(
            DotnsConstants.REVIVE_SYSTEM,
            abi.encodeWithSelector(ISystem.callerIsRoot.selector),
            abi.encode(true)
        );
        for (uint256 i; i < planDest.length; ++i) {
            (bool ok, bytes memory returned) = planDest[i].call(planData[i]);
            if (!ok) {
                console.log("  planned call reverts:", planNote[i]);
                assembly ("memory-safe") {
                    revert(add(returned, 0x20), mload(returned))
                }
            }
        }
    }

    /// @notice Reverts unless the state holds what the plan describes: each proxy on its planned
    ///         implementation, and, for a plan that declares a release, a deployment that verifies
    ///         under that version.
    function _requireApplied() internal view {
        for (uint256 i; i < planProxy.length; ++i) {
            require(
                _implementationOf(planProxy[i]) == planImplementation[i],
                string.concat("RootUpgrade: implementation did not move for ", planLabel[i])
            );
        }
        if (bytes(planVersion).length == 0) return;

        Addresses memory addr = _loadAddresses();
        _verifyDeployment(addr, address(0));
        require(
            keccak256(bytes(IDotnsProtocolRegistry(addr.protocolRegistry).protocolVersion()))
                == keccak256(bytes(planVersion)),
            "RootUpgrade: declared version does not match the plan"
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
        planName = name;
        planDest = vm.parseJsonAddressArray(json, ".dest");
        planData = vm.parseJsonBytesArray(json, ".data");
        planNote = vm.parseJsonStringArray(json, ".note");
        planLabel = vm.parseJsonStringArray(json, ".label");
        planProxy = vm.parseJsonAddressArray(json, ".proxy");
        planImplementation = vm.parseJsonAddressArray(json, ".implementation");
        planPrevious = vm.parseJsonAddressArray(json, ".previous");
        planVersion = vm.parseJsonString(json, ".protocolVersion");
    }

    /// @notice Writes the plan to `root-calls/<network>/<name>.json`.
    /// @dev Every list is positional: entry `i` of `dest`, `data` and `note` is one call, and
    ///      entry `i` of `label`, `proxy`, `implementation` and `previous` is one upgrade.
    function _writePlan() internal virtual {
        string memory object = "rootPlan";
        vm.serializeUint(object, "chainId", block.chainid);
        vm.serializeString(object, "script", planName);
        vm.serializeString(object, "protocolVersion", planVersion);
        vm.serializeAddress(object, "dest", planDest);
        vm.serializeBytes(object, "data", planData);
        vm.serializeString(object, "note", planNote);
        vm.serializeString(object, "label", planLabel);
        vm.serializeAddress(object, "proxy", planProxy);
        vm.serializeAddress(object, "implementation", planImplementation);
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

    /// @notice Whether a proxy on `implementation` needs no upgrade to this build of `artefact`.
    /// @param implementation Implementation the proxy runs now.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @return upgraded True when the proxy already runs this build.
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

    /// @notice Implementation an earlier run of this step deployed for `label`.
    /// @param label Manifest label of the proxy.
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
    /// @dev Immutable ranges are zeroed on the deployed side, because `UUPSUpgradeable.__self`
    ///      holds the implementation's own address and `vm.getDeployedCode` reports it as zero.
    ///      The trailing compiler metadata is left out, so a retry from a later commit of the
    ///      same logic still recognises its own earlier deployment.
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
            for (uint256 k; k < refs[i].len; ++k) {
                deployed[refs[i].start + k] = 0;
            }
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

    /// @notice Reads the implementation behind an ERC-1967 proxy.
    /// @param proxy Proxy to read.
    /// @return implementation Current implementation address.
    function _implementationOf(address proxy) internal view returns (address implementation) {
        implementation = address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }
}
