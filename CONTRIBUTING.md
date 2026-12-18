# Contributing to dotNS

These guidelines apply to the dotNS repository ("dotns"). Contributions are welcome via issues, pull requests, reviews, and testing feedback. Protocol behaviour is documented in [README.md](./README.md) and network addresses in `deployments/<network>/<chain-id>.json`; this file is the contributor mechanics.

## Types of contributing

1. Opening an issue
   - Check whether an issue already exists before creating a new one.
   - If a related issue exists, add details there rather than duplicating.
   - Use issues for bug reports, feature requests, and process suggestions.

2. Resolving an issue
   - Fix with code, tests, documentation, or by demonstrating expected behaviour.
   - Reference the issue number in the pull request and commit messages where relevant.

3. Reviewing open pull requests
   - Review for correctness, security, test coverage, naming, ergonomics, and gas.
   - Flag potential edge cases or missing invariants.

## Opening an issue

When opening an issue, include:

- A short, specific title.
- Expected vs actual behaviour.
- A minimal reproduction where possible (tests or a proof-of-concept).
- Environment details if relevant (Solidity version, Foundry version, chain, etc).

If you are proposing an API or behaviour change, describe:

- The problem being solved.
- Compatibility and migration considerations.
- Any security or UX implications.

## Opening a pull request

- Open pull requests against the `master` branch.
- Link the issue being addressed (or describe the motivation if there is no issue).
- Keep pull requests focused. If a change has multiple concerns, split it into smaller PRs.

Before opening a pull request:

- Run formatting: `forge fmt`
- Run the test suite: `forge test`
- Add or update tests for new behaviour.
- Keep public APIs documented with [NatSpec](https://docs.soliditylang.org/en/latest/natspec-format.html).
- Keep changes small enough to review, or explain the design trade-offs clearly.

## Standards

1. Formatting
   - All contracts and tests should be formatted with `forge fmt`.

2. Interfaces and implementations
   - External-facing contracts should implement and conform to their interfaces.
   - Interfaces should describe public/external functions with NatSpec.
   - Keep implementations aligned with the interface surface area. Avoid unused methods.

3. Comments
   - Comments explain behaviour. Decorative separator comments are not allowed: a comment whose
     content is a run of rule characters, such as a line of dashes, equals, hashes, or asterisks
     under or around a heading. Group code with functions and NatSpec, not with drawn rules. The
     pre-commit check rejects them.

4. Tests
   - Add unit tests for behaviour changes.
   - Use fuzz tests where they add meaningful coverage.
   - Prefer readable, behaviour-oriented test names and assertions.
   - Keep tests deterministic unless explicitly fuzzing.

5. Commit hygiene
   - Keep commits logically grouped.
   - Squash when appropriate to keep history clean (maintainers may squash on merge).

## Feature design

Treat the chain as the database. Assume no servers and no indexers. If a feature needs an offchain service to be usable, it is not a dotNS feature.

This has a practical implication: every feature must come with an explicit query path. A client should be able to start from a small set of known contracts and find everything it needs with a bounded number of calls. Every getter is `external view`; controllers and resolvers check authorisation on writes, never on reads; governance key rotation does not break existing read paths because consumers re-resolve their siblings through the protocol registry on every call.

Rules of thumb:

- State is the source of truth. Events are for observability.
- Discovery must be deterministic. If something is created, store where to find it.
- Avoid "scan and reconstruct". Do not require replaying logs from genesis to recover user state.
- Prefer simple keys. `node`, `labelhash`, `owner`, `commitment` should be enough to locate related data.
- If you need lists, make them enumerable onchain with pagination. Do not assume an indexer will build the list.
- If a rule matters for funds or correctness, enforce it onchain. Offchain checks are optional UX.
- If a new record belongs to a single name, it goes on a dedicated resolver, not on the Store. The Store stays labels only.
- A new cross-contract handshake must be expressible as a bounded sequence of view calls, and every step must be tested at the level where it lives: unit for a single-contract behaviour, fuzz for property coverage over random inputs, invariant for properties that must hold across random call sequences, and fork for live-state behaviour.

A quick checklist for a PR adding a feature:

- Where is the canonical state stored?
- From which known contract can a client discover it?
- What are the exact view functions needed to read it without scanning?
- How does a client list relevant items, if listing is required, and how is it paginated?

### When to add a new controller

A controller is the policy layer that mints names and orchestrates the side effects of a registration. Add one when the issuance policy genuinely differs from every existing controller. Different authorisation, a different pricing or eligibility rule, a different set of records to write, or a different cross-contract coordination requirement all count. Do not add one when the difference is a flag on an existing flow; a flag means the existing controller grows a second reason to change, which is what the split is meant to prevent.

A new controller lives behind its own UUPS proxy with its own storage, and is registered on the registrar through `addController`. It must not import any other controller. Cross-flow collisions between controllers are arbitrated at the layers beneath them: ERC721 uniqueness on the registrar, and shared authority contracts like PopRules that both flows read through. Extending this means the new controller needs to think about which cross-flow authorities it writes to and how it keeps its local state in lockstep with them.

### When to add a new resolver

A resolver is the storage layer for per-name records. Add one when a new record category exists that is semantically unrelated to what existing resolvers hold and that has its own authorisation model. An ECDH chat key is a different category from a contenthash, which is a different category from a forward address record; each lives on its own resolver because each has its own writer policy and its own read consumers.

Do not add a resolver for a record that already fits one of the existing categories; extend the existing resolver instead. And do not put user records on the Store: the Store is labels only, by invariant, and every other per-name category goes to a dedicated resolver. A resolver must not hold registration records, and the Store must not hold anything but registration records. Keeping that boundary sharp is what makes the system legible.

Every resolver must spell out its writer policy on its interface and its read surface. Writes are gated; reads are always open. Two gate patterns exist in the system today and picking the right one matters. When the record is owned by the end user, gate on node ownership: the resolver calls back into `DotnsRegistry.owner(node)` on every write, so transferring the name transfers write permission automatically with no resolver upgrade. When the record is owned by a protocol-level writer, gate on the writer address fetched from the protocol registry on every call, so rotating the writer is a single `protocolRegistry.set` call with no resolver upgrade. Do not store the writer address on the resolver itself.

### When to extend something existing instead

Most features fit an existing contract and extending it is the right move. A new text record goes on the content resolver. A new view function on an existing registry adds to that registry. A new validation rule on registration modifies the commit-reveal controller. Adding a new controller or resolver solves a different problem: a responsibility that does not yet have a home. If you cannot cite the new responsibility in a sentence, you are extending, not adding.

Example query paths. Each row starts from a small set of known contracts; every hop is a public view call, so any node can resolve the path without special access.

| Lookup | Path |
| --- | --- |
| Device-name labelhash => personhood-name node | Protocol registry => PoP resolver => `personhoodNodeOf(deviceLabelhash)` |
| Personhood-name node => device-name labelhash | Protocol registry => PoP resolver => `deviceLabelhashOf(personhoodNode)` |
| Node => chat key | Protocol registry => PoP resolver => `chatKey(node)` |
| Node or tokenId => registered label | Protocol registry => registrar => `labelOf(uint256(node))` |
| Personhood name => gateway-reservation state | Protocol registry => PoP controller => `isReservedForClaim(label)` |
| Base name => cross-flow reservation state | Protocol registry => PopRules => `isBaseNameReserved(baseName)` |
| Node => ERC721 owner | Protocol registry => registrar => `ownerOf(uint256(node))` |
| Subnode => forward-registry owner | Protocol registry => registry => `owner(subnode)` |
| Node => forward address record | Protocol registry => forward resolver => address record |
| Address => primary name | Protocol registry => reverse resolver => primary name |

### New addresses go through the protocol registry

Any new contract address that other contracts need to read must be looked up through `DotnsProtocolRegistry` at the point of use. Do not hardcode it in a constructor, store it in an `immutable`, or expose a one-off `setX(address)` setter. The protocol registry is the only address a contract may hold directly; everything else is fetched on demand so rotation is a single `protocolRegistry.set(KEY, newAddress)` call with no upgrade.

If you are adding a new contract category, add a `bytes32` key for it in `DotnsConstants.sol`, wire it up in `WireDeployments.s.sol` (including its entry in `_registryEntries`, so its code identity is declared and verified with the rest), and list the contract and its interface in `.github/abi-contracts.txt` so their ABIs ship in the release artifact. Read it the same way every existing contract does. Give the contract the standard `version()` mirror — a `view` that returns `protocolRegistry.protocolVersion()`, copied from any existing contract — and never a hardcoded version constant: what a network runs is declared once, on the protocol registry, every contract reports that one value, and per-contract identity is the declared codehash the deploy pipeline writes, not a self-report compiled into the bytecode.

A change that moves or adds an address (a new salt, a new contract, a contract restructured behind a proxy) must update `deployments/expected.json` in the same PR — that diff is where review sees the move — and must NOT touch any `deployments/<network>/<chainId>.json`. Those are records of live networks, updated only by a real deploy on that network; editing one from a code PR publishes an address nothing is deployed at. The expected set diverging from a network's manifest is normal and means a redeploy or migration is owed on that network — see "Network manifests and the expected set" in `DEPLOYMENTS.md`. CI enforces this: `release-metadata.yml` fails a pull request that edits a live manifest unless the pull request carries the `deployment-record` label, which is how a real deploy records its addresses.

Bad — the registrar address is frozen at construction, so rotating it needs an upgrade:

```solidity
contract MyResolver {
    address public immutable registrar;

    constructor(address _registrar) {
        registrar = _registrar;
    }

    function _someWrite() internal view {
        require(msg.sender == registrar, "not registrar");
    }
}
```

Good — fetched from the protocol registry on every call, so rotation is one `set`:

```solidity
contract MyResolver {
    IDotnsProtocolRegistry public immutable protocolRegistry;

    constructor(IDotnsProtocolRegistry _protocolRegistry) {
        protocolRegistry = _protocolRegistry;
    }

    function _someWrite() internal view {
        require(msg.sender == protocolRegistry.get(DotnsConstants.REGISTRAR), "not registrar");
    }
}
```

### Updating an existing contract to consume a new address

When a new contract is added, existing contracts that already read through the protocol registry need no work. A new `bytes32` key in `DotnsConstants.sol` plus a new `protocolRegistry.set(NEW_KEY, addr)` line in `WireDeployments.s.sol` is enough; every other contract picks it up automatically.

An existing contract only needs an upgrade when it must *call* the new contract. The upgrade is small: add the consumer call site and read the address from the protocol registry at the point of use. Ship it as a normal proxy upgrade with the `Old.sol` snapshot and the cleanup checklist below.

Example. A new `ScoreResolver` is added and `MyResolver` should check the caller's score on writes. The upgrade adds one `.get(...)` lookup, no storage moves, so the `Old.sol` diff is trivial:

```solidity
function _someWrite() internal view {
    require(msg.sender == protocolRegistry.get(DotnsConstants.REGISTRAR), "not registrar");

    // New consumer call site introduced by the upgrade.
    uint256 score = IScoreResolver(protocolRegistry.get(DotnsConstants.SCORE_RESOLVER)).scoreOf(msg.sender);
    require(score >= MIN_SCORE, "insufficient score");
}
```

Do not cache the new address in storage on the existing contract during the upgrade. Caching it locally is what forces the next rotation into a second upgrade PR; reading from the protocol registry on every call keeps future rotations to a single `set`.

## Static analysis and security tooling

dotNS uses automated checks (including static analysis) on pull requests.

Important caveats:

- The repository does not assume static analysis output is definitive.
  - Static analyzers can produce false positives and miss real issues.
  - Reports are treated as a sanity check and a review aid, not as proof of correctness.

- Common reasons for false positives:
  - Upgradeable patterns (proxies, initializers, storage layout assumptions).
  - Custom access control or non-standard authorization flows.
  - Low-level code (assembly) and hand-rolled hashing/namehash logic.
  - Intentional design choices that resemble risky patterns to a tool.

- How to handle a static analysis finding:
  - If it is a true issue, fix it and add tests that would have caught it.
  - If it is a false positive, document why it is safe (PR description is fine) and, where feasible, add a targeted test that demonstrates intended behaviour.

Also note:

- The project does not universally check for zero addresses in every setter or wiring function.
  - Do not assume non-zero address validation exists unless the code explicitly enforces it.
  - If a missing zero-address check is relevant for a specific call path or security property, raise it in review or propose a change with tests.

## Setup

- Build:
  - `forge build`

- Test:
  - `forge test`
  - `forge test --isolate` (useful when debugging test interactions)

### Local commit checks

The repository ships a pre-commit hook under `.githooks/pre-commit`. `setup.bash`
installs it by setting `core.hooksPath=.githooks` when run with
`DOTNS_INSTALL_HOOKS=1` (for example `DOTNS_INSTALL_HOOKS=1 bun install`); a plain
install leaves your git config alone.

The hook validates repository files, including `.github`, while ignoring external
dependencies under `lib/` and `node_modules/`. It checks structured
configuration and script files such as YAML, JSON, TOML, shell, Python,
JavaScript, `.env.example`, and `.gitmodules`; if `actionlint` is installed, it
also validates GitHub Actions workflow semantics, which the File Validation CI job
always checks. It then runs `forge fmt`. If
formatting changes any tracked project file, the commit stops so the formatted
files can be reviewed and staged. Finally it runs `forge build` and fails on
compiler warnings from project code. Warnings from external dependencies under
`lib/` and `node_modules/` are ignored.

To install the hook manually:

```bash
git config core.hooksPath .githooks
```

## Upgrade-PR workflow

The conventions below apply specifically to PRs that upgrade an already-deployed proxy. They are scoped to the lifetime of the PR and must be removed before merge; the cleanup checklist at the end of this section is the gate reviewers enforce.

**Long-lived upgrade branches are the exception, and the rest of this section reads differently on one.** A branch under `dev/` holds the tooling for a network that is upgraded in place and is never merged to `master`: `master` flows into it, never back. The reason the artefacts have to be deleted is that they must not reach `master`, and on a branch that never merges they cannot. So on such a branch the snapshots, upgrade scripts and fork tests of a campaign stay after it is broadcast, and the branch is tagged `upgrades/<network>-<release>` as the record of what was deployed. Preparing the next round removes them, and they remain reachable at that tag. The cleanup checklist below applies to the ordinary case: an upgrade PR that is going to `master`.

### Storage-collision checks

**Storage-layout safety is non-negotiable on every deploy and upgrade path.** The OpenZeppelin validator runs end-to-end on every proxy: on upgrades it diffs the new implementation's storage layout against a pinned `Old.sol` reference snapshot and fails the build if a slot moves, shrinks, or changes type; on fresh deploys it catches unsafe-upgrade-incompatible patterns (constructors, state-variable assignments and immutables in the implementation, `selfdestruct`, raw `delegatecall`, external library linking, missing initialisers, and so on) that would only surface as a bug the first time a future upgrade is attempted. **No deploy or upgrade script in this repository passes `unsafeSkipAllChecks` or any `unsafeAllow` override, and adding one is not on the table. If validation fails, fix the contract, not the script.**

The validator accepts the predecessor either as a compilable artefact in the same project (for example a `FooOld.sol` sibling) or as a stored `referenceBuildInfoDir`. We have chosen the source-file route deliberately: the snapshot is versioned alongside the implementation, reviewable in a diff, and available to `forge build` without any out-of-band fetch. A stored build-info directory would drift out of lockstep with the code reviewers read.

### The `Old.sol` snapshot convention

The `Old.sol` convention has a fixed shape. For a contract `Foo.sol` declaring `contract Foo is ...`, the snapshot file is `FooOld.sol` in the same directory, declaring `contract FooOld is ...` with the pre-upgrade storage layout, imports, inheritance list, and public surface copied verbatim at the moment the upgrade PR is opened. The only mechanical difference is the `Old` suffix on the file name, the contract name, and any sibling interface the snapshot depends on (for example `IFoo.sol` becomes `IFooOld.sol`). Upgrade scripts reference the snapshot through `Options({referenceContract: "FooOld.sol:FooOld"})` on the matching `Upgrades.upgradeProxy` call.

**`Old.sol` snapshots are PR-scoped and must never land on `master`.** They exist only for the upgrade PR that introduces them, so CI and local `forge build` can diff the new layout against the pre-upgrade layout. **Before the PR merges, every `Old.sol` (and every matching `I*Old.sol`) must be deleted, along with the `referenceContract` wiring in the upgrade script.** Once the upgrade is live, the "old" layout is the on-chain deployment, not a file in the repository; keeping the snapshot around after merge would create a phantom contract that future diffs would treat as real code. Reviewers should refuse any PR that ships `Old.sol` files to `master`.

**A snapshot is of the code that is deployed, which is not always the previous release.** A proxy upgraded in place since its last release runs code no tag describes, so a snapshot taken from the tag is a snapshot of something that has not executed on that network for months. Nothing in the build can notice: the layout diff compares whatever pair it is given and reports honestly on the wrong one, and a change that lives in calldata leaves no trace in a layout at all. `scripts/shell/verify-snapshots.sh` is what closes this. It builds every snapshot and compares runtime bytecode against the implementation behind the proxy, masking only `UUPSUpgradeable.__self` and the trailing metadata, and `fork-tests.sh` runs it before the suite. Treat a snapshot that has not been through it as unverified, whatever the layout diff says.

Where `master` has moved on since the deployed build, the snapshot set is larger than the contracts being upgraded. A snapshot that imports the current tree stops reproducing the deployed bytecode, and one that imports a snapshot hands a renamed type to a signature expecting the current one. The set has to be closed over both: everything reachable that changed, plus everything that reaches one of those. Unchanged interfaces and libraries stay shared and unrenamed.

### The upgrade step

On Paseo Asset Hub Next every governance function accepts Root alone: `owner()` is the zero address on every proxy, so no key can upgrade one. An upgrade is a step: a script under `scripts/deploy/` that extends `RootUpgrade`, paired with its fork test. A step names itself in `stepName()` and builds its plan in `_plan()` from these:

| Function | What it plans |
| --- | --- |
| `_planProxyUpgrade` | The layout diff against the `Old.sol` snapshot, the deployment of the new implementation, and the `upgradeToAndCall` Root makes on the proxy. |
| `_planBeaconUpgrade` | The same for one store beacon of a store factory, through the factory's upgrade entrypoint. Factories that need the same store share one implementation. |
| `_planDeclarations` | The codehash of every key whose code the plan changes, then the release. It comes after the upgrades, so one Root call swaps the code and declares it. |
| `_planCall` | Any other call for Root. `_planUndo` records the call that undoes it, and the step overrides `_requireStep` to check what it sets. |

The `referenceContract` is always supplied, so the layout diff is mandatory and fails closed; there is no environment switch that turns it off. A step passes no initialiser data unless the new implementation adds storage that needs seeding.

Before the plan is written, the step applies it to the simulated state with Root as the caller and checks the result: every proxy and beacon on its planned implementation, and a deployment that verifies. It then applies the rollback and checks that the implementations and the declarations are back. This simulation runs on forge's EVM and answers Root to every frame. The dry run in the next section runs on the chain itself, and it is the check that decides.

The plan is `root-calls/<network>/<Step>.json`. It holds the ordered calls for Root, the calls that undo them, and for each upgrade the implementation served before and after, with the codehash of the new one. Commit it to the branch before Root dispatches: the verification and a rollback read it, and it is what makes a second run reuse the implementations of the first. A run without the committed plan deploys new implementations and writes a different plan. Once the plan is dispatched it is a record: a run that finds nothing left to do keeps the file, and a run that would replace it reverts, so further changes go in a new step.

### Fork tests

Fork tests are upgrade-PR scoped. They live in `test/fork/` for the duration of an upgrade PR, paired 1:1 with the upgrade script under `scripts/deploy/`. They run against a local Paseo Asset Hub fork via the ETH-RPC adapter described in the README's deployment note, and they are deleted alongside the upgrade script and the matching `Old.sol` snapshots before merge. Between upgrade PRs the directory is empty.

Each fork test forks live Asset Hub state, seeds or reads real on-chain state through the deployed implementation, runs the upgrade script, and asserts that state and every P0 path survive on the new implementation. Assertions exercise the real flows rather than bare mints, so a layout regression in a live slot fails the test. The `Old.sol` snapshot reproduces the layout of the implementation currently deployed on-chain, and the fork test is what confirms it: a snapshot that diverged from the live implementation makes the preserved-state assertions fail.

CI wires this in automatically, so an upgrade PR adds fork tests without touching any workflow. The `push_checking` workflow detects `test/fork/**`: when fork tests are present it brings up the ETH-RPC adapter and runs them on a dedicated job that reports an `Upgrade Fork Tests` row in the CI summary; when the directory is empty that job is skipped and no adapter starts. Locally, run the same suite with `bun run test:fork`.

On a `dev/` upgrade branch the shared base contracts stay in `test/fork/` between campaigns, together with `RootUpgradePath.t.sol`, so the job runs on every pull request there. That test runs the Root upgrade path on live state. It plans the upgrade of two proxies and of the two store beacons to a second copy of the code they already serve, applies the plans as Root, and checks the deployment, the rollback, the reuse of a committed plan and the verification.

While a fork test is in flight, skip it with:

```bash
forge test --no-match-path 'test/fork/**'
```

### Dispatching the upgrade as Root

A step has five actions, in this order. The tooling lives on the network's `dev/` upgrade branch.

| # | Who | Action | Command |
| --- | --- | --- | --- |
| 1 | Any funded account | Deploy the implementations and write the plan | `SCRIPT=<Step> ACCOUNT_NAME=<keystore> RPC_URL=<network> ./scripts/deploy/upgrade.sh` |
| 2 | Operator | Commit the plan | `git add root-calls/<network>/<Step>.json` |
| 3 | Anyone | Build the call for Root and dry-run it against the live chain | `bun scripts/js/root-call.mjs root-calls/<network>/<Step>.json` |
| 4 | Root | Dispatch the printed call | On Paseo Asset Hub Next, the sudo key sends the `Sudo.sudo` call |
| 5 | Anyone | Check the chain holds what the plan describes | `forge script scripts/deploy/<Step>.s.sol:<Step> --sig "verify()" --rpc-url <network>` |

`upgrade.sh` resolves the deployer account and reuses the shared forge flags (`--legacy`, `--slow`, and the gas limit matching the block gas limit), so a deployment cannot drift from the deploy pipeline. The simulation is never skipped. The deployer pays for the deployments and needs no role on the contracts.

`root-call.mjs` first reads the chain at the finalized head. Every implementation the plan names must hold the code the plan was built from, and it waits for implementations that were just deployed to be finalized. Every proxy and beacon must serve the implementation the plan starts from. It then wraps every planned call in a `Revive.call`, puts them in one `Utility.batch_all`, sizes each weight limit from a dry run, and dry-runs the finished batch as Root. It dry-runs the rollback after the batch as well, so the rollback is proven in the code the plan installs before anything is dispatched. It prints the batch and the same batch in `Sudo.sudo`, and it fails when a check does not hold, a call reverts under Root, or the batch exceeds one extrinsic. A plan that does not fit one extrinsic is split into several steps, dispatched in order. Nothing changes on chain until Root dispatches, and the dry run describes the state it ran against, so build the call again right before it is dispatched.

`root-call.mjs <plan> --rollback` builds the batch of the plan's rollback calls, in the reverse of the plan's order: every proxy and beacon back on the implementation it served before, and the declared codehashes and release restored. It requires the plan to be dispatched. Storage that a call planned with `_planCall` wrote stays unless the step recorded an undo for it.

The `Paseo Upgrade Step` workflow runs the same actions from labels on the review pull request, each behind the `testnet-upgrades` approval: `run:<Step>` for actions 1 and 3, `run:verify:<Step>` for action 5, and `run:rollback:<Step>` for the rollback call. Each comments its outcome on the pull request. The plan of a `run:<Step>` run is in the run's artifact: commit it, and hand Root the call built from the committed plan.

### Limits the simulator cannot see

pallet-revive meters transactions in more dimensions than gas, and neither forge's simulation nor a fork test models any of them: both run on a plain EVM where the only budget is gas. A transaction can therefore simulate green and still be unbroadcastable, rejected at gas estimation at every gas limit, with the weight exhaustion surfacing as an empty inner revert (OpenZeppelin call helpers turn it into `FailedCall`). The v0.8.0 store migration hit exactly this: one transaction importing 63 store bindings exceeded a block's weight, dying around the 44th.

The rule that follows: **a broadcast transaction must never do work proportional to unbounded live state.** Any script leg that loops over on-chain collections (stores, holders, keys) is written paged from the start, one bounded page per transaction, idempotent so replaying a page is a no-op and an interrupted run is finished by running the pages again. Size pages well under measured capacity, and make the page size an environment override so a moved ceiling is an operator setting, not a code change.

Operational pitfalls of the local ETH-RPC adapter, each learned the hard way:

- forge pins a fork by block hash, so the adapter's `--eth-pruning` depth must exceed the longest run; at the default of 1 the second read fails with `Ethereum block not found`.
- Readiness is not "the port answers": wait until the adapter serves a full latest block body and the block number advances, or the first script call races the warm-up.
- RPC reads flake under load; wrap chain reads in shell tooling with a small retry and backoff. Never retry a broadcast itself.

### pallet-revive benchmark

Foundry tests run on its in-process EVM, which does not meter weight and proof size the way pallet-revive does. `scripts/bench/revive-bench.mjs` measures the critical paths on pallet-revive itself: gateway issuance, reservations and claims, settlement, `expireReservation`, and the largest governance batches. It dry-runs each one as a Root batch against live Asset Hub state and compares it with the limit it runs under: the gateway's `MaxContractCallWeight`, the extrinsic limit for a user's own call, or the scheduler's limit for a referendum. Nothing is signed or submitted.

```bash
bun scripts/bench/revive-bench.mjs --network paseo            # contracts live on the network
forge build && bun scripts/bench/revive-bench.mjs --network paseo --build   # this checkout
```

`--build` upgrades every proxy and store beacon to the implementations in `out/` inside the same dry run, so a change can be measured before it ships. A path fails above `--fail-at` percent of its limit (95 by default). Paths expected to fail for now are listed in the script's `KNOWN_FAILURES`, each with what clears it: they are reported as known, and the run fails on any other failure, or when a listed path passes, so the list stays current. The `pallet-revive Benchmark` workflow runs both modes on Paseo Asset Hub Next and Polkadot Asset Hub every Monday, and on demand.

### Cleanup checklist before merging an upgrade PR

1. Delete the upgrade script under `scripts/deploy/`.
2. Delete the paired fork test under `test/fork/`.
3. Delete every `*Old.sol` and `I*Old.sol` referenced only by the upgrade script.
4. Delete temporary forge artefacts: `broadcast/<Script>.s.sol/` and `cache/<Script>.s.sol/`.
5. Update `deployments/<network>/<chainid>.json` with any new addresses. It is the only place they are recorded, so nothing else needs editing. That edit is the one case where touching a live manifest is correct, so label the pull request `deployment-record`; without it the `live-manifests-unchanged` check refuses the diff.

## Code of conduct

Be respectful and constructive.

- Harassment, abuse, or aggressive behaviour is not acceptable.
- Spam issues/PRs, or contributions unrelated to dotNS, may be closed.
