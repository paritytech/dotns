# Paseo Asset Hub Next: broadcast order for the v2.0.1 in-place upgrade

Upgrades the deployment from v1.1.0 to v2.0.1 and hands its administration to Root. Every
console step is one `scripts/deploy/upgrade.sh` invocation under the bootstrap owner
`0x00926e1d403B1582Ba73F22262142D33fDE65291`, broadcast through CI with one label per step; see
"Broadcasting through the review PR" below. Three calls need a Root origin and are dispatched on
the chain itself.

Every proxy and all four store beacons change code. `DotnsCostModelRegistry` is not upgradeable
and is replaced by a new deployment.

## Order

| # | Who | Step | What it does |
| --- | --- | --- | --- |
| 0 | Runtime, Root | Prerequisites | A runtime whose gateway calls the current entrypoints, and the gateway pointed straight at `DotnsPopController`. |
| 1 | Console | `UpgradeFollowers` | Upgrades the twelve proxies that read their owner from the protocol registry. |
| 2 | Console | `UpgradeStoreBeacons` | Points the four store beacons at one new `LabelStore` and one new `UserStore`. |
| 3 | Console | `UpgradeProtocolRegistry` | Upgrades `DotnsProtocolRegistry` and fills its key listing. |
| 4 | Console | `MigrateCostModelRegistry` | Deploys the new cost model registry, registers the pricing model, moves the `costModel` key. |
| 5 | Console | `DeclareRelease` | Declares every codehash, then `2.0.1`. |
| 6 | Root | Whitelist caps | `setMaxClaimants(24)` and `setMaxGrantBatch(32)`. |
| 7 | Console | `RenounceBootstrapOwner` | Gives up the bootstrap owner's powers everywhere. Irreversible. |

What fixes the order:

- **Followers before the protocol registry.** The registry holds the bootstrap owner every
  follower reads, and its `renounceOwnership` walks the key listing step 3 fills.
- **`DotnsRegistry` before `DotnsNameEscrow`**, inside step 1. The escrow's upgrade call clears
  the records of the names it holds through `DotnsRegistry.clear`, which only the new registry
  has.
- **`StoreFactory` before the beacons.** Step 2 refuses to run until the factory that moves the
  beacons runs the new build.
- **The protocol registry before the cost model registry.** The new cost model registry reads its
  owner from the protocol registry. Step 4 refuses to run before step 3.
- **The declaration after every code change.** It is a claim about the whole deployment. An
  abandoned run leaves `1.1.0` declared, which clients read as an older network.
- **Root before the renouncement.** Step 7 refuses to run until `2.0.1` is declared and the
  whitelist caps are within the new limits. Only Root can lower them, so caps within the limits
  show that a Root call passes the gate behind a proxy on this runtime.

Step 1 runs two upgrade calls with their swaps: `DotnsNameWhitelist.initializeGrantExpiry()`, and
`DotnsNameEscrow.clearCustodyOnUpgrade()`, which is passed because the escrow holds released
names. Step 3 runs `DotnsProtocolRegistry.initializeKeys()`.

`DotnsPopController.setReservationDuration` is left alone: the stored duration is already 30
days.

## Step 0: prerequisites

Both are checked by `scripts/shell/check-gateway.sh`, which the console also runs before step 1:

```bash
scripts/shell/check-gateway.sh
```

- **The runtime's gateway pallet calls the current `DotnsPopController` entrypoints**
  (individuality-community v0.3.7 or later). The new controller has no legacy entrypoints, so an
  older gateway reverts on every issuance and reservation. The spec version does not settle this:
  the check reads the runtime metadata.
- **The gateway dispatches straight to the controller.** Root dispatches
  `DotnsGateway.set_dispatcher_address(0xCC932348606cc1f3318cADeC5A5Cd2CA447f8a4b)`. The new
  controller accepts a gateway call only when Root is its immediate caller, and the gateway
  dispatches through the forwarder `0xa889cca3fb4b07b98a11cc54c10f13dda20bc3db` until then.

The deployed controller accepts both changes. It already has the current entrypoints, and it
checks the origin of the transaction, so a direct call from the gateway passes. They can land in
either order, and any time before step 1.

The runtime also needs `pallet-revive` 0.22.0 or later, so that `callerIsRoot()` passes a Root
call behind a proxy. Step 6 is what shows it on chain.

## Before anything is broadcast

```bash
RPC_URL=https://eth-rpc-paseo-next.polkadot.io scripts/shell/verify-snapshots.sh

PASEO_FORK_RPC=https://eth-rpc-paseo-next.polkadot.io \
  RPC_URL=https://eth-rpc-paseo-next.polkadot.io scripts/shell/fork-tests.sh
```

Run both on the day. Every `*Old.sol` snapshot that has a deployed counterpart must reproduce the
implementation deployed now. The fork suite includes `PaseoV201CampaignForkTest`, which runs every
console step in order on one fork and ends on a verified `2.0.1` declaration with no owner
anywhere and issuance working end to end.

Record the state the close-out compares with: `owner()` and the implementation of every proxy,
the implementation of the four store beacons, every protocol registry key, and the cost model
registry's `currentVersion()` and `current()`.

## Broadcasting through the review PR

The workflow (`.github/workflows/paseo-upgrade-step.yml`) lives only on `dev/paseo-upgrades` and is
triggered by labels on an open review PR into master. One step:

1. Add the label `run:<Script>` to the review PR, for example `run:UpgradeFollowers`.
2. The run pauses on the `testnet-upgrades` environment. Approve it there. The run is pinned to
   the PR's head commit at label time, so a push after labelling does not change what an approval
   executes.
3. Before an upgrade step, the job checks the snapshots of the contracts that step upgrades
   against the chain. Before step 1 it also runs the gateway check.
4. The job starts the local ETH-RPC adapter, broadcasts the one script, uploads the broadcast
   record and the manifest as artifacts, comments the outcome on the PR, and removes the label.
5. Retry by re-adding the label.

Setup:

- Environment `testnet-upgrades`: required reviewer(s), secret `DOTNS_ADMIN_KEY` (the bootstrap
  owner's key), variable `DOTNS_RELEASE_TAG` set to `2.0.1`.
- Leave the environment's deployment branch policy unrestricted. A `pull_request` run deploys from
  `refs/pull/N/merge`, which no branch-name pattern matches.
- The labels:

```bash
for s in UpgradeFollowers UpgradeStoreBeacons UpgradeProtocolRegistry \
  MigrateCostModelRegistry DeclareRelease RenounceBootstrapOwner \
  RollbackDotnsProtocolRegistry RollbackDotnsPopController RollbackDotnsRegistrarController \
  RollbackDotnsNameEscrow RollbackDotnsRegistrar RollbackDotnsNameWhitelist RollbackPopRules \
  RollbackStoreFactory RollbackDotnsPopResolver RollbackDotnsReverseResolver \
  RollbackDotnsContentResolver RollbackDotnsResolver RollbackDotnsRegistry; do
  gh label create "run:$s" --repo paritytech/dotns --color 4FEF0F \
    --description "Broadcast $s on Paseo (gated)" --force
done
```

- Enable the console once the review PR is open: `gh workflow enable "Paseo Upgrade Step"`.

## After each step

Verify from an independent client before the next label. The workflow's green check means the
transactions landed. Reading the chain back is what this checklist is for.

- **Step 1:** `cast implementation <proxy>` moved for all twelve proxies and `owner()` still
  answers the bootstrap owner on each. On the escrow, `releasedTokenCount()` is unchanged. A
  gateway reservation and issuance still land.
- **Step 2:** `implementation()` moved on all four beacons, and each pair serves one address.
  `getLabelStoreCount()` and `getUserStoreCount()` are unchanged on both factories, and a label
  store behind the legacy beacon still lists its labels.
- **Step 3:** the registry's implementation moved, `owner()` is unchanged, and `keys()` lists
  every key that is set.
- **Step 4:** `get("costModel")` answers the new registry, whose `currentVersion()` and
  `current()` equal the replaced one's. The job's manifest artifact records the new address under
  `DotnsCostModelRegistry` and the replaced one under `DotnsCostModelRegistryLegacy`. Commit that
  manifest to the review PR's branch before step 5: `DeclareRelease` and `RenounceBootstrapOwner`
  read both labels from it.
- **Step 5:**

```bash
node scripts/js/release-metadata.mjs verify --network paseo-assethub \
  --rpc https://eth-rpc-paseo-next.polkadot.io --tag v2.0.1
```

- **Step 6:** `maxClaimants()` is `24` and `maxGrantBatch()` is `32`.
- **Step 7:** `owner()` is the zero address on every proxy, on both cost model registries and on
  `StoreFactoryLegacy`.

## Step 6: whitelist caps

`DotnsNameWhitelist.setMaxClaimants` and `setMaxGrantBatch` accept only Root or the maintainer
account, and no maintainer is set, so the console cannot call them. Root dispatches both as
`Revive.call`s to the whitelist proxy `0x420166cD67Ca0233094E492a4BbA67045eD7C38C`, in one
`utility.batch_all`:

- `setMaxClaimants(24)`: the stored 64 is above the new limit of 30;
- `setMaxGrantBatch(32)`: the stored 100 is above the new limit of 36.

Dispatch them after step 1. The deployed whitelist checks the origin of the transaction and
would accept the same calls, which shows nothing about the new gate, and step 7 takes caps
within the limits as its evidence that Root passes it.

The caps come before step 7 only to prove on chain that a Root call passes the new governance
checks while the bootstrap owner can still act. Root keeps both setters, so the same calls
would also work after step 7.

## Step 7: what the renouncement ends

After step 7 no account can upgrade, roll back or configure anything. Root is the only
governance. Two contracts outside the registry's keys lose their owner in the same run:

- the replaced cost model registry, which nothing reads any more;
- `StoreFactoryLegacy`, which owns the beacons the oldest label stores follow. Those beacons stay
  on the implementation step 2 gave them for good: no account, Root included, can move them
  again.

Run it only once the release verify is clean, a gateway issuance has landed on the new
controller, and nothing is left to roll back.

## If a step fails

Stop. Every console step can be re-run by re-adding its label, and broadcasts only what is
missing:

- `UpgradeFollowers` skips each proxy that already runs the new build, and passes an upgrade call
  only to a proxy that has not run it.
- `UpgradeStoreBeacons` leaves alone each beacon that already serves the new build.
- `UpgradeProtocolRegistry` broadcasts nothing once the proxy runs the new build.
- `MigrateCostModelRegistry` adopts the registry already at its address, skips a model already
  registered, and writes the key only while it points elsewhere.
- `DeclareRelease` writes the version last, so a failure before that leaves `1.1.0` declared.
- `RenounceBootstrapOwner` broadcasts nothing once the owner is renounced.

Between the first swap of step 1 and the last, the deployment runs a mix of both builds, and a
call that crosses from one to the other can revert. If step 1 dies part way, re-add its label
straight away.

Do not skip ahead to `DeclareRelease` to tidy up. Declaring a release the deployment does not
fully run is the one state the declarations cannot represent.

## Rolling back

A rollback is an emergency action, for a failure that an upgrade forward cannot repair.

Until step 7, the bootstrap owner can point any proxy back at the implementation it ran before
this campaign, with one `upgradeToAndCall` and no deployment. Each proxy has its own label,
`run:Rollback<Proxy>`. `RollbackProxy` holds the addresses below, and the fork suite checks them
against the chain.

Roll back in the reverse of the upgrade order, the protocol registry first: the table reads top
to bottom in that order. A single rollback leaves the deployment on a mix of both builds.

| Proxy | Implementation before this campaign |
| --- | --- |
| DotnsProtocolRegistry `0xD19e3D0C97CF501125a04A97405e3e6592fa846E` | `0x1151570283ceb8320D7e0feA7caD33246F13a145` |
| DotnsPopController `0xCC932348606cc1f3318cADeC5A5Cd2CA447f8a4b` | `0x698b60F3F9Da3a6F8796Ce396ceC22f761FDbA25` |
| DotnsRegistrarController `0xBdaA01bD1bA67d709F2b1fF286Da0d854977EA30` | `0xa0e1FFaaD66142a72d6cde7352F3D0D2eFF0CDb9` |
| DotnsNameEscrow `0x4881Afb78e7C908cAe818168B926229D93376520` | `0x0FBAaeB9DB7c210E90Fb33F60AAD8E33C9a7f8F3` |
| DotnsRegistrar `0x4f06E818Ba3d987704fd91cf3d868E4b019106Ab` | `0xd3BD10342853C903fbFdE286B61F548ABBEfe5Ab` |
| DotnsNameWhitelist `0x420166cD67Ca0233094E492a4BbA67045eD7C38C` | `0x1E839f32eDE9d63250455E5D2a1db4e760ada07d` |
| PopRules `0x747B456bE03aec0b42bd85C51513730FBD45DA31` | `0xAd9D1d6cBb9DF2000c314d06D766952f60943Ac7` |
| StoreFactory `0x99605a926FcB40aB520F659c6505E5ff862771f6` | `0x82EDE029755d5B8D048dddA3b1DcBEFcdb28bAe1` |
| DotnsPopResolver `0xDaC984884EcA8Fc44011f1D6C49B27828390A72B` | `0xeb29aDfdc9014B89fb1ecDF993aC06F5948344EF` |
| DotnsReverseResolver `0xee3883d7eB60Ee9BCD7F3bcD8f2f05302A9Cc035` | `0x44f966ffd89aF3fEf81f763BD3Bbdb59E7086251` |
| DotnsContentResolver `0x7F74D7CD50f5a834270E2ad395a01b01891AB37d` | `0xd616268936dBB4962a3595A30fC1493dF8C25aD8` |
| DotnsResolver `0xbd1165E549DF96F083c0A16f61590927bC187009` | `0xb1BDf6Ae3952228476E69d94F6256c377690f140` |
| DotnsRegistry `0xf34054fd76BbF85f216cf9908226D5f0A72E50CA` | `0x059beA24d79f91581D61C346730E1E056e814A23` |

A rollback returns code and nothing else:

- The storage the upgrade calls wrote stays, and the previous code never reads it. The records
  `clearCustodyOnUpgrade` cleared stay cleared.
- A proxy that has run its upgrade call keeps its initialised version, and step 1 or 3 skips that
  call when the proxy is upgraded again.
- The previous `DotnsPopController` accepts the gateway's direct calls, so the dispatcher address
  stays as it is.

The beacons and the `costModel` key have no rollback label. The owner points each beacon back
with `upgradeLabelStoreImplementation` and `upgradeUserStoreImplementation` on the factory that
owns it, and sets the `costModel` key back with `DotnsProtocolRegistry.set`.

| Beacon | Implementation before this campaign |
| --- | --- |
| LabelStoreBeacon `0x2227d9807F5A71332Aaa0640643030f2A3bf84cD` | `0x665441210e8399dfEF33253d447Bd30AB9dEBc9D` |
| UserStoreBeacon `0x3d1Ca165f7A5e387C2df02DB2FadD3149c1C72ad` | `0x20b9277E37DB5e63BFBF61593b48E15908Ac738F` |
| LabelStoreBeaconLegacy `0xb57Ebc2e7085616d4906D1fE49af1cE13f7dffeF` | `0x1d160244A1C1dEc11369c52A0497f2dcDa4B27A1` |
| UserStoreBeaconLegacy `0xb7C995601679840d36F37E86DB2d7dF30797eC5C` | `0x3E312f3FcD58a065df8446647C3660e2860d0965` |

The replaced cost model registry is `0x8bfd1f0957e73716732e725802f13830B5682da4`.

## Close-out

Once step 7 has landed and the release verify is clean: compare the registrar controllers, the
registry keys and the beacons with the state recorded before the campaign, disable the console
with `gh workflow disable "Paseo Upgrade Step"`, close the review PR, tag the branch head
`upgrades/paseo-nv2-v2.0.1`, and point `.github/workflows/storage-layout.yml` at that tag.
