# dotNS Deployments

Current deployment addresses and developer deployment notes for dotNS contracts.

## What this file is for

This file is the operational companion to the README. It explains how to run the local ETH-RPC adapter, how to deploy dotNS, where deployment manifests are written, and which addresses are currently live on each supported network.

> For a short, do-this-in-order checklist (including how to target **any** Polkadot chain, not just the Paseo environments), see [`DEPLOYMENT_CHECKLIST.md`](./DEPLOYMENT_CHECKLIST.md).

## Prerequisites

You need:

- Docker with Compose support.
- Foundry, including forge and cast.
- Bun, because the package manifest wraps the deployment runner.
- A funded deployer key for the target network.

The deployment runner uses a Foundry keystore account, not a long-lived plaintext private key. A plaintext private key is only needed for the first import of the deployer account into the local Foundry keystore.

## Local ETH-RPC adapter

Deploying to a revive-backed Paseo-style environment, and running fork tests against that chain state, requires a local ETH-RPC adapter. The repository includes a Docker Compose service named eth-rpc. It builds the revive ETH-RPC adapter image and exposes it on localhost port 8545.

The adapter is used instead of the public RPC directly because deployment and fork-test traffic is bursty. The public endpoint can rate-limit or stall under that pattern, which may drop in-flight transactions or invalidate fork-test assumptions. Unit, fuzz, and invariant tests still run in Foundry's in-process EVM; fork tests use the adapter.

Start the adapter:

```bash
docker compose up --build eth-rpc
```

In another terminal, confirm the adapter answers Ethereum JSON-RPC:

```bash
curl -fsS -X POST \
  -H 'Content-Type: application/json' \
  --data '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' \
  http://localhost:8545
```

The checked-in Compose file uses Previewnet as its example upstream:

```text
wss://previewnet.substrate.dev/asset-hub
```

Treat that URL as an example/default, not as a protocol constant. Developers can point the adapter at another compatible Asset Hub endpoint by changing the node RPC URL passed to the eth-rpc service, or by maintaining a local override for the Compose command.

The exposed local RPC is:

```text
http://localhost:8545
```

The Foundry RPC alias used by the deploy script defaults to the local adapter:

```text
paseo_local
```

## Multicall3

Fresh deployments include a generic Multicall3 contract. It is deployed for client, indexer, and tooling batching and is not dotNS-specific. The deployment script records it in the manifest as Multicall3. It is deliberately **not** published through the protocol registry: registry membership is a trust signal protocol contracts read, and an arbitrary-target call forwarder must never carry it.

This is an arbitrary-target Multicall3 surface, matching the common mds1/multicall3 interface used by wallet and RPC tooling. It is permissionless: anyone can call it. Target contracts still enforce their own permissions and see Multicall3 as the caller during CALL-based write batching. Use it freely for read aggregation; use write aggregation only for flows where the target contract is meant to accept Multicall3 as msg.sender.

Its address is deterministic, not the canonical mds1 singleton. It is deployed through the dotNS CREATE3 factory under the label `Multicall3` (kind `contract`), so it lands at the same address on every chain that shares the same factory (see Deterministic addresses below), and that address is **not** the well-known `0xcA11...` deployment. Consumers must read the Multicall3 address from the deployment manifest, never hardcode `0xcA11...`. Deployments made before the `MULTICALL3` key was dropped still carry it in their registry; that entry is retained for compatibility and should not be relied on for new integrations.

## One-time deployer bootstrap

Copy the example environment file:

```bash
cp .env.example .env
```

Set these fields:

| Field | Required | Meaning |
| --- | --- | --- |
| ACCOUNT_NAME | optional | Foundry keystore account name. Defaults to dotns-deploy. |
| ACCOUNT_PASSWORD | yes on first import | Password used to import and unlock the Foundry keystore account. |
| PRIVATE_KEY | yes on first import | Hex deployer private key. This is imported into the Foundry keystore, then removed from disk when the deploy succeeds. |
| RPC_URL | optional | Foundry RPC alias or full RPC URL. Defaults to paseo_local, which means the local adapter. |
| DEPLOYMENT_NETWORK | optional | Manifest subdirectory under deployments/. Set it to keep networks that share a chain id apart (see [Deployment manifests](#deployment-manifests)). Defaults to the chain-id mapping. |

The .env file is bootstrap input only. It is git-ignored. On a successful deployment the runner deletes it automatically. On failure the file is left in place so you can correct it and retry.

## Deploy locally through the adapter

Run the local-adapter deployment path:

```bash
bun run deploy:anvil
```

This command cleans and builds the project, then calls the staged deployment runner. Despite the name, this is not a local Anvil deployment; it is a deployment through the local revive ETH-RPC adapter.

## Build and test before deployment

Run a clean build before deploying:

```bash
forge clean
forge build
```

Run the full default Foundry test suite:

```bash
forge test -vvvvv
```

Run the non-fork suite when you do not have the adapter running:

```bash
forge test --no-match-path 'test/fork/**'
```

Run a targeted contract suite while iterating:

```bash
forge test --match-contract DotnsRegistrarControllerTest -vvvvv
forge test --match-contract DotnsNameEscrowTest -vvvvv
forge test --match-contract PopRulesTests -vvvvv
```

Run fork tests only after the ETH-RPC adapter is healthy on localhost port 8545:

```bash
docker compose up --build eth-rpc
forge test --match-path 'test/fork/**' -vvvvv
```

The expected test split is:

| Suite type | Environment | Purpose |
| --- | --- | --- |
| Unit tests | Foundry in-process EVM | Check isolated contract behaviour. |
| Fuzz tests | Foundry in-process EVM | Search input space around registration, transfer, escrow, and resolver invariants. |
| Invariant tests | Foundry in-process EVM | Exercise stateful flows such as escrow accounting and registrar lifecycle properties. |
| Fork tests | Local revive ETH-RPC adapter | Validate behaviour against live Paseo Asset Hub state and runtime assumptions. |

Do not use fork-test failures as a substitute for unit failures. If a fork test fails, first confirm the adapter is healthy and that the target network state has not drifted from the test assumptions.

## Deploy to testnet

Run the testnet deployment path:

```bash
bun run deploy:testnet
```

This calls the same deployment runner with a larger timeout. The runner forwards additional forge flags to every deployment stage.

You can call the runner directly when you need custom flags:

```bash
./scripts/deploy/run.sh '--slow --timeout 1000'
```

For scripted or CI use, provide secrets through the process environment instead of .env:

```bash
PRIVATE_KEY=0x... ACCOUNT_PASSWORD=... ./scripts/deploy/run.sh '--slow'
```

## Subsequent deployments

After the deployer key has been imported once, do not keep a private key in .env. Reuse the Foundry keystore account and provide only the password interactively or through the environment.

Typical subsequent run:

```bash
bun run deploy:testnet
```

If ACCOUNT_PASSWORD is not set and the process has a TTY, the runner prompts once for the keystore password. Every stage reads it from an owner-only temporary file, never from a command line, where other local users could list it, and the file is removed when the run ends. The first import is the exception for the private key itself: `cast wallet import` has no non-interactive way to take it off the command line, so it is visible to local process listings for that one command. The new keystore is created readable by its owner only.

## Checking storage layout before an upgrade

Every upgradeable contract is upgraded in place, so its storage layout has to stay compatible with the code a network runs. On this branch that is the code Paseo Asset Hub Next runs, held by the tag of the last broadcast campaign. Before upgrading, compare the build with that tag:

```bash
./scripts/deploy/check-storage-layout.sh upgrades/<network>-<release>
```

It builds the tag in a temporary worktree and fails on any slot that moved, was removed or changed type. Appending variables, and shrinking a gap by what was appended before it, pass. CI runs the check against the tag named in `.github/workflows/storage-layout.yml` on every pull request that touches the contracts.

A release tag such as `v1.1.0`, and `--network <network>`, which resolves to the release tag a network declares, compare with the release's gap sizes. Both fail on this branch, because Paseo's gaps are shorter.

## Upgrading a proxy that gained a new configuration value

An upgrade that adds a governance-tunable storage value must seed it in the **same transaction** as the implementation swap. A bare `upgradeTo` leaves the new slot at zero, and a proxy running with an unseeded policy value is a live misconfiguration, not a pending chore.

UUPS supports this directly: `upgradeToAndCall` performs the post-upgrade call as a delegatecall from the proxy context, so `msg.sender` is preserved and an `onlyRootOrOwner` setter is callable as part of the upgrade, by the bootstrap owner or by Root. A maintenance setter (Root or the maintainer account) is callable this way only when Root dispatches the upgrade.

### DotnsNameEscrow: `redeemWindow`

The escrow's redeem window is the period after a `release` in which only the previous holder may act — they alone may `redeem` the name back, and `available` reports `false` so nobody wastes a commitment on it. Once it elapses, `reclaim` is permissionless. It is a separate value from `cooldown` and defaults to `ESCROW_REDEEM_WINDOW` (1 day) on a fresh deploy.

`updateRedeemWindow` is a maintenance setter, so the bootstrap owner cannot call it. Root upgrades an existing escrow proxy with the seeding call in the same transaction, not with a bare `upgradeTo`, by dispatching `upgradeToAndCall` through `Revive.call` with this data:

```bash
# 1 day, matching the ESCROW_REDEEM_WINDOW deploy constant
cast calldata 'upgradeToAndCall(address,bytes)' \
  "$NEW_IMPL" \
  "$(cast calldata 'updateRedeemWindow(uint256)' 86400)"
```

Verify before considering the upgrade done:

```bash
cast call "$ESCROW_PROXY" 'redeemWindow()(uint256)' --rpc-url "$RPC_URL"   # expect 86400
```

If the window is left at zero, `release` reverts with `RedeemWindowNotConfigured` for **every** name on that deployment. That is deliberate: the alternative would be stamping `redeemableUntil` at the current timestamp, which silently opens permissionless reclaim the instant a name is released and hands the name to whoever is watching. A loud failure on `release` is recoverable with one Root or maintainer call; a silent one is not.

To recover a proxy already upgraded without seeding, Root or the maintainer account calls `updateRedeemWindow(86400)` directly; no second upgrade is needed.

Bounds: at least `MIN_REDEEM_WINDOW` (1 day) and at most `MAX_REDEEM_WINDOW` (30 days). Changing the window later affects only releases recorded after the change; positions already released keep the `redeemableUntil` snapshot taken at their release time.

### The window does not apply to names already in escrow

Seeding `redeemWindow` covers every release *after* the upgrade. It does nothing for names already sitting in escrow when the upgrade lands, and operators should understand what happens to those.

A position released under the old contract has no `redeemableUntil` — the field reads as zero from previously unused padding. So the moment the upgrade lands:

- the name is **immediately reclaimable by anyone**, with no redeem grace at all
- `available` reports it registrable straight away
- its previous holder **cannot** `redeem` it, because the redeem window is already behind them

No value is lost: reclaim settles the deposit onto the previous holder's pull-payment balance, so they are made whole whether or not they ever withdrew. And these are names that were **stuck** before the upgrade, so becoming claimable is the fix working. But the previous holder gets no chance to change their mind, which is the one guarantee the upgrade cannot apply retroactively.

Enumerate the affected set before upgrading, so the outcome is a decision rather than a surprise:

```bash
cast call "$ESCROW_PROXY" 'releasedTokenCount()(uint256)' --rpc-url "$RPC_URL"
cast call "$ESCROW_PROXY" 'releasedTokens(uint256,uint256)(uint256[])' 0 200 --rpc-url "$RPC_URL"
```

If that set is non-empty and any of it matters, the options are to let the holders reclaim or withdraw before the upgrade, or to notify them that the grace period will not cover their name.

## Deployment pipeline

The fresh-deploy pipeline is split across five stages:

| Stage | Script | Purpose |
| --- | --- | --- |
| Deploy core | scripts/deploy/DeployCore.s.sol | Foundational name-ownership layer: Multicall3, store factory, registrar, reverse resolver, and forward registry. |
| Deploy records | scripts/deploy/DeployRecords.s.sol | Per-name record layer: forward resolver, content resolver, and PopRules. |
| Deploy policy | scripts/deploy/DeployPolicy.s.sol | Registration policy layer: name escrow and commit-reveal controller. |
| Deploy Pop system | scripts/deploy/DeployPopSystem.s.sol | Proof-of-Personhood resolver and controller. |
| Wire deployments | scripts/deploy/WireDeployments.s.sol | Authorisation and registry wire-up plus end-to-end verification. This stage does not deploy proxies. |

Each stage is a separate forge script invocation and therefore a separate EVM simulation. This keeps OpenZeppelin's upgrade-safety validator from accumulating enough simulated state to exhaust the EVM during validation.

Before the first stage, `run.sh` checks that the target runtime provides what dotNS needs: `callerIsRoot` on the System precompile and the personhood precompile at `0x0a010000`. A runtime missing either would accept the deploy and then revert every governance call and registration, so the run stops before broadcasting. A run against anvil skips the check, since anvil has neither and the rehearsal mocks them.

Each stage is broadcast at twice the gas price the RPC reports when the stage starts. forge prices a whole stage at that one reading, and pallet-revive rejects a transaction priced below the current base fee, so a base-fee rise mid-stage would otherwise stop it part-way. pallet-revive charges the base fee and no tip, so the margin costs nothing.

## Post-deployment verification

The final wire-up stage performs end-to-end verification for the deployed graph. After deployment, check the generated manifest and confirm the expected contracts are present for the target chain id.

At minimum, confirm:

- The protocol registry address is present.
- The registrar address is present.
- The public registrar controller address is present.
- The Multicall3 address is present in the manifest. It is not a protocol registry key.
- The Pop controller address is present.
- PopRules is present.
- The forward, reverse, content, and Pop resolvers are present.
- The escrow address is present.
- StoreFactory and both store beacons are present.
- The escrow's redeem window is non-zero. A zero leaves `release` reverting with `RedeemWindowNotConfigured` for every name on the deployment, so a holder who releases a name by accident has no chance to redeem it back. Any value the setter accepted is already at least `MIN_REDEEM_WINDOW` (1 day), so this check is only ever confirming that the window was configured at all, which is exactly what a proxy upgraded without seeding it would fail.

```bash
cast call "$ESCROW_PROXY" 'redeemWindow()(uint256)' --rpc-url "$RPC_URL"   # expect 86400 at launch
```

Then run the relevant tests again against the freshly deployed network assumptions:

```bash
forge test --match-path 'test/fork/**' -vvvvv
```

If the deployment was intended to update a public environment, update the address tables in this file from the deployment manifest in the same change that updates the generated deployment JSON.

### Network manifests and the expected set

`deployments/<network>/<chainId>.json` is a **network record**: what is deployed on that live network right now. It is updated only by a real deploy or migration on that network, never by a code change. Everything that answers for reality reads these files: releases copy their addresses verbatim, and pointing tooling or the wire stage at an address with nothing behind it breaks whatever reads it. The CREATE3 parity gates compare `expected.json` rather than these files, so the rule that a code change leaves them alone is enforced in CI instead: `release-metadata.yml` fails a pull request that edits one unless it carries the `deployment-record` label.

`deployments/expected.json` is the **expected set**: the addresses a fresh deploy of the current revision lands through the pinned CREATE3 factory. It is a property of the code, not of any network; the CI deploy job and `scripts/genesis/build-genesis.sh` verify against it, and releases publish it only as `dotns-genesis-addresses.json`, the address set of their genesis files.

The expected set can legitimately disagree with a network manifest: after a code change moves an address, the expected set carries the new address while every network manifest keeps the old one until that network actually redeploys. The difference between them is the migration backlog, readable as a diff, and it is resolved per network by the event that relocates the contract: a wipe-and-redeploy on a test network, a deliberate migration on one that never wipes.

Before deploying to a live network, diff its manifest against `deployments/expected.json`. If any address diverges, run the pipeline against that network only as that planned wipe or migration: run outside it, the pipeline deploys the diverged contracts beside the live ones with empty state and repoints their registry keys, stranding any state behind the old addresses. After the planned deploy, commit the manifest it writes and update the address tables in this file in the same change.

## Name grants (whitelisting)

Reserved registration is gated on `DotnsNameWhitelist`. A grant binds one label to one beneficiary address and is single use: `registerReserved` requires a grant naming `registration.owner`, spends it on the mint, and refuses a second attempt. Until then the label is the grantee's alone: `register` refuses it with `NameGranted`, and the PoP controller refuses to issue or reserve it with `PersonhoodNameUnavailable`, for every caller. A grant expires `grantDuration` after it is made (30 days by default), and an expired grant reads as Open everywhere. See the [README economics section](./README.md#economics) for what a grant does and does not confer; this section covers the mechanics.

`registerReserved` also needs `nameEscrow` registered, and reverts with `EscrowNotConfigured` without it. The mint charges nothing, but it seeds a zero-amount escrow release position so the granted name stays inside the normal release lifecycle; a name minted without one could never be released and would leave circulation permanently. For the same reason the path reclaims from escrow instead of minting when the escrow still holds the token, which is how a released reserved-tier label is granted again.

**Every decision about who holds a name is a substrate Root dispatch.** Granting, revoking, accepting, rejecting and reserving require it, and a signed call reverts with `NotGovernance`. No signed account can make them, the bootstrap owner included: it configures and upgrades and never allocates. The request window and the caps are maintenance values that Root or the maintainer account sets (see [Configuration is Root or the maintainer account](#configuration-is-root-or-the-maintainer-account)); any other caller reverts with `NotRootOrMaintainer`.

Claims are the public side. While the request window is open, anyone can file a claim on an Open name, for themselves or on a beneficiary's behalf, and `NameRequested` names both the beneficiary and the submitter. A beneficiary deletes a pending claim filed in their name with `withdrawClaim`, which frees its slot. Accepting, granting, revoking or reserving a name ends its round of claims in one write and emits `ClaimsCleared`, so the cost of a grant does not depend on how many claims the name holds; `NameRejected` comes only from `reject`. A beneficiary can withdraw before a referendum executes, so an `accept` or `reject` on that claim then reverts with `NotRequested`: bundle several whitelist decisions with `utility.force_batch`, which runs every other call when one fails. `utility.batch` stops at the failed call, and `utility.batch_all` undoes the whole bundle.

That is the point of the design. As a security measure, no single key can grant a name; a grant costs a referendum, or on a test network a sudo-dispatched Root call.

Two bootstrap-owner routes reach the same outcome while the owner holds the role. `DotnsProtocolRegistry.set` is `onlyRootOrOwner`, so the owner can point the `nameWhitelist` key at a contract whose `isGrantedTo` returns true for everything. The same key gates the other paths too: `register` and gateway personhood issuance read it to keep granted names for their grantees, so a whitelist that reverts, or reports a grantee for every name, blocks both. `DotnsRegistrar.addController` is `onlyRootOrOwner`, and a controller can mint any available name directly, without the whitelist at all. Both routes close when Root renounces the bootstrap owner on `DotnsProtocolRegistry`, after which only Root reaches them.

The controller carries no roles either. It reads grants and consumes them, so `setRole` on the controller reverts with `UnsupportedRole`.

### Dispatching a grant

The dispatch is a Substrate extrinsic with the contract call nested inside it:

```
Root origin
  └─ Revive.call { dest: <DotnsNameWhitelist H160>, value: 0, data: <EVM calldata> }
       └─ grantName(string,address)
```

`Revive.call` must target the dotNS contract itself. Every Root gate checks that Root called that contract directly, so a Root call relayed through another contract, such as `Multicall3` or a batching helper, reaches the gate with the relay as caller and is refused.

`cast` can be used for the innermost layer to encode `data`:

```bash
# grant one label to one beneficiary
cast calldata "grantName(string,address)" "$LABEL" "$ADDRESS"

# grant several labels to one beneficiary, up to maxGrantBatch
cast calldata "grantNames(string[],address)" '["alpha01","beta02"]' "$ADDRESS"

# release an unspent grant
cast calldata "revokeName(string)" "$LABEL"
```

Building the `Revive.call` around that hex and dispatching it as Root is done on the Substrate side. Wrap it in `Sudo.sudo` on a test network; put it up as a referendum on a production one. Both produce the same Root origin the contract checks, so the same `data` works either way.

The gas and storage-deposit limits belong to the `Revive.call` extrinsic rather than the contract call. Dry-run the call to size them rather than guessing, as an underestimate fails the whole dispatch.

### Reading state

These views are open and need no authority:

```bash
cast call "$WHITELIST" "isGrantedTo(string,address)(bool)" "$LABEL" "$ADDRESS"
cast call "$WHITELIST" "statusOf(string)(uint8)" "$LABEL"
cast call "$WHITELIST" "grantExpiresAt(string)(uint64)" "$LABEL"
```

A grant that has been spent or has expired reads `false`, so `isGrantedTo` also distinguishes a live grant from a consumed or lapsed one. `grantExpiresAt` returns the timestamp a live grant expires at, and zero when the label holds none. `$WHITELIST` is the `DotnsNameWhitelist` address for the target network, read from the protocol registry under the `nameWhitelist` key or taken from the [deployment manifest](#addresses), never hardcoded across networks.

### Configuration is Root or the maintainer account

`setWindow`, `setMaxClaimants`, `setMaxReasonBytes`, `setMaxGrantBatch` and `setGrantDuration` accept Root or the maintainer account. The deploy cannot configure them, so the values `initialize` sets are what a fresh network starts with; check the defaults in `DotnsConstants` are the ones you want at launch.

The maintainer account can move a value only in the direction that cannot disrupt what is under way. It can raise `setMaxGrantBatch` and `setGrantDuration` but not lower them. It never opens a request window: it can only lengthen one that Root opened or scheduled, up to `WHITELIST_MAINTAINER_MAX_WINDOW` from its opening. While a window is open or scheduled it can only raise `setMaxClaimants` and `setMaxReasonBytes`. Root can set any value.

## Deterministic addresses (CREATE3)

Every contract in the pipeline is deployed through a CREATE3 factory, so its address is a pure function of the factory address and a salt. It does not depend on the deployed bytecode, the constructor arguments, the deployer's nonce, or (for a proxy) the implementation behind it. This is what lets the same logical contract land at the same address on every chain, and lets an implementation be upgraded without moving its proxy.

The salt is derived in `BaseDeployer.s.sol`:

```text
salt = keccak256(abi.encodePacked(CREATE3_SALT_NAMESPACE, ":", label, ":", kind))
```

- `CREATE3_SALT_NAMESPACE` is `dotns.create3.v1`. It deliberately excludes the chain id so addresses match across chains.
- `label` is the manifest name for the contract, for example `DotnsRegistrar` or `Multicall3`.
- `kind` is `implementation` or `proxy` for a UUPS proxy pair, or `contract` for a non-upgradeable contract.

So a contract's address is fixed by exactly three inputs: the factory address, the salt namespace, and its label (plus kind). Keep all three stable and the address is stable. Bytecode, constructor arguments, and the deployer account do not affect it.

Choosing and changing addresses:

- To add a new contract with a stable cross-chain address, give it a unique `label` and deploy it through the BaseDeployer CREATE3 helpers (`_broadcastDeployUups` for a UUPS proxy, `_broadcastDeployCreate3` for a plain contract). Its address is then fixed for that label.
- To intentionally move the entire address set (a clean re-deploy that must not collide with the previous one), bump `CREATE3_SALT_NAMESPACE` (`v1` becomes `v2`). Every address shifts together.
- Do not reuse a `label` for a different contract. The wire stage and external tooling key off stable labels, so a reused label silently repoints them.

Two other manifest entries are not CREATE3-derived: `LabelStoreBeacon` and `UserStoreBeacon`. They are deployed inside the `StoreFactory` initialiser, which runs by delegatecall from the proxy constructor, so they are owned by the `StoreFactory` proxy and their addresses are `keccak(StoreFactory proxy, nonce)`. Owning them from the proxy is what keeps store-implementation upgrades available across a factory upgrade: the beacons answer to an address whose logic can be replaced, rather than to the code deployed on day one. They stay put across resets while the initialiser is unchanged, but a change to it can move them. This is deliberate: only the core CREATE3 contracts are guaranteed stable, so do not treat the beacon addresses as network-stable, read them from the manifest or the factory.

The one address that is not CREATE3-derived is the CREATE3 factory itself: it bootstraps the scheme, so it cannot deploy itself. The first deploy stage deploys it directly and records it on the protocol registry under the `CREATE3_FACTORY` key; every later stage resolves it from there rather than from an environment variable. Because every other address is derived from the factory's address, the factory must sit at the same address on each chain for the rest of the set to match. Deploy it as the deployer's first transaction on a fresh account (or through a deterministic singleton deployer) so its nonce-derived address is identical across chains. Every factory deploy uses the canonical code in `scripts/deploy/Create3FactoryCode.sol`, so the factory has the same codehash on every chain. A factory passed in through `CREATE3_FACTORY` must run that code, otherwise the stage fails: any contract can sit at a configured address, and only the genuine factory deploys to the addresses the pipeline predicts. The canonical code is the `Create3Factory` build apart from the compiler metadata, which hashes the sources and the compiler settings, so any edit to them, comments included, changes it. Unit tests check this, and the canonical code is never regenerated: any other codehash would make the scripts reject the live factory.

### Occupied addresses, and what a resume will adopt

A CREATE3 address can already hold code when the pipeline reaches it. Either the run is a resume and that code is its own earlier deployment, or someone else put it there: `Create3Factory.deploy` is permissionless and the salts above are a pure function of public constants, so any dotNS address can be occupied in advance by anyone who reads them off a live deployment.

The pipeline adopts an occupant only when its runtime code is what this run would have deployed, and fails the whole stage otherwise. It never adopts on faith, and it never silently writes a foreign contract into the protocol registry or the manifest.

Matching works in two steps, in `BaseDeployer._requireExpectedCode`:

- For an artefact without immutables, an exact codehash match is accepted immediately. This covers `ERC1967Proxy` and every plain contract. An artefact with immutables never takes this path: the artefact's runtime code has its immutables zeroed, so an occupant built with zeroed immutables would match it.
- Otherwise the artefact carries immutables, whose values are baked into runtime code, so no fixed codehash exists to compare against. The pipeline deploys the artefact twice locally, with this run's constructor arguments, and compares the occupant against those references. Bytes that agree across both references are what those arguments produce and must match. Bytes that differ between them are address-derived and vary on every honest deploy, so they are left out of that comparison and checked by value instead: a word that holds the reference copy's own address must hold the occupant's own address, and a word that holds an address the constructor deployed must point at the same code.

The reference copies are throwaway and are deployed with broadcasting paused, so they are never sent as transactions.

That second step is what rejects a genuine artefact deployed against someone else's constructor arguments: a real `DotnsPopLens` pointed at an attacker's protocol registry has the right length and shape, and differs only in the values its constructor wrote.

**What the bytecode check cannot cover.** Address-derived immutables legitimately differ on every deploy, so they are checked by value, not by bytes. Only `UUPSUpgradeable.__self` is in that class now, and every UUPS implementation carries it, so an occupant's `__self` must be its own address. `StoreFactory` used to be the case that mattered, because it minted its own beacons into immutables; behind a proxy it holds the beacons and `protocolRegistry` in storage and carries no immutables of its own, so its implementation compares exactly. Immutables set from a constructor argument stay inside the comparison, which is what rejects an artefact built against someone else's addresses: `DotnsPopLens.protocolRegistry`, `DotnsFlatPricing.deposit` and `DotnsCostModelRegistry.protocolRegistry` are the ones that remain. Proxy storage is never covered here, since it is not runtime code: that includes the protocol registry's owner and each contract's `protocolRegistry` pointer. Every contract reads its bootstrap owner through that pointer, so a genuine proxy initialised against someone else's registry would report any owner that registry chooses. The pipeline therefore adopts an existing proxy only when `DOTNS_RESUME=true` marks the run as a resume. The protocol registry's owner and TLD are asserted as soon as the registry is deployed or adopted, before anything is written through it, and the wire stage asserts them again along with every contract's pointer to this deployment's protocol registry.

The beacons are checked separately. The verification stage asserts that each beacon's code is the `UpgradeableBeacon` artefact, that the factory owns it, and that its implementation is the `LabelStore` or `UserStore` artefact this release builds. None of the three contracts carries immutables, so each comparison is exact apart from the compiler metadata at the end of the code. The metadata hashes the sources and the compiler settings, so it changes with edits that leave the logic untouched, and the beacons and implementations already deployed on live networks carry an earlier build's metadata.

The beacon's own code is pinned before the other two are read, because `owner()` and `implementation()` are views: a bespoke contract can answer them correctly once and differently afterwards. Ownership is asserted because `upgradeLabelStoreImplementation` is `onlyRootOrOwner` on the factory, so a beacon owned by anything else leaves every store on the network following an implementation that governance cannot rotate.

**Recovering a burned address.** An occupant that fails the check cannot be evicted: CREATE3 slots are single use. Set `DOTNS_SALT_VERSION` to a value above `1` to move the whole set onto fresh addresses; the salt then gains a `:<version>` suffix. This is a recovery lever, not routine configuration, and every address moves together.

**A note for anyone adding an initialiser.** Proxies are initialised inside the `ERC1967Proxy` constructor, so there is no window in which a deployed proxy is uninitialised. One consequence is easy to trip over: the caller during initialisation is the deploying contract, so an initialiser must not call its own `onlyRootOrOwner` setters, which would reject it. Because the initialiser runs during construction, such a revert surfaces as CREATE3's opaque `DeploymentFailed()` rather than the underlying error. Seed values through internal helpers instead.

### Keeping the factory address stable across chain resets

The "first transaction on a fresh account" rule only holds while the deployer key stays pristine. In practice the same key also runs upgrades and other operations, so on a chain reset it is no longer at nonce 0 when the pipeline runs, the factory lands at a new address, and every downstream address shifts with it. Because only the factory is nonce-sensitive, the fix is to isolate just the factory onto a single-purpose key and have the pipeline reuse it.

The single command does both steps, feeding the factory address into the pipeline:

```bash
bun run deploy:all
```

It runs `deploy:factory` (from the dedicated `dotns-factory` key, which asserts nonce 0 and lands the factory at its deterministic address), then runs the pipeline with `CREATE3_FACTORY` set to that address so `DeployCore` reuses it. On every fresh chain this reproduces the same address set.

The whole pipeline is idempotent, so a re-run resumes an interrupted deploy. Rerun the same command with `DOTNS_RESUME=true`: each stage adopts any contract already present at its deterministic address and skips re-initialising an adopted proxy, so the rerun deploys only what is missing and leaves everything already deployed untouched. Without `DOTNS_RESUME=true`, a stage that finds a proxy already at its address aborts. This is the recovery path when the adapter stalls a transaction part way through.

Idempotent is not the same as always succeeding. Both adoption and the final verification compare what is on chain against the artefacts of the release being run, so a chain that has moved away from them fails rather than reporting a clean no-op. Rotating a store implementation through `StoreFactory.upgradeLabelStoreImplementation` is the case to expect: verification then fails on the beacon implementation until the release being run is the one that was rotated to. Re-running a stage against a chain that is ahead of, or diverged from, the checked-out release is therefore not a safe no-op.

The two steps can also be run separately:

```bash
# 1. deploy (or confirm) the factory from the single-purpose key
ACCOUNT_NAME=dotns-factory RPC_URL=paseo bun run deploy:factory
# 2. run the pipeline reusing it (the shared pipeline/upgrade key can be at any nonce)
CREATE3_FACTORY=0xYourFactory bun run deploy
```

On a local dev chain that can impersonate accounts, `FACTORY_UNLOCKED_SENDER=<factory deployer address>` makes `deploy:factory` send through the node's unlocked accounts in place of a keystore. The Deploy Contracts workflow uses it with `anvil_impersonateAccount`, so CI reproduces the canonical factory address without the factory key, which only the release workflows read.

With `CREATE3_FACTORY` unset, `DeployCore` mints a fresh factory as before. On the next reset, `deploy:all` redeploys the factory from the same single-purpose key (nonce 0 again on the fresh genesis) to reproduce the same factory address.

## Deployment manifests

Every stage writes its output to a shared JSON manifest. Later stages read the addresses written by earlier stages from the same file.

The manifest folder defaults to a mapping from the current chain id:

| Chain id | Default manifest folder |
| ---: | --- |
| 420420422 | deployments/passethub-testnet |
| 420420417 | deployments/paseo-assethub |
| 420420420 | deployments/paseo-local |
| other | deployments/localhost |

Some environments cannot be told apart by chain id alone. A previewnet and a next environment reached through the same local ETH-RPC adapter both report 420420417, so the default mapping would write both to `deployments/paseo-assethub/420420417.json`, and each fresh deploy would overwrite the previous network's manifest.

Set `DEPLOYMENT_NETWORK` to name the subdirectory explicitly and keep each upstream's manifest separate:

```bash
DEPLOYMENT_NETWORK=paseo-previewnet bun run deploy
```

The deploy runner and every Solidity stage honour the same variable, so the bash-side manifest path and the on-chain stage output stay in step. When it is unset, the chain-id default above applies.

The manifest filename is the numeric chain id with a .json extension.

Examples:

```text
deployments/paseo-assethub/420420417.json
deployments/paseo-local/420420420.json
```

A manifest holds exactly one address per contract, the current one. Each deploy overwrites the entries it produces, so the file always describes the latest deployment for that network and never a history of them. Previous address sets exist only in this repository's git history. Nothing else is in there either: no implementation addresses behind the UUPS proxies, and no record of which commit was deployed.

## Troubleshooting

If the adapter is not responding, confirm Docker is running and that port 8545 is free. The compose health check uses eth_chainId against http://localhost:8545.

If the deploy script says PRIVATE_KEY is required, the configured ACCOUNT_NAME has not yet been imported into the Foundry keystore. Populate .env once, or provide PRIVATE_KEY and ACCOUNT_PASSWORD through the shell environment.

If the deploy script fails after importing the key, .env is intentionally left in place. Correct the failed field or network issue and rerun the same command, with `DOTNS_RESUME=true` if a stage had already deployed contracts.

If the deploy script succeeds, .env should be gone. Future runs should use the keystore account and should not require the deployer private key.

If a stage fails part way through, rerun the same command with `DOTNS_RESUME=true`. Each stage adopts any contract already at its deterministic address and skips re-initialising an adopted proxy, so the rerun resumes from where it stopped and deploys only what is missing. Later stages read the deployment manifest for wire-up, so if you edit the manifest by hand keep it consistent with what is actually on chain, or the wire-up can fail.

A failure naming a beacon implementation or an unexpected occupant usually means the chain and the checked-out release disagree rather than that anything is wrong on chain. Check out the release the chain is actually running before rerunning.

## Addresses

The deployment manifest for a network is the only place in this repository that records its addresses:

```text
deployments/<network>/<chain-id>.json
```

Every network deployed through the shared CREATE3 factory lands on the same address set, so those manifests agree with each other; a chain deployed through a different factory has its own set, and a chain id alone does not identify one, since several networks report the same id. The Paseo networks below share one set and differ only in TLD. Polkadot Asset Hub was deployed through a different factory, so it has its own set.

| Network | TLD |
| --- | --- |
| Paseo Asset Hub Previewnet | `.testnet` |
| Paseo Asset Hub Next V2 | `.paseo` |
| Polkadot Asset Hub | `.dot` |

Each release also publishes the same addresses as `deployments.json`, attached to the release and at the root of `dotns-abis-<tag>.zip`, for consumers outside this repository. See [`RELEASE_ARTIFACTS.md`](./RELEASE_ARTIFACTS.md).

### Paseo Asset Hub Next, and why its manifest folder is ambiguous

`deployments/paseo-assethub/420420417.json` is Paseo Asset Hub Next, reached at
`https://eth-rpc-paseo-next.polkadot.io`. Chain id 420420417 is shared with other Paseo-style
environments, including the public Polkadot Hub TestNet gateway, which answers on that id and has
no code at any of these addresses. Point the fork adapter at the wrong one and every address
resolves and every call reverts for reasons that look like anything but the real cause.

The public gateway also answers `eth_getLogs` with an empty result for every range, not an error,
so anything derived from a log replay against it looks like it worked and is empty. Nothing in
this repository depends on that: the store migration reads its holders from the factory's own
`getLabelStores` and each store's `owner`. Worth knowing before reaching for logs to answer a
question about this network. Use an archive node, or Blockscout at
`https://blockscout-paseo-next.polkadot.io`.

### The deployed code is not always the code in a release

This network's proxies are upgraded in place from the `dev/paseo-upgrades` branch, which is
never merged to `master`, so no release tag describes what they run exactly:

- `DotnsRegistrarController` runs code that differs from the release. It carries a retained
  storage slot that keeps `protocolRegistry` where the live proxy has it. An implementation built
  from the tag reads that field one slot early, as the zero address, so the branch build is the
  only deployable one. The source differs by that slot alone, and it shifts every storage offset
  after it in the compiled code.
- `DotnsProtocolRegistry`, `DotnsRegistrar`, `DotnsPopController` and `UserStore` declare
  shorter gaps than the release, because Paseo's proxies received fields earlier, and
  `DotnsNameWhitelist` keeps an unused declaration of a storage namespace its proxy holds.
  Nothing is declared after a gap, so their logic is the release's; the declarations exist so the
  layout check accepts the upgrade from what Paseo holds.
- The codehashes of those five still differ from a release build, because the metadata the
  compiler appends covers the source. The same holds for `PopRules`, which imports
  `DotnsRegistrar`, and for `StoreFactory`, which embeds `UserStore`'s creation code. Compare a
  codehash on this network with the chain or with a build of this branch.
- `protocolVersion()` names the release the deployment tracks. `verify --tag` compares each
  declared codehash with the code executing on chain. A step declares, for each key, the
  codehash of the implementation its plan installs, and its verification compares that with
  the chain after the dispatch, so every key verifies. A drifting key is a real finding.

No account owns these contracts: `owner()` is the zero address on every proxy. Every upgrade is a Root
call, and so is every governance function while no maintainer account is set. The sudo key
dispatches Root calls on this network. An upgrade
step plans that call, and `scripts/js/root-call.mjs` builds and dry-runs it: see `CONTRIBUTING.md`
(Upgrade-PR workflow).

Before a step deploys, re-run `scripts/shell/verify-snapshots.sh` against the network. It compares
every snapshot with the implementation actually deployed, which is the only check that catches a
snapshot describing code that stopped running months ago.

### Lite usernames issued before the numeric namespace

Lite usernames issued before that upgrade were recorded as atomic labels under the top level. The
current code addresses a lite name at the container-then-stem node instead, so a pre-upgrade lite
name is not read by the new path, and its subname node is free to be issued afresh. That overwrite
is accepted: the numeric namespace is the intended shape. Nothing reads the old records, and they
are not migrated.

Prefer reading an address from the protocol registry at runtime. Every consumer contract exposes `protocolRegistry`, and the registry resolves each well-known key in `DotnsConstants`, so one known address is enough to reach the rest and the chain stays the authority.
