# `paseo-assethub`

`420420417.json` is **Paseo Asset Hub Next**, reached at `https://eth-rpc-paseo-next.polkadot.io`.

The note lives here rather than in the manifest because the manifest is address-only by
contract: `BaseDeployer.initDeployment` parses every key in it as an address, and so does
`release-metadata.mjs`. A text field added there fails the deploy pipeline on its first read.

## The chain id does not identify the network

Chain id 420420417 is shared with other Paseo-style environments, including the public Polkadot
Hub TestNet gateway at `https://services.polkadothub-rpc.com/testnet`, which answers on that id
and has no code at any of these addresses. An adapter or fork pointed at the wrong one resolves
every address here and finds all of them empty, so calls revert for reasons that look like
anything but the real cause. The fork tests assert code is present at each address they resolve,
which turns that into a clear failure instead of a confusing one.

That gateway also answers `eth_getLogs` with an empty result for every range, not an error,
so anything derived from a log replay against it looks like it worked and is empty. Nothing in
this repository depends on that: the store migration reads its holders from the factory's own
`getLabelStores` and each store's `owner`. Worth knowing before reaching for logs to answer a
question about this network. Use an archive node, or Blockscout at
`https://blockscout-paseo-next.polkadot.io`.

## What is deployed here is not a release

These proxies are upgraded in place from `dev/paseo-upgrades`, which is never merged to
`master`, so no release tag describes the code they run exactly. `DEPLOYMENTS.md` has the detail;
the short version is that `DotnsRegistrarController` carries a retained storage slot, so only
its branch build is deployable, and `verify --tag` still verifies every key against the
codehashes `DeclareRelease` read from the chain. A drifting key is a real finding.

## Governance is Root

No account owns these contracts: `owner()` is the zero address on every proxy, so every upgrade
is a Root call, and so is every governance function while no maintainer account is set. The
sudo key dispatches Root calls on this network.
`CONTRIBUTING.md` (Upgrade-PR workflow) describes how an upgrade step plans that call and how
`scripts/js/root-call.mjs` builds it.

Before deploying anything for this network, run `scripts/shell/verify-snapshots.sh`
against it. It is the only check that catches a snapshot describing an implementation that was
replaced in place and stopped running months ago.
