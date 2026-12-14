// SPDX-License-Identifier: MIT
pragma solidity ^0.8.34;

import {Script, console} from "forge-std/Script.sol";
import {Options} from "openzeppelin-foundry-upgrades/Options.sol";
import {Upgrades} from "openzeppelin-foundry-upgrades/Upgrades.sol";
import {UpgradeableBeacon} from "@openzeppelin/contracts/proxy/beacon/UpgradeableBeacon.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

import {Create3Factory} from "../../contracts/deploy/Create3Factory.sol";
import {IDotnsProtocolRegistry} from "../../contracts/registry/IDotnsProtocolRegistry.sol";
import {IStoreFactory} from "../../contracts/store/IStoreFactory.sol";
import {DotnsConstants} from "../../contracts/utils/DotnsConstants.sol";
import {Create3FactoryCode} from "./Create3FactoryCode.sol";
import {DeploymentNetwork} from "./DeploymentNetwork.sol";

/// @title BaseDeployer
/// @notice Shared base for the dotNS deploy pipeline. Each concrete stage
///         script reads the manifest from disk (populated by prior stages),
///         deploys its own proxies in its own forge-script process, and writes
///         the updated manifest back.
/// @dev The pipeline is split across separate `forge script` invocations so
///      each OpenZeppelin upgrade-safety validation runs in a fresh EVM
///      simulation. EVM memory gas is quadratic, and a monolithic script
///      accumulates it across every validator FFI call until the block gas
///      limit is hit. Separate processes side-step the accumulation entirely
///      without skipping any OZ check.
/// @custom:security-contact admin@parity.io
abstract contract BaseDeployer is Script {
    /// @notice Codehash of the CREATE3 factory Paseo Asset Hub Next runs.
    bytes32 internal constant PASEO_FACTORY_CODEHASH =
        0xcc57cdf60c4ab053bf6d5f35c516fb8d33dac07eb8f3fbf0a739bc68e36d208e;

    /// @notice JSON object key used internally by the `vm.serializeAddress`
    ///         helper. The value is arbitrary; it only has to be stable across
    ///         successive calls within the same run.
    string internal constant MANIFEST_OBJECT_KEY = "dotns.manifest";

    /// @notice Namespace for all dotNS CREATE3 salts.
    /// @dev Do not include the chain ID: the deployment goal is identical
    ///      addresses for identical bytecode and constructor data on every
    ///      chain. Bump this value only when intentionally moving the whole
    ///      deployment address set.
    string internal constant CREATE3_SALT_NAMESPACE = "dotns.create3.v1";

    /// @notice Artefact backing both store beacons.
    string internal constant BEACON_ARTEFACT = "UpgradeableBeacon.sol:UpgradeableBeacon";

    /// @notice ERC1967 implementation storage slot,
    ///         `bytes32(uint256(keccak256("eip1967.proxy.implementation")) - 1)`.
    bytes32 internal constant ERC1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    /// @notice One immutable range in a contract's runtime code, as the compiler recorded it.
    /// @dev Field order matches the JSON keys `parseJson` decodes positionally: length, start.
    struct ImmutableRef {
        uint256 len;
        uint256 start;
    }

    /// @notice Broadcaster of the deploy currently in progress, or zero outside a broadcast.
    /// @dev Read by @custom:function _deployReference so comparison copies are not broadcast.
    address private _activeBroadcaster;

    /// @notice Optional in-memory override used by tests and custom scripts.
    address private create3FactoryOverride;

    /// @notice In-memory JSON string representing the full deployment manifest
    ///         accumulated across this stage's calls to `logDeployment`.
    string private manifestJson;

    /// @notice Disk path the current stage reads from and writes to. Populated
    ///         by `initDeployment`.
    string private manifestPath;

    /// @notice Resolves the manifest subdirectory for the network being
    ///         deployed to, honouring an explicit `DEPLOYMENT_NETWORK` override.
    /// @dev Distinct chains can present the same `block.chainid` (for example a
    ///      previewnet and a next environment both reached through the local
    ///      ETH-RPC adapter). Chain id alone then aliases their manifests onto
    ///      one file, so a later deploy silently overwrites an earlier one.
    ///      Setting `DEPLOYMENT_NETWORK` names the subdirectory explicitly so
    ///      each upstream keeps its own manifest; when it is unset the mapping
    ///      falls back to the chain-id default in `DeploymentNetwork.folder`.
    ///      The deploy runner exports the same variable so its manifest path
    ///      stays in step with the one resolved here.
    /// @return subdirectory Folder under `deployments/` for the current network.
    function networkFolder() internal view returns (string memory subdirectory) {
        subdirectory = vm.envOr("DEPLOYMENT_NETWORK", DeploymentNetwork.folder(block.chainid));
    }

    /// @notice Resolves the bare TLD label to initialise the protocol registry with.
    /// @dev Read from `DOTNS_TLD` because distinct networks can share one `block.chainid`, so the
    ///      TLD cannot be keyed off the chain id. Operators set `DOTNS_TLD=paseo` (or `testnet`,
    ///      `dot`) per deployment; it is required, with no default, so an unset or empty value
    ///      aborts the deploy rather than silently landing the wrong TLD, which no setter can
    ///      correct afterwards. The label is passed straight into
    ///      `DotnsProtocolRegistry.initialize`, which validates it as a single DNS label.
    /// @return label Bare TLD label without the leading dot.
    function tldLabel() internal view returns (string memory label) {
        label = vm.envString("DOTNS_TLD");
        require(
            bytes(label).length != 0, "DOTNS_TLD must be set to a bare TLD label (for example dot)"
        );
    }

    /// @notice Loads the existing deployment manifest for `(subdirectory, filename)`
    ///         if one exists; otherwise begins a fresh in-memory object. Every
    ///         stage must call this first so subsequent `_readAddress` / `logDeployment`
    ///         calls see the correct baseline.
    /// @dev The disk format is `{"ContractName": "0x..."}`. Using foundry's
    ///      native serializer keeps parsing and writing symmetric: the same
    ///      `vm.serializeAddress` value feeds both `vm.writeFile` and
    ///      `vm.parseJsonAddress`.
    /// @param subdirectory Network-specific folder under `deployments/`.
    /// @param filename Stem of the manifest file (for example `block.chainid`).
    function initDeployment(string memory subdirectory, string memory filename) internal {
        manifestPath = _deploymentPath(subdirectory, filename);

        if (vm.exists(manifestPath)) {
            // Prime foundry's internal serializer with every existing entry so
            // subsequent `logDeployment` calls extend the object rather than
            // replace it. `vm.serializeAddress` tracks an object per string
            // key; the FIRST call with a given key starts a fresh object, so
            // we have to re-insert every prior address before the first new
            // log.
            // forge-lint: disable-next-line(unsafe-cheatcode)
            string memory priorJson = vm.readFile(manifestPath);
            string[] memory names = vm.parseJsonKeys(priorJson, "$");

            for (uint256 i = 0; i < names.length; ++i) {
                address addr = vm.parseJsonAddress(priorJson, string.concat(".", names[i]));
                manifestJson = vm.serializeAddress(MANIFEST_OBJECT_KEY, names[i], addr);
            }
            if (names.length == 0) {
                manifestJson = vm.serializeAddress(MANIFEST_OBJECT_KEY, "_seed", address(0));
            }
        } else {
            // `vm.serializeAddress` requires at least one write before it will
            // emit a valid object. We seed with a sentinel address(0) under
            // a reserved key so subsequent writes have a base to extend.
            manifestJson = vm.serializeAddress(MANIFEST_OBJECT_KEY, "_seed", address(0));
        }
    }

    /// @notice Appends a single `name => address` entry to the in-memory manifest.
    /// @dev Overwrites any existing entry under the same name. Stages should
    ///      not reuse names across contracts; the wire stage relies on stable
    ///      naming to look up prior-stage addresses.
    /// @param name Label under which the address is recorded.
    /// @param addr Proxy or contract address to record.
    function logDeployment(string memory name, address addr) internal {
        _requireContract(name, addr);
        manifestJson = vm.serializeAddress(MANIFEST_OBJECT_KEY, name, addr);
    }

    /// @notice Writes the accumulated manifest to disk. Idempotent within a
    ///         stage (safe to call once at the end of `run()`).
    function saveDeployments() internal {
        string[] memory mkdirInputs = new string[](3);
        mkdirInputs[0] = "mkdir";
        mkdirInputs[1] = "-p";
        mkdirInputs[2] = _parentDirectory(manifestPath);
        // forge-lint: disable-next-line(unsafe-cheatcode)
        vm.ffi(mkdirInputs);

        // forge-lint: disable-next-line(unsafe-cheatcode)
        vm.writeFile(manifestPath, manifestJson);
    }

    /// @notice Reads an address recorded by a prior stage from the manifest on
    ///         disk. Useful for wire-up stages that must see every proxy the
    ///         earlier stages deployed.
    /// @dev Reverts if the name is not present. Callers should call
    ///      `initDeployment` first so the manifest path is resolved.
    /// @param name The label under which the target address was recorded.
    /// @return addr The recorded address.
    function _readAddress(string memory name) internal view returns (address addr) {
        string memory key = string.concat(".", name);
        addr = vm.parseJsonAddress(manifestJson, key);
        _requireContract(name, addr);
    }

    function _requireContract(string memory name, address addr) internal view {
        require(addr != address(0), string.concat(name, ": zero address"));
        require(addr.code.length != 0, string.concat(name, ": no code"));
    }

    /// @notice The factory points at this release's protocol registry, and the store beacons
    ///         point at this release's store implementations and are owned by the factory.
    /// @dev The things the CREATE3 occupancy check cannot assert. `StoreFactory` is a UUPS proxy,
    ///      and a proxy's runtime code is the same whatever it delegates to and whatever its
    ///      initialiser wrote, so an occupant compared against this run's artefact matches on
    ///      code alone. Its configuration lives in proxy storage and has to be read back: the
    ///      registry pointer here, the owner in the caller's ownership assertions, and the
    ///      beacons, which the initialiser mints and a squatter therefore chooses.
    ///      `LabelStore` and `UserStore` carry no immutables, so their runtime code compares
    ///      exactly, apart from the compiler metadata (see `_runsBuildOf`).
    /// @dev The beacon contracts themselves are pinned by their code first. Without that, the
    ///      checks below only prove that whatever sits at those addresses answered `owner()` and
    ///      `implementation()` the way this stage wanted at verification time; a bespoke contract
    ///      can do that and return something else afterwards. `UpgradeableBeacon` carries no
    ///      immutables, so its code compares exactly, apart from the compiler metadata, and the
    ///      topology cannot be faked.
    /// @dev Beacon ownership is asserted too. `upgradeLabelStoreImplementation` is
    ///      `onlyRootOrOwner` on the factory and the beacons are constructed as owned by it, so a
    ///      beacon owned by anything else leaves every store on the network following an
    ///      implementation that governance can never rotate.
    /// @param storeFactory The deployed store factory.
    /// @param protocolRegistry The protocol registry this run wired, which the factory must
    ///        already point at.
    function _verifyStoreImplementations(
        address storeFactory,
        address protocolRegistry
    )
        internal
        view
    {
        require(
            IStoreFactory(storeFactory).protocolRegistry() == protocolRegistry,
            "StoreFactory: wrong protocol registry"
        );

        address labelBeacon = IStoreFactory(storeFactory).labelStoreBeacon();
        address userBeacon = IStoreFactory(storeFactory).userStoreBeacon();

        bytes memory beaconCode = vm.getDeployedCode(BEACON_ARTEFACT);
        require(_runsBuildOf(labelBeacon, beaconCode), "LabelStoreBeacon: unexpected beacon code");
        require(_runsBuildOf(userBeacon, beaconCode), "UserStoreBeacon: unexpected beacon code");

        require(
            UpgradeableBeacon(labelBeacon).owner() == storeFactory,
            "LabelStoreBeacon: not owned by the factory"
        );
        require(
            UpgradeableBeacon(userBeacon).owner() == storeFactory,
            "UserStoreBeacon: not owned by the factory"
        );

        require(
            _runsBuildOf(
                UpgradeableBeacon(labelBeacon).implementation(),
                vm.getDeployedCode("LabelStore.sol:LabelStore")
            ),
            "LabelStoreBeacon: unexpected implementation"
        );
        require(
            _runsBuildOf(
                UpgradeableBeacon(userBeacon).implementation(),
                vm.getDeployedCode("UserStore.sol:UserStore")
            ),
            "UserStoreBeacon: unexpected implementation"
        );

        console.log("  ok  store beacons and implementations");
    }

    /// @notice Whether `target` runs `built`, an artefact's runtime code from this build, apart
    ///         from the compiler metadata.
    /// @dev Solidity appends CBOR metadata to the runtime code and stores its length in the last
    ///      two bytes. The metadata hashes the sources and the compiler settings, so an edit to
    ///      them, comments included, changes it without changing what runs, and code an earlier
    ///      build of the same logic deployed still matches. Every byte before the metadata, the
    ///      total length and the length bytes must be equal. For an artefact that deploys no
    ///      other contract, nothing else carries metadata.
    /// @param target Address whose runtime code is checked.
    /// @param built Runtime code the target must match, from `vm.getDeployedCode`.
    function _runsBuildOf(address target, bytes memory built) internal view returns (bool) {
        bytes memory deployed = target.code;
        if (deployed.length != built.length || built.length < 2) return false;
        uint256 metadataLength = (uint256(uint8(built[built.length - 2])) << 8)
            | uint256(uint8(built[built.length - 1]));
        if (metadataLength + 2 > built.length) return false;
        if (
            deployed[built.length - 2] != built[built.length - 2]
                || deployed[built.length - 1] != built[built.length - 1]
        ) return false;
        uint256 logicLength = built.length - 2 - metadataLength;
        bytes32 deployedLogic;
        bytes32 builtLogic;
        assembly ("memory-safe") {
            deployedLogic := keccak256(add(deployed, 0x20), logicLength)
            builtLogic := keccak256(add(built, 0x20), logicLength)
        }
        return deployedLogic == builtLogic;
    }

    /// @notice Reverts unless the protocol registry at `protocolRegistry` is owned by `owner` and
    ///         holds this run's TLD.
    /// @dev An adopted proxy skips its initialiser, so these are the values someone else may
    ///      have chosen. Both are fixed at initialisation or by the owner, and every other
    ///      contract resolves through the registry, so they bind the whole deployment.
    function _requireRegistryConfig(address protocolRegistry, address owner) internal view {
        require(Ownable(protocolRegistry).owner() == owner, "ProtocolRegistry: wrong owner");
        require(
            keccak256(bytes(IDotnsProtocolRegistry(protocolRegistry).tld()))
                == keccak256(bytes(string.concat(".", tldLabel()))),
            "ProtocolRegistry: wrong TLD"
        );
    }

    /// @notice Deploys a UUPS implementation and ERC1967 proxy through CREATE3
    ///         inside its own broadcast scope, labels the proxy for trace
    ///         readability, and records it on the manifest.
    /// @dev Full OZ upgrade-safety validation runs on every call. The helper
    ///      exists so every stage script shares one canonical deploy shape
    ///      rather than repeating the validation, broadcast, label, and log
    ///      sequence. Salts are derived from a stable dotNS namespace plus the
    ///      manifest label, so addresses stay the same across chains as long as
    ///      the deployer, bytecode, constructor args, and label remain stable.
    /// @param owner Broadcasting account; becomes the proxy owner.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @param initialiserCalldata ABI-encoded initialiser call.
    /// @param label Trace / manifest identifier.
    /// @return proxy Address of the deployed UUPS proxy.
    function _broadcastDeployUups(
        address owner,
        string memory artefact,
        bytes memory initialiserCalldata,
        string memory label
    )
        internal
        returns (address proxy)
    {
        Options memory opts;
        Upgrades.validateImplementation(artefact, opts);

        vm.startBroadcast(owner);
        _activeBroadcaster = owner;
        // `UUPSUpgradeable` holds `address private immutable __self = address(this)`, so an
        // implementation's runtime code varies with its address. Both legs are matched with the
        // immutable ranges masked, which handles that without weakening the check.
        (address implementation, bool implementationExisted) =
            _deployCreate3(artefact, opts.constructorData, _create3Salt(label, "implementation"));
        bool proxyExisted;
        (proxy, proxyExisted) = _deployCreate3(
            "ERC1967Proxy.sol:ERC1967Proxy",
            abi.encode(implementation, initialiserCalldata),
            _create3Salt(label, "proxy")
        );
        // The two legs are deployed together, so a first run finds neither present
        // and a resumed run finds both. An implementation present without its proxy
        // is neither, and this run would otherwise point a new proxy at it. Recover
        // by bumping DOTNS_SALT_VERSION.
        require(
            !implementationExisted || proxyExisted,
            string.concat(
                label,
                ": implementation address already occupied while its proxy is absent. ",
                "Bump DOTNS_SALT_VERSION to deploy at fresh addresses."
            )
        );
        // The initialiser ran inside the proxy constructor above, so there is no window
        // between deployment and initialisation for a third party to claim ownership.
        if (proxyExisted && initialiserCalldata.length != 0) {
            // The proxy keeps the configuration its first deploy set, so every
            // initialiser argument computed for this run is discarded. CREATE3 is
            // permissionless, so the proxy may also belong to someone else: a
            // third party can deploy the genuine implementation at this address
            // with its own initialiser arguments, such as a foreign protocol
            // registry. Adopting needs an explicit DOTNS_RESUME=true, and
            // WireDeployments then checks every registry pointer.
            if (!vm.envOr("DOTNS_RESUME", false)) {
                // Foundry keeps a broadcast open across a revert, so close it first.
                _activeBroadcaster = address(0);
                vm.stopBroadcast();
                revert(
                    string.concat(
                        label,
                        ": proxy already deployed. Set DOTNS_RESUME=true to adopt it when resuming ",
                        "this deployment, or bump DOTNS_SALT_VERSION."
                    )
                );
            }
            console.log("WARNING: adopted existing proxy, initialiser skipped for", label);
            console.log("         its configuration is checked against this run's inputs later");
        }
        _activeBroadcaster = address(0);
        vm.stopBroadcast();
        // Confirms the proxy delegates to the implementation this run deployed. Read
        // from storage rather than through a call, so the answer comes from the slot
        // itself rather than from the code at that address.
        require(
            address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))))
                == implementation,
            string.concat(label, ": proxy does not delegate to this run's implementation")
        );
        vm.label(proxy, label);
        logDeployment(label, proxy);
    }

    /// @notice Deploys a non-upgradeable contract with CREATE3 in a broadcast
    ///         scope, labels it, and records it in the manifest.
    /// @param owner Broadcasting account.
    /// @param artefact Fully-qualified artefact name.
    /// @param constructorData ABI-encoded constructor arguments.
    /// @param label Trace / manifest identifier.
    /// @return deployed Address of the deployed contract.
    function _broadcastDeployCreate3(
        address owner,
        string memory artefact,
        bytes memory constructorData,
        string memory label
    )
        internal
        returns (address deployed)
    {
        deployed = _broadcastDeployCreate3(
            owner, artefact, constructorData, label, _create3Salt(label, "contract")
        );
    }

    /// @notice Deploys a non-upgradeable contract with CREATE3 at an explicit salt in a broadcast
    ///         scope, labels it, and records it in the manifest.
    /// @dev For a contract whose default salt is already spent on the target network, so its
    ///      replacement needs an address of its own.
    /// @param owner Broadcasting account.
    /// @param artefact Fully-qualified artefact name.
    /// @param constructorData ABI-encoded constructor arguments.
    /// @param label Trace / manifest identifier.
    /// @param salt CREATE3 salt to deploy at.
    /// @return deployed Address of the deployed contract.
    function _broadcastDeployCreate3(
        address owner,
        string memory artefact,
        bytes memory constructorData,
        string memory label,
        bytes32 salt
    )
        internal
        returns (address deployed)
    {
        vm.startBroadcast(owner);
        _activeBroadcaster = owner;
        (deployed,) = _deployCreate3(artefact, constructorData, salt);
        _activeBroadcaster = address(0);
        vm.stopBroadcast();
        vm.label(deployed, label);
        logDeployment(label, deployed);
    }

    /// @notice Ensures the CREATE3 factory exists and primes it as the in-memory
    ///         override for the remainder of this process, reusing a pre-deployed
    ///         factory when one is configured.
    /// @dev Every dotNS address is a pure function of the factory address and a
    ///      stable salt, and the factory address is `keccak(deployer, nonce)`. A
    ///      freshly minted factory from a key whose nonce is not fixed
    ///      therefore lands at a new address and shifts every downstream CREATE3
    ///      address with it, which is why a key that also runs upgrades cannot
    ///      keep addresses stable across chain resets. Deploy the factory once
    ///      from a single-purpose key at nonce 0 (see `DeployCreate3Factory`) and
    ///      pass its address as `CREATE3_FACTORY`; every pipeline run then reuses
    ///      that factory instead of minting one, so the shared deployer's nonce
    ///      no longer affects any address. With `CREATE3_FACTORY` unset the
    ///      factory is minted here as before.
    /// @param owner Broadcasting account; deploys the factory only when none is
    ///        configured.
    /// @return factory Address of the reused or freshly deployed CREATE3 factory.
    function _ensureCreate3Factory(address owner) internal returns (address factory) {
        factory = _configuredCreate3Factory();
        if (factory != address(0)) {
            _adoptCreate3Factory(factory);
        } else {
            factory = _bootstrapCreate3Factory(owner);
        }
    }

    /// @notice Returns the pre-deployed CREATE3 factory address supplied through
    ///         the `CREATE3_FACTORY` environment variable, or the zero address
    ///         when the pipeline should mint its own.
    /// @return configured Configured factory address, or `address(0)` when unset.
    function _configuredCreate3Factory() internal view returns (address configured) {
        configured = vm.envOr("CREATE3_FACTORY", address(0));
    }

    /// @notice Mints a fresh CREATE3 factory and primes it as the in-memory
    ///         override for the remainder of this process.
    /// @dev Bootstrap step for the first deploy stage: the factory cannot deploy
    ///      itself, and it must exist before any CREATE3 deploy, including the
    ///      protocol registry's own. The minted address is nonce-derived, so this
    ///      path only reproduces the same address when `owner` is at the same
    ///      nonce as the original deploy; prefer reuse via `_ensureCreate3Factory`
    ///      for stable addresses across resets.
    /// @param owner Broadcasting account; deploys and is recorded as the factory.
    /// @return factory Address of the freshly deployed CREATE3 factory.
    function _bootstrapCreate3Factory(address owner) internal returns (address factory) {
        vm.startBroadcast(owner);
        _activeBroadcaster = owner;
        factory = Create3FactoryCode.deploy();
        _activeBroadcaster = address(0);
        vm.stopBroadcast();
        console.log("WARNING: minted a nonce-derived CREATE3 factory at", factory);
        console.log(
            "  Its address depends on the deployer nonce and is NOT reproducible across chain"
        );
        console.log(
            "  resets. To pin every dotNS address, set CREATE3_FACTORY (or run deploy:all)."
        );
        _adoptCreate3Factory(factory);
    }

    /// @notice Primes `factory` as the in-memory override, labels it, and records
    ///         it on the manifest. Shared by the reuse and mint paths.
    /// @dev Reverts when `factory` has no code, so a mistyped or wrong-chain
    ///      `CREATE3_FACTORY` fails fast instead of producing a deploy against a
    ///      non-existent factory, and when its code is not the canonical factory code in
    ///      `Create3FactoryCode`.
    /// @param factory CREATE3 factory address to adopt for this process.
    function _adoptCreate3Factory(address factory) internal {
        require(factory.code.length != 0, "Create3Factory: no code at factory address");
        // Any contract can sit at a configured address; only the genuine factory derives the
        // addresses this pipeline predicts and deploys to.
        require(
            _isFactoryCode(factory.codehash),
            "Create3Factory: code at factory address is not the canonical factory code"
        );
        _setCreate3Factory(factory);
        vm.label(factory, "Create3Factory");
        logDeployment("Create3Factory", factory);
    }

    /// @notice Records the CREATE3 factory under `DotnsConstants.CREATE3_FACTORY`
    ///         on the protocol registry so every later stage resolves it from the
    ///         registry rather than an environment variable.
    /// @param owner Broadcasting account; must own the protocol registry.
    /// @param protocolRegistry Protocol registry proxy address.
    /// @param factory CREATE3 factory address to record.
    function _registerCreate3Factory(
        address owner,
        address protocolRegistry,
        address factory
    )
        internal
    {
        vm.startBroadcast(owner);
        _activeBroadcaster = owner;
        IDotnsProtocolRegistry(protocolRegistry).set(DotnsConstants.CREATE3_FACTORY, factory);
        _activeBroadcaster = address(0);
        vm.stopBroadcast();
    }

    /// @notice Sets the in-memory CREATE3 factory override used by the bootstrap
    ///         stage and tests. Passing `address(0)` clears the override so
    ///         resolution falls back to the protocol registry.
    /// @dev The factory's code is validated at the point of use in
    ///      `_create3Factory`, so this setter accepts any address.
    function _setCreate3Factory(address factory) internal {
        create3FactoryOverride = factory;
    }

    /// @notice Predicts the CREATE3 address used by the deterministic deploy
    ///         helpers for the same inputs.
    function _predictCreate3(
        string memory label,
        string memory kind
    )
        internal
        view
        returns (address predicted)
    {
        predicted = _create3Factory().predict(_create3Salt(label, kind));
    }

    /// @notice Deploys `artefact` at its CREATE3 address, or adopts that address
    ///         when it already holds this artefact's code, so a re-run resumes.
    /// @dev Adoption requires the occupant's runtime code to match the artefact this run would
    ///      deploy; anything else reverts. "Match" is not always byte equality: an artefact
    ///      carrying immutables differs on every honest deploy wherever its constructor wrote an
    ///      address, so @custom:function _requireExpectedCode compares only the bytes those
    ///      constructor arguments determine. A resumed run adopts without further input either
    ///      way.
    /// @return deployed The CREATE3 address of the contract.
    /// @return existed True when the target already held this artefact's code.
    function _deployCreate3(
        string memory artefact,
        bytes memory constructorData,
        bytes32 salt
    )
        internal
        returns (address deployed, bool existed)
    {
        address predicted = _create3Factory().predict(salt);
        if (predicted.code.length != 0) {
            _requireExpectedCode(artefact, constructorData, predicted);
            return (predicted, true);
        }

        deployed = _create3Factory().deploy(salt, _creationBytecode(artefact, constructorData));
        require(deployed == predicted, string.concat(artefact, ": CREATE3 deploy failed"));
    }

    /// @notice Reverts unless `occupant` holds the code this run would deploy for `artefact`.
    /// @dev Adoption is the dangerous path: a CREATE3 address can be occupied in advance by
    ///      anyone, since the factory is permissionless and the salts derive from public
    ///      constants. Exact codehash settles artefacts without immutables. Artefacts with
    ///      immutables have no fixed codehash, so they are compared against local reference
    ///      deploys built with this run's constructor arguments; see the comment in the body for
    ///      what that can and cannot assert.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @param constructorData ABI-encoded constructor arguments this run would deploy with.
    /// @param occupant Address already holding code at the predicted CREATE3 address.
    function _requireExpectedCode(
        string memory artefact,
        bytes memory constructorData,
        address occupant
    )
        internal
    {
        bytes memory occupantCode = occupant.code;

        // Artefacts without immutables match exactly, which covers `ERC1967Proxy` and every
        // plain contract. Taking this path first keeps the reference deploys below off the
        // common case, and in particular never re-runs a proxy's initialiser. An artefact with
        // immutables never takes it: `vm.getDeployedCode` zeroes them, so an occupant built
        // with zeroed immutables would match.
        // Read once per adoption: the artefact JSON is large, and a script's memory only grows.
        ImmutableRef[] memory refs = _immutableRanges(artefact);
        bool hasImmutables = refs.length != 0;
        if (!hasImmutables && keccak256(occupantCode) == keccak256(vm.getDeployedCode(artefact))) {
            return;
        }
        require(
            hasImmutables,
            string.concat(
                "Unexpected occupant at CREATE3 address for ",
                artefact,
                " (",
                vm.toString(occupant),
                "): runtime code differs from the artefact. Refusing to adopt code this run did ",
                "not deploy."
            )
        );

        // An artefact carrying immutables cannot be compared by codehash: its constructor bakes
        // values into the runtime code. Deploying the artefact twice, here, with this run's
        // constructor arguments separates the two kinds. Bytes that agree across both references
        // are what these arguments produce, and the occupant must match them: that is what
        // catches a real artefact deployed against an attacker's arguments. Bytes that differ
        // between the references are address-derived (`UUPSUpgradeable.__self`, or a beacon the
        // constructor deploys itself) and vary on every honest deploy, so they are left out of
        // the byte comparison and checked by @custom:function _requireAddressDerivedWords.
        bytes memory creationCode = _creationBytecode(artefact, constructorData);
        address firstCopy = _deployReference(creationCode);
        bytes memory first = firstCopy.code;
        bytes memory second = _deployReference(creationCode).code;

        require(
            occupantCode.length == first.length,
            string.concat(
                "Unexpected occupant at CREATE3 address for ",
                artefact,
                " (",
                vm.toString(occupant),
                "): runtime code length ",
                vm.toString(occupantCode.length),
                " does not match the expected ",
                vm.toString(first.length),
                ". Refusing to adopt code this run did not deploy."
            )
        );

        // Zero the address-derived ranges in both copies and compare once. Walking the arrays
        // byte by byte instead costs a `require` per byte over the whole runtime code, and
        // `require` evaluates its message eagerly, so every one of those iterations built a
        // string and called `vm.toString` three times. Memory growth is quadratic, and a large
        // implementation exhausted `memory_limit` before it could finish comparing.
        bool[] memory skip = _skipRanges(refs, first, second);
        _requireAddressDerivedWords(
            artefact, refs, occupant, occupantCode, firstCopy, first, second
        );
        for (uint256 i; i < first.length; ++i) {
            if (!skip[i]) continue;
            occupantCode[i] = 0;
            first[i] = 0;
        }
        if (keccak256(occupantCode) == keccak256(first)) return;

        // Only now, on the failure path, is it worth naming the offending byte. Both copies have
        // their skipped ranges zeroed, so the first difference is a real one.
        uint256 offset;
        for (uint256 i; i < first.length; ++i) {
            if (occupantCode[i] != first[i]) {
                offset = i;
                break;
            }
        }
        revert(
            string.concat(
                "Unexpected occupant at CREATE3 address for ",
                artefact,
                " (",
                vm.toString(occupant),
                "): runtime code differs at byte ",
                vm.toString(offset),
                " from the artefact this run would deploy with these constructor arguments. ",
                "Refusing to adopt code this run did not deploy."
            )
        );
    }

    /// @notice Flags the bytes of an immutable whose value came from the deploy address.
    /// @dev Whole ranges, never individual bytes. An immutable holding an address is a 32-byte
    ///      word of which 12 bytes are zero padding and the rest coincide between two unrelated
    ///      addresses about once every 256 bytes, so deciding byte by byte marks part of an
    ///      address-derived word as comparable and rejects an honest resume on the first
    ///      coincidence. The compiler records where each immutable sits; the two references say
    ///      which of those the deploy address moved.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @param first Runtime code of the first reference copy.
    /// @param second Runtime code of the second reference copy.
    /// @return skip One flag per byte, true where the byte must not be compared.
    function _addressDerivedRanges(
        string memory artefact,
        bytes memory first,
        bytes memory second
    )
        internal
        view
        returns (bool[] memory skip)
    {
        return _skipRanges(_immutableRanges(artefact), first, second);
    }

    /// @notice @custom:function _addressDerivedRanges over ranges already read.
    function _skipRanges(
        ImmutableRef[] memory refs,
        bytes memory first,
        bytes memory second
    )
        private
        pure
        returns (bool[] memory skip)
    {
        skip = new bool[](first.length);
        for (uint256 j; j < refs.length; ++j) {
            if (!_rangeDiffers(refs[j], first, second)) continue;
            for (uint256 k; k < refs[j].len; ++k) {
                skip[refs[j].start + k] = true;
            }
        }
    }

    /// @notice Reverts unless every address-derived immutable in `occupantCode` holds an
    ///         address an honest deploy at `occupant` would write there.
    /// @dev Skipping those words outright would let an occupant put anything in them. In the
    ///      reference copy each one holds either the copy's own address
    ///      (`UUPSUpgradeable.__self`), so the occupant's must hold its own, or an address the
    ///      constructor deployed (such as a beacon), so the occupant's must point at the same
    ///      code.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @param refs The artefact's immutable ranges.
    /// @param occupant Address already holding code at the predicted CREATE3 address.
    /// @param occupantCode Runtime code of `occupant`, before any masking.
    /// @param firstCopy Address of the first reference copy.
    /// @param first Runtime code of the first reference copy.
    /// @param second Runtime code of the second reference copy.
    function _requireAddressDerivedWords(
        string memory artefact,
        ImmutableRef[] memory refs,
        address occupant,
        bytes memory occupantCode,
        address firstCopy,
        bytes memory first,
        bytes memory second
    )
        internal
        view
    {
        for (uint256 j; j < refs.length; ++j) {
            if (!_rangeDiffers(refs[j], first, second)) continue;
            require(
                refs[j].len == 32 && refs[j].start + 32 <= occupantCode.length,
                string.concat(artefact, ": address-derived immutable is not one word")
            );
            address expected = _wordAt(first, refs[j].start);
            address actual = _wordAt(occupantCode, refs[j].start);
            if (expected == firstCopy) {
                require(
                    actual == occupant,
                    string.concat(
                        "Unexpected occupant at CREATE3 address for ",
                        artefact,
                        ": a self-address immutable holds ",
                        vm.toString(actual),
                        ". Refusing to adopt code this run did not deploy."
                    )
                );
            } else {
                require(
                    actual.code.length != 0 && actual.codehash == expected.codehash,
                    string.concat(
                        "Unexpected occupant at CREATE3 address for ",
                        artefact,
                        ": an address-derived immutable points at ",
                        vm.toString(actual),
                        ", whose code differs from the reference deploy. Refusing to adopt code ",
                        "this run did not deploy."
                    )
                );
            }
        }
    }

    /// @notice Every immutable range the compiler recorded for `artefact`.
    /// @param artefact Fully-qualified artefact name (`File.sol:Contract`).
    /// @return refs One entry per range; empty for an artefact without immutables.
    function _immutableRanges(string memory artefact)
        internal
        view
        returns (ImmutableRef[] memory refs)
    {
        string memory json = vm.readFile(_artefactPath(artefact));
        string memory root = "$.deployedBytecode.immutableReferences";

        // An artefact with no immutables serialises this as `{}` (or omits it), which
        // `parseJsonKeys` rejects rather than reporting as empty.
        string[] memory ids;
        try vm.parseJsonKeys(json, root) returns (string[] memory keys) {
            ids = keys;
        } catch {
            return refs;
        }

        uint256 total;
        ImmutableRef[][] memory perId = new ImmutableRef[][](ids.length);
        // Field order is the JSON key order `parseJson` decodes into: "length", then "start".
        for (uint256 i; i < ids.length; ++i) {
            perId[i] = abi.decode(
                vm.parseJson(json, string.concat(root, '["', ids[i], '"]')), (ImmutableRef[])
            );
            total += perId[i].length;
        }
        refs = new ImmutableRef[](total);
        uint256 n;
        for (uint256 i; i < perId.length; ++i) {
            for (uint256 j; j < perId[i].length; ++j) {
                refs[n++] = perId[i][j];
            }
        }
    }

    /// @notice Whether the two reference copies differ anywhere in `ref`, which marks the range
    ///         as written from the deploy address.
    function _rangeDiffers(
        ImmutableRef memory ref,
        bytes memory first,
        bytes memory second
    )
        private
        pure
        returns (bool differs)
    {
        if (ref.start + ref.len > first.length) return false;
        for (uint256 k; k < ref.len; ++k) {
            if (first[ref.start + k] != second[ref.start + k]) return true;
        }
    }

    /// @notice Reads the address in the low 20 bytes of the 32-byte word at `start`.
    function _wordAt(bytes memory code, uint256 start) private pure returns (address value) {
        bytes32 word;
        assembly ("memory-safe") {
            word := mload(add(add(code, 0x20), start))
        }
        value = address(uint160(uint256(word)));
    }

    /// @notice Foundry artefact path for a `File.sol:Contract` identifier.
    /// @param artefact Fully-qualified artefact name.
    /// @return Absolute path to the artefact JSON.
    function _artefactPath(string memory artefact) internal view returns (string memory) {
        bytes memory raw = bytes(artefact);
        uint256 colon = raw.length;
        for (uint256 i; i < raw.length; ++i) {
            if (raw[i] == ":") {
                colon = i;
                break;
            }
        }
        require(colon != raw.length, string.concat(artefact, ": expected File.sol:Contract"));

        bytes memory file = new bytes(colon);
        for (uint256 i; i < colon; ++i) {
            file[i] = raw[i];
        }
        bytes memory name = new bytes(raw.length - colon - 1);
        for (uint256 i; i < name.length; ++i) {
            name[i] = raw[colon + 1 + i];
        }
        return string.concat(vm.projectRoot(), "/out/", string(file), "/", string(name), ".json");
    }

    /// @notice Deploys a throwaway copy of `creationCode` for comparison, outside any broadcast.
    /// @dev These copies exist only to be read back, so they must not be broadcast as real
    ///      transactions. The active broadcaster is paused around the deploy and restored after.
    /// @param creationCode Full creation bytecode including constructor arguments.
    /// @return copyAddress Address of the throwaway copy.
    function _deployReference(bytes memory creationCode) private returns (address copyAddress) {
        address broadcaster = _activeBroadcaster;
        if (broadcaster != address(0)) vm.stopBroadcast();

        assembly ("memory-safe") {
            copyAddress := create(0, add(creationCode, 0x20), mload(creationCode))
        }

        if (broadcaster != address(0)) vm.startBroadcast(broadcaster);
        require(copyAddress != address(0), "reference deploy failed");
    }

    function _creationBytecode(
        string memory artefact,
        bytes memory constructorData
    )
        internal
        view
        returns (bytes memory)
    {
        return abi.encodePacked(vm.getCode(artefact), constructorData);
    }

    /// @notice Resolves the CREATE3 factory: the in-memory override when set
    ///         (bootstrap stage and tests), otherwise the address recorded under
    ///         `DotnsConstants.CREATE3_FACTORY` on the protocol registry.
    /// @dev Reading the factory from the protocol registry keeps the deterministic
    ///      deploy pipeline self-describing: every stage after the first finds the
    ///      factory through the manifest's protocol registry, so no environment
    ///      variable is required.
    function _create3Factory() internal view returns (Create3Factory factory) {
        address factoryAddress = create3FactoryOverride;
        if (factoryAddress == address(0)) {
            address protocolRegistry = _readAddress("DotnsProtocolRegistry");
            factoryAddress =
                IDotnsProtocolRegistry(protocolRegistry).get(DotnsConstants.CREATE3_FACTORY);
        }
        require(factoryAddress.code.length != 0, "Create3Factory: no code");
        require(
            _isFactoryCode(factoryAddress.codehash),
            "Create3Factory: not the canonical factory code"
        );
        factory = Create3Factory(payable(factoryAddress));
    }

    /// @notice Whether `codehash` is the code of a genuine CREATE3 factory.
    /// @dev Paseo Asset Hub Next's factory predates the canonical code. It is the same build
    ///      apart from the compiler metadata, so its codehash is accepted next to the canonical
    ///      one.
    /// @param codehash Codehash of the contract at the factory address.
    /// @return genuine True for the canonical factory code and for Paseo Asset Hub Next's.
    function _isFactoryCode(bytes32 codehash) internal pure returns (bool genuine) {
        genuine =
            codehash == Create3FactoryCode.RUNTIME_CODEHASH || codehash == PASEO_FACTORY_CODEHASH;
    }

    /// @notice Derives the CREATE3 salt for one manifest label and deploy kind.
    /// @dev CREATE3 slots are single use, so an address that is already occupied
    ///      cannot be reused at the same salt. Bumping `DOTNS_SALT_VERSION` moves the
    ///      whole deployment address set to fresh addresses. Version 1 is the default
    ///      and contributes nothing to the preimage, so every existing address is
    ///      unchanged; the bump applies to every label at once.
    function _create3Salt(string memory label, string memory kind) internal view returns (bytes32) {
        uint256 version = vm.envOr("DOTNS_SALT_VERSION", uint256(1));
        if (version == 1) {
            return keccak256(abi.encodePacked(CREATE3_SALT_NAMESPACE, ":", label, ":", kind));
        }
        return keccak256(
            abi.encodePacked(
                CREATE3_SALT_NAMESPACE, ":", label, ":", kind, ":", vm.toString(version)
            )
        );
    }

    function _deploymentPath(
        string memory subdirectory,
        string memory filename
    )
        private
        pure
        returns (string memory)
    {
        return string.concat("./deployments/", subdirectory, "/", filename, ".json");
    }

    function _parentDirectory(string memory path) private pure returns (string memory) {
        bytes memory bytesPath = bytes(path);
        uint256 lastSlash = bytesPath.length;
        for (uint256 i = bytesPath.length; i > 0; --i) {
            if (bytesPath[i - 1] == 0x2f) {
                lastSlash = i - 1;
                break;
            }
        }
        bytes memory parent = new bytes(lastSlash);
        for (uint256 i = 0; i < lastSlash; ++i) {
            parent[i] = bytesPath[i];
        }
        return string(parent);
    }
}
