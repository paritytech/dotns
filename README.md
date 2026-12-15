> [!WARNING]
> This open source code is provided for research, experimentation, and developer education only. This code has not been audited, is actively experimental, and may contain bugs, vulnerabilities, or incomplete features. Use at your own risk and obtain legal advice as appropriate - DYOR.
>
> Parity doesn’t deploy the code but may update it based on community feedback.
>
> If you experience problems with any product or service that was built on or deployed from this code, you should contact the third party who deployed the code in its amended form, not Parity.


# dotNS

Smart contracts for registering .dot names on Polkadot.

dotNS is a naming system for Polkadot. An account can register a .dot name, receive an ERC721 token that represents ownership of that name, attach records to it (addresses, text, content hashes, chat keys), and create subnames beneath it. Three issuance paths share the same underlying registrar: a public commit-reveal path for anyone who wants a name; a gateway path, driven by the [dotNS gateway pallet](#dotnspopcontroller) in the Asset Hub runtime, that issues device names and personhood names on behalf of verified users; and a reserved path, through which governance grants one name to one account. Every piece of state the protocol surfaces is readable through public view functions on the chain itself, so a client needs only a node and a small set of well-known contract addresses to answer any question about the system.

## Diagrams

### System diagram

```mermaid
flowchart LR
    gateway["<b>dotNS gateway pallet</b><br/>Asset Hub runtime<br/>verifies devicehood and personhood"]
    gov["<b>Governance</b><br/>Root<br/>maintainer account<br/>bootstrap owner, until renounced"]
    users["<b>Accounts and apps</b><br/>wallets, dApps, CLI"]
    readers["<b>Readers</b><br/>wallets, indexers, web gateways"]

    subgraph dotns["dotNS contracts"]
        direction TB
        reg["<b>Registration</b><br/><code>DotnsRegistrarController</code><br/><code>DotnsPopController</code>"]
        rules["<b>Rules and pricing</b><br/><code>PopRules</code><br/><code>DotnsCostModelRegistry</code><br/><code>DotnsNameWhitelist</code>"]
        own["<b>Ownership</b><br/><code>DotnsRegistrar</code><br/><code>DotnsRegistry</code><br/><code>DotnsNameEscrow</code>"]
        rec["<b>Records</b><br/><code>DotnsResolver</code><br/><code>DotnsContentResolver</code><br/><code>DotnsReverseResolver</code><br/><code>DotnsPopResolver</code><br/><code>LabelStore</code><br/><code>UserStore</code>"]
    end

    gateway -- "issue and reserve device<br/>and personhood names" --> dotns
    gov -- "grants, revocations,<br/>settings, upgrades" --> dotns
    dotns <-- "register, request grants,<br/>transfer, subnames, records,<br/>release and redeem, upkeep" --> users
    dotns <-- "resolve names,<br/>read state" --> readers

    reg -- "check price<br/>and eligibility" --> rules
    reg -- "mint" --> own
    reg -- "write first records" --> rec

    classDef actor fill:#dbeafe,stroke:#2563eb,stroke-width:2px,color:#0f172a
    classDef runtime fill:#fef3c7,stroke:#d97706,stroke-width:2px,color:#0f172a
    classDef governance fill:#ede9fe,stroke:#7c3aed,stroke-width:2px,color:#0f172a
    classDef contract fill:#ffffff,stroke:#16a34a,stroke-width:2px,color:#0f172a
    classDef reader fill:#fce7f3,stroke:#db2777,stroke-width:2px,color:#0f172a
    class users actor
    class gateway runtime
    class gov governance
    class reg,rules,own,rec contract
    class readers reader
    style dotns fill:#dcfce7,stroke:#16a34a,stroke-width:2px,color:#0f172a
```

Every contract finds the others through `DotnsProtocolRegistry`, the protocol's address book. Readers can batch calls through Multicall3 and read PoP data through `DotnsPopLens`.

## Actors

| Actor | What they may do |
| --- | --- |
| **Anyone with an account** | Register an available name on the public paid path, within the bands in [Who can register a name](#who-can-register-a-name). Own it, transfer it, attach records, issue subnames beneath it. |
| **An account with devicehood or personhood** | Receive a device name or a personhood name issued through the dotNS gateway pallet, at no cost. See [DotnsPopController](#dotnspopcontroller). |
| **Root (governance)** | Administers the contracts: upgrades them, sets the protocol registry's keys and the registrar's controller set, replaces the cost model, and sets or removes the maintainer account. Gates every name that skips pricing or personhood: issues per-name grants, mints a reserved name directly, drives the gateway, and opens the short-name band. It can also revoke any name except a device container, whoever holds it and however it was issued, evict a personhood name's reservation queue, and spend the escrow's protocol fee balance. A revoked name goes back into circulation rather than to anyone in particular, though governance can then issue it again through the reserved path or the gateway like any other available name. See [Revoking a name](#revoking-a-name). |
| **The maintainer account** | Tunes bounded operational values alongside Root: the escrow cooldown and redeem window, the reservation duration, and the whitelist window, caps and grant period. It moves a value only in the direction that cannot disrupt what is under way: it can raise the reservation duration, the grant period and the grant batch cap but not lower them, never opens a request window and only lengthens one Root opened, and can only raise the claim and reason caps while a window is open or scheduled. Root must set it explicitly under the `maintainer` key of the protocol registry, and can remove it again; until it is set, no account can act as maintainer. |
| **The bootstrap owner** | Deploys a fresh deployment, wires the protocol registry and upgrades, alongside Root, until it gives up its powers or Root removes it. While it holds the role it is trusted infrastructure: `DotnsProtocolRegistry.set` and `DotnsRegistrar.addController` both reach the same outcome as allocating a name. `DotnsProtocolRegistry` holds it and every other contract reads it from there. It cannot be transferred. The owner or Root renounces it once, on the protocol registry, and after that Root is the only governance of every contract. The owner should renounce only after a Root call has passed the contracts' gate, since the renounce leaves Root as the only account able to govern. The renounce refuses to complete while any registered contract still reports an owner of its own. |
| **Anyone, as upkeep** | Permissionless maintenance: expire a stale reservation, settle another user's deferred label write, submit a granted registration on the beneficiary's behalf. None of these confer any claim on a name. |


## Deployment and operations

Deployment notes are in [DEPLOYMENTS.md](./DEPLOYMENTS.md). Network addresses are recorded in `deployments/<network>/<chain-id>.json` and published with each release.

### Cutting a release

A release publishes the contract ABIs and the deployed addresses as GitHub release assets, described in [RELEASE_ARTIFACTS.md](./RELEASE_ARTIFACTS.md). It does not deploy anything; deploying contracts to a network is a separate process, described in [DEPLOYMENTS.md](./DEPLOYMENTS.md).

A release starts from its tag. A member of the dotns team tags the commit to release and pushes the tag: `git tag v0.5.5 <commit> && git push origin v0.5.5`. Only the team can create `v*` tags, which the `release tags` ruleset enforces, so the workflow cannot create one itself. The tagged commit must be on `master`, which only takes pull requests that need an approving review; the workflow refuses any other tag before asking for approval. The push starts **Publish Release Package**, which waits for a reviewer's approval on the `releases` environment and then does the rest: it builds, tests, extracts the ABIs listed in [.github/abi-contracts.txt](./.github/abi-contracts.txt), generates the address and manifest files, creates the release as a draft with every asset attached, verifies the set against what the build produced, and only then publishes.

Pre-releases work the same way with a suffixed tag, `v0.5.5-rc1`, whose push starts **Publish Beta Package**. The tag is the release identity; the `version` field in `package.json` is unrelated and nothing reads it.

Do not create releases through the GitHub UI's release form, or with `gh release create`. Both publish immediately, and because this repository has immutable releases enabled, a published release can no longer accept assets: only its title and notes stay editable. A release made that way carries no ABIs at all. The workflow rejects an already-published version before building, so the mistake fails in seconds and no empty release ships.

If a run fails partway, re-run it from its page in the Actions tab; the draft is updated in place. A re-run builds the same commit, because a pushed `v*` tag stays where it is: the `release tags` ruleset blocks deleting or moving one for everyone outside the dotns team, and the team does not move a pushed release tag either. So a re-run only helps when the failure is outside the code (a flaky step, an expired approval); a failure that needs a code fix needs a new version. When you abandon a version that way, delete its draft from the Releases page so it does not linger unpublished. One case needs a manual step: the upload replaces an asset of the same name but never removes others, so if the contract list changed since the failed run, the draft still carries the assets it no longer expects and the verification step will keep refusing to publish. Delete the draft and re-run. If the version has already been published, use a different one, since its assets cannot be changed.

## Economics

Every name admitted to public sale costs the same refundable deposit: 10 DOT at launch. The amount is not fixed in the registration path. It comes from a cost model resolved through the protocol registry under the `costModel` key, and governance can replace that model without touching the registrar or its storage. The launch model, `DotnsFlatPricing`, returns one deposit for every length. A length-sensitive scarcity curve, `DotnsScarcityPricing`, ships alongside it as a candidate for a later version but is not the registered default.

### Base length and the digit rule

Pricing and eligibility read a name's base length: the length of its base name, which is the name with any device suffix removed. An ordinary name is its own base name, measured as written, digits included, so `andrew` is six characters and `andrew01` is eight. A device name issued by the gateway pallet carries a separator and two allocated digits (`andrew.01`); its base name is the stem before them, so it measures six. Base length decides which band a name falls in and who may register it; under the flat model it does not change the amount.

### What a name costs

What a name costs depends on the path that issues it. The public paid path sells names of nine characters or more, each for the flat deposit. Shorter names reach their holders through the gateway pallet or the reserved path, and cost nothing.

| Base length | How it is issued | Cost |
|---|---|---|
| 9 or more | public paid path | 10 DOT refundable deposit |
| 6 to 8 | gateway pallet | none: no deposit, no fee |
| 5 or fewer | reserved path | none: issued at zero base cost |

### Who can register a name

| Base length | Who receives it | Path |
|---|---|---|
| 9 or more | anyone, as NoStatus | public paid path |
| 6 to 8 | a verified person, or an account with devicehood for a device name | gateway pallet |
| 5 or fewer | the owner a grant names, or the owner Root mints to | reserved path |

Personhood and devicehood reach short names through the gateway pallet: it issues a device name such as `andrew.01` and can reserve a personhood name, such as `andrew`, to claim once the user proves personhood. The gateway issues names of any length and takes no deposit.

#### The short-name switch

Governance holds one switch that opens the six-to-eight band on the public paid path. Polkadot mainnet is meant to keep it off, and everything above describes that state: a paid registration below nine characters reverts.

The switch is designed for testnets, where turning it on makes short names easier to acquire. While it is on, a verified person can also buy a six-to-eight-character name directly on the public path, for the same 10 DOT refundable deposit. The band stays closed to everyone else, and the gateway and the reserved path work the same either way, since neither consults the switch.

Names of five characters or fewer are never sold on the public path, which rejects a reserved-tier label outright. Such a name enters circulation only through the reserved path, which mints an available label at zero base cost with no deposit and no personhood check. That path is gated on a grant: the label must be bound to the intended owner on `DotnsNameWhitelist`, or the dispatch must be substrate Root. There is no treasury: no value moves when a reserved name is issued.

### Worked examples

The path decides whether a name locks a refundable deposit or costs nothing. Where an amount applies, it is the flat launch deposit of 10 DOT.

| Name | Base length | Path | Amount | Held as |
|---|---|---|---|---|
| `gavinwood` | 9 | public, own key | 10 DOT | refundable deposit |
| `gavinwood` | 9 | public, someone else pays | 10 DOT | refundable deposit, owned by the name's owner |
| `andrewsays` | 10 | public, own key | 10 DOT | refundable deposit |
| `alicebob42` | 10 | public, own key | 10 DOT | refundable deposit |
| `andrew` | 6 | gateway path, a verified person | none | no deposit, no fee |
| `andrew.01` | 6 | gateway path, an account with devicehood | none | no deposit, no fee |
| `gavinwood`, moved to another wallet | 9 | transfer | none | free; the deposit moves with the name |

### Deposits

Registering a name under your own key locks a refundable deposit equal to the name's price. The deposit is bound to the name rather than to you, so it travels with the token on every transfer and unlocks only when the current holder releases the name back to escrow.

A name someone else pays for locks the same deposit, owned by the name's owner: a third party who pays for another wallet's registration gives that owner the deposit, which the owner collects on release. A gateway grant carries no deposit. Refunds draw solely on the per-asset reserve that deposits fund, and a holder's deposit is their money held in trust. The escrow also holds a protocol fee balance that earlier releases collected from transfer fees and cross-payer registration charges. Nothing credits it, and only governance can spend it, through `withdrawProtocolFees`.

### Transfers are free

Every transferable name moves for free, whatever its length and the holders' tiers, and a transfer that carries value reverts. The bands apply at registration only: once registered, a name can go to any wallet. The deposit, when present, rides with the name: the escrow position rebinds to the new holder rather than refunding, and only releasing the name back to escrow unlocks the locked deposit.

Names minted through the gateway pallet are soulbound: they stay bound to the person who earned them and cannot be transferred at all. Only a governance revocation ends the holding (see [Revoking a name](#revoking-a-name)). Any transfer of a gateway-issued name reverts. Everything else about the name works normally, so its owner still sets records, issues subnames, and manages the name.

A transfer clears nothing. The name arrives with its records, its subnames and its resolver pointer, exactly as the seller left them, and the deposit moves with it. A seller who wants to hand over a clean name clears it first (see [Clearing records and subnames](#clearing-records-and-subnames)); a buyer should check what a name carries rather than assume it starts clean.

### Versioned pricing

The cost model is chosen by governance and swapped, not upgraded. A model's values are fixed for its life: the flat model's deposit, or the scarcity candidate's base fee D and floor F. No setter edits them in place, so changing them means deploying a fresh model and registering it, which adds it under a new version and makes that version current. Governance can also point the current version back at an earlier registered model to roll a change back.

Earlier versions stay priceable. A commitment binds the version current when it is made, and the reveal reverts if it is presented at a different version, so a model change between commit and reveal cannot move the amount a registration committed to.

### Release lifecycle

Releasing a name starts two independent clocks, and the distinction between them is what makes a released name both recoverable and recyclable.

| Clock | Length | What it gates |
|---|---|---|
| `withdrawAvailableAt` | release + `cooldown` (15 minutes at launch, at most 1 hour) | When the holder may credit the deposit to themselves through `withdraw` |
| `redeemableUntil` | release + `redeemWindow` (1 day at launch, Root or the maintainer account may set 1 to 30 days) | When the holder's exclusive claim ends and `reclaim` opens to anyone |

Both are stamped at release time, so a governance change never moves the clocks on a name already released. Inside the redeem window the name belongs to its previous holder, and `DotnsRegistrar.available` reports false so no client advertises it as free. The holder has two mutually exclusive options:

- `redeem` returns the token and moves no value. The position keeps its recipient, asset and amount, so the deposit stays locked and the name is releasable again later on a fresh pair of clocks. This is the undo for an accidental release of the name, but not of its records: those were cleared at release and do not come back.
- `withdraw` credits the deposit and forfeits the right to redeem. A holder paid for the name cannot also take it back, otherwise they would hold a name no deposit backs.

Once `redeemableUntil` passes, `reclaim` is permissionless through the ordinary commit-reveal path, whether or not the previous holder ever withdrew. If the position still holds value, reclaim settles it: the amount is credited to the previous holder's pull-payment balance and stays claimable with no deadline. The value follows the departing holder; the name does not wait for them. Grant-backed reserved registrations seed zero-amount positions, so those names have nothing to withdraw and nothing to settle, but they move through release, redeem and reclaim like any other name.

Releasing a name gives up its records and subnames along with it. The moment the escrow takes custody it clears the name, so every address, content hash and text record reads as unset and every subname beneath it, at any depth, stops resolving. Whoever gets the name next, the same holder through `redeem` or a new owner through `reclaim`, starts clean.

Storage on Asset Hub carries a deposit, locked when a slot is first written and released to whoever signs the transaction that zeroes it. Release deletes the address and content hash outright, so their deposit returns to the holder releasing the name. Text records and subnames cannot be listed, so release only hides them and their deposit stays locked. A holder who wants it back deletes them before releasing (see [Clearing records and subnames](#clearing-records-and-subnames)); after release that path moves with the name.

Gateway-issued (soulbound) names never enter this lifecycle. Releasing a name transfers it into escrow custody, and a soulbound name reverts on any transfer, so it holds no position and has no release, redeem, or reclaim path. It stays with the person who earned it unless governance revokes it (see [Revoking a name](#revoking-a-name)).

### What governance controls

Governance in dotNS is two roles (see [Actors](#actors) for everything each can do):

- **Admin.** The chain's Root origin, dispatched by referendum on Polkadot and by the sudo pallet on a testnet. Where this document says governance without naming a role, it means this one. It replaces the cost model, by registering a new model on `DotnsCostModelRegistry`, which makes it the current version, and it opens or closes the short-name band on the public paid path.
- **Maintainer.** The account registered under the `maintainer` key of the protocol registry, empty until Root sets it. It tunes bounded operational values alongside the admin: the release cooldown, up to one hour; the redeem window, between 1 and 30 days; and the gateway's reservation duration, between one hour and 12 weeks, which the maintainer can only raise.

A cost model's values are fixed when it is deployed, and the contracts hold them coherent and nothing more: a flat deposit above zero; for the scarcity candidate, D and F above zero, F no greater than D, and D within a ceiling that keeps the multiplication below nine characters from overflowing. Beyond these checks there is no cap on how high or low the amounts go and no limit on how fast they move, so any rate limit or advance notice comes from the governance process.

None of these controls touches a name anyone already holds. Taking a name back is a separate Root call, described in [Revoking a name](#revoking-a-name).

### Revoking a name

Governance holds Root and can take back any name: a public name at any price, a reserved name, a subname at any depth, a device name or a personhood name. Revoking clears the name first and then frees it, so it behaves like a released name that nobody may redeem.

| Call | Takes back | What happens |
|---|---|---|
| `DotnsRegistrar.revoke(tokenId)` | A second-level name registered on the public or reserved path, including one in escrow custody after a release | The escrow position is settled and removed, the name's records and subnames are cleared, its registry record is deleted, and the token is burned. |
| `DotnsRegistry.revokeSubname(parentNode, labelhash)` | A subname other than a device name, whoever holds its parent | The subname is deleted as its parent's owner would delete it, with its records and every subname beneath it. |
| `DotnsPopController.revokeName(label)` | A device name or personhood name the gateway issued | The gateway's state about the name is cleared (its issued flag, chat key and device link), then the name goes as above: a personhood name is revoked on the registrar, a device name is deleted from its container. |

All three are Root-gated and revert with `NotRoot` for a signed caller. The registrar refuses a soulbound name and the registry refuses a device name, so a name the gateway issued always goes through the PoP controller, which is the only contract that knows what the gateway stored about it. A numeric device container is soulbound, since only the PoP controller can mint a two-character name, and it is never an issued name, so neither path can revoke it and the device names inside it are unaffected.

- **Deposit.** Any deposit the name's escrow position still holds is credited to the holder's pull-payment balance, claimable at once through `claimWithdrawal`. A deposit already withdrawn is not credited again. The credit is written under Root, which carries the storage-deposit caveat in [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#4-root-written-storage-refunds-deposits-nobody-paid).
- **No redeem.** Revocation is final. The position is removed, so a released name loses its redeem window, and the name is available again at once.
- **Starts clean.** Whoever gets the name next, the previous holder included, finds no records, no subnames and no gateway records, and a public registration of a former personhood name is transferable. A subname that was never linked is the exception: nothing above it can reach it, so it keeps resolving. Link the name's subnames first (`linkSubname`) when that matters.
- **Usual rules still apply.** The name is registrable again under the same rules as any available name, by whoever registers it first. Anyone holding a matured commitment for it can take it straight away, so when governance means to hand the name to someone, it does that in the same batch as the revoke. A PoP reservation on its base name, such as `alice` for `alice42`, still blocks the public path for everyone but the user at the front of that queue. Revoking a name never touches reservations, including the holder's own: batch `evictReservation(holder)` to end one user's reservation, or `evictReservations` to free the base name entirely.
- **Left in place.** The holder's `LabelStore` row stays, as after a transfer, and so does their reverse record: `nameOf` reads empty while they don't hold the name, and shows it again if they get it back. A whitelist grant that Root's own mint left `Claimed` (see `registerReserved`) becomes usable once the name is revoked, so batch `DotnsNameWhitelist.revokeName` with the revoke in that case. A gateway pending claim for the label stays in the holder's queue too, and settling it later removes it without writing anything unless the name is theirs again by then.
- **Gateway pallet records (limitation).** The gateway pallet keeps its own record of each account's names (`AccountNames`) and of each person's alias, and it has no call that clears them. A revocation cannot touch them, so the pallet still rejects that account and that person when they ask for a personhood name again (`AccountAlreadyRegistered`, `AliasAlreadyRegistered`). A revoked personhood holder therefore cannot get a new personhood name through the gateway until the pallet gains a Root call that clears those records. See [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#5-a-revoked-personhood-holder-stays-registered-in-the-gateway-pallet).

`DotnsPopController.evictReservations(label)` clears a personhood name's whole reservation queue in one call, however full, and releases the PopRules slot the queue held, so the name is reservable and registrable at once. It is the remedy for a queue filled with candidates an attester controls: clearing the attester's allowance in the gateway pallet stops new reservations, and eviction removes the ones already queued. It emits `ReservationsEvicted`, which ends every reservation in that queue. An empty queue is left as it is.

`DotnsPopController.evictReservation(user)` ends just one user's reservation, wherever it sits in its queue, so governance can remove the entries it wants gone without evicting the users waiting behind them. When that user is at the front, the reservation and its PopRules slot move to the next user in line. It emits `ReservationRelinquished`. A user with no active reservation is left as they are.

### Refund ledgers

The escrow keeps two separate pull-payment ledgers. One has no cooldown and serves as the fallback when a registration overpayment cannot be pushed back to the sender inline; that overpayment is credited to the name's owner, like the deposit. The other gives every entry its own cooldown clock and holds the transfer-fee overpayments earlier releases credited; nothing adds to it. A deposit unlocked by releasing a funded name lands on the no-cooldown ledger; its delay comes instead from the position's own `withdrawAvailableAt` stamp, so once `withdraw` lands the credit is immediately pullable. `claimWithdrawal` pays the no-cooldown balance to its owner, and `claimWithdrawalTo` pays it to an address the owner names, which is how a contract that rejects incoming value collects its overpayment. Clients enumerate pending refunds through the escrow's public views, which page under a fixed cap so discovery stays bounded.

Clients that need the exact moment a released name becomes registrable should read `redeemableUntil` from `getReleasePosition` rather than polling `available`.

## Contracts

Two controllers sit on top of a single registrar and a single protocol registry. The registrar holds the ERC721 token per name; the registry holds the forward node => (owner, resolver) mapping and subname hierarchy; the resolvers hold per-name records; the protocol registry is the indirection layer through which every contract resolves its siblings at runtime, an address book read on each call rather than a set of sibling addresses fixed in every caller. Controllers are the entry points: they mint names and drive the side effects. Neither controller imports the other. The layers underneath arbitrate collision handling: ERC721 uniqueness on the registrar, and a single reservation table on PopRules that both flows read through.

### Identifiers

Past the entry points, contracts identify a name by hashes of its text. Four identifiers recur, and the second and third are easy to confuse.

- **Label**: the text of a name without the TLD, as submitted: `victoria`, or `michael.01` for a device name.
- **Labelhash**: `keccak256(label)`, a hash of the text alone with no position in the name tree. The controllers' events, the reservation queue and `isPopIssued` identify names by label or labelhash.
- **Node**: the namehash, `keccak256(parentNode ++ labelhash)`, applied one segment at a time from the TLD's node (`tldNode` on the protocol registry) down. It fixes where a name sits in the tree and keys the registry and every resolver record. The node of `victoria` is `namehash(tldNode, keccak256("victoria"))`.
- **TokenId**: `uint256(node)`, for a second-level name tokenised on the registrar. A subname, device names included, has no token and lives in the registry alone.

A device name is where the labelhash and the node diverge. `michael.01` is registered as the subname `michael` beneath the numeric container `01`, so its node is `namehash(namehash(tldNode, keccak256("01")), keccak256("michael"))`. Its labelhash, as the PoP controller and the PoP resolver use it, is `keccak256("michael.01")` over the whole text. That value is no step of the device name's node, and neither can be computed from the other without the label.

Hashing is one-way: the text of a name cannot be recovered from its node or its labelhash, which is why `LabelStore` keeps it (see [StoreFactory, LabelStore, and UserStore](#storefactory-labelstore-and-userstore)). Base name and base length are defined under [Base length and the digit rule](#base-length-and-the-digit-rule); a device name's stem is the letters before its `.NN` suffix.

### DotnsRegistrarController

Commit-reveal controller for the public registration path. A caller first submits a commitment hash, waits out the minimum commitment age, then reveals the registration parameters alongside the payment. The controller validates the commitment, routes price and eligibility through PopRules, and orchestrates every side effect of a successful registration: the mint on the registrar, the forward wire-up on the registry, the reverse record on the reverse resolver, the immutable Store write, and any refund owed on overpayment. Acceptable input is a single DNS label of at least `MIN_LABEL_LENGTH` (3) characters; shorter labels revert with `LabelTooShort`. A label of three to five characters passes this check and is then held to the reserved path by its classification. On the cross-payer path, a governance-reserved label reverts with `GovernanceReserved` and a label whose base name another user holds with `NameReserved`; the direct path rejects both through PopRules' price check with a `PopError`. On the cross-payer path the owner's recorded PoP tier must meet the label's required tier, so verified-payer-for-unverified-owner sponsorship is rejected with `OwnerStatusInsufficient` and the direct-path personhood guarantee carries over to sponsored registrations.

### DotnsPopController

Dedicated controller for the gateway path. Its caller is the dotNS gateway pallet (`DotnsGateway`), a pallet in the Asset Hub runtime maintained in the [individuality-community](https://github.com/paritytech/individuality-community/tree/main/pallets/dotns-gateway) repository. The pallet verifies a user's devicehood (an attester reservation) or personhood (a ring-membership proof), then calls this controller directly. The controller lives behind its own UUPS proxy with its own storage and is registered on the registrar via addController alongside the commit-reveal controller. Its gated entry points are callable only under a substrate Root origin, which the controller verifies itself by reading `callerIsRoot` from the revive System precompile. The check passes only for a Root dispatch made to the controller itself, so a contract reached later in the same Root transaction cannot pass it.

Today the gateway path does not write a standalone user-status mapping. It materialises that path through gateway-issued labels, PoP resolver records, and reservation queue state; user tier checks for public pricing still come from the personhood precompile/context read.

The first, issueDeviceName, issues a device name to a user. The gateway-facing input is a stem.suffix shape: a stem of lowercase ASCII letters, exactly one dot, then exactly two digits (for example michael.03). The stem is stricter than a DNS label, because it is the name a person chose and the gateway pallet restricts that to letters: no digits, no hyphens, no uppercase. The same rule applies to a personhood name, which is the other name a person chooses, so `alice-bob` and `michae3l` are ordinary public names but cannot be issued as identities. How short a stem may be is not part of the shape; that is the governance-reserved band, applied by classification. The label is stored, minted and shown in that form, which is the form the gateway pallet sends, so nothing is normalised at this boundary. Inputs with more than one dot, no dot, a non-digit suffix, or a suffix length other than two digits are rejected. The name is registered as the stem beneath its numeric container (`michael` under `03`), so it resolves like any other subname. The stem is not limited to the 6 to 8 of the Devicehood tier: a longer one is accepted, and a device name whose stem is nine letters or more classifies as NoStatus for public pricing, so devicehood is an issuance property here rather than an economic tier. A stem of five letters or fewer classifies as Reserved and is rejected on this path, which is the same governance gate that applies to short flat names. The call also persists the user's chat key on the PoP resolver. issueDeviceNameWithReservation does the same and also enqueues a reservation for a personhood name the user intends to claim later; reservePersonhoodName enqueues only the reservation.

The second, issuePersonhoodName, issues a personhood name. The label is lowercase ASCII letters only, the same rule the device-name stem follows, so a hyphen or an interior digit is rejected even though both are valid in a public name. Whether the call is a claim against a prior reservation or a fresh standalone issuance is derived from on-chain reservation state; the caller does not choose. The link argument selects the chat-key source: inherit from a prior device name, or accept a fresh one in the payload. When inheriting, the call also writes the device link (personhood => device) and personhood link (device => personhood) records on the PoP resolver in the same transaction so downstream consumers can resolve either direction without scanning events.

Each personhood name has a reservation queue of up to `MAX_RESERVATION_QUEUE` users. Only the user at the front can claim the name. A name that holds a live whitelist grant cannot be reserved (`PersonhoodNameUnavailable`). A user who reserves a name again while their reservation for it is active keeps their place and their expiry. A reservation lasts `reservationDuration` (30 days by default); once it expires, the user behind takes the front only after a call clears the expired reservation from the front (see [Clearing expired reservations](#clearing-expired-reservations)).

PopRules records the user at the front of the queue as the holder of the personhood name. The controller updates the record whenever the front changes: when the first user joins, when the front user leaves with `relinquishReservation`, when clearing reaches a user with an active reservation, and when a claim ends the queue or clearing empties it. Clearing that stops before an active reservation leaves the record as it is.

A user who leaves a queue through the gateway, by reserving or claiming another name, only empties their entry in it. The next call on that name clears the entry like an expired one. The public commit-reveal flow checks PopRules when pricing a name, so nobody can buy a queued name there, the user at the front included: a queued name is taken only through a gateway claim.

`issuePersonhoodName` lets only the user at the front claim a queued name, while their reservation is still running, and rejects anyone else with `NotHolder`. It also rejects device names and governance-reserved labels with `InvalidPersonhoodLabel`, and a name that holds a live whitelist grant with `PersonhoodNameUnavailable`, for every user: the grantee registers that name through `registerReserved`. Another controller authorised on the registrar could write its own PopRules reservation for a name with no queue here; none does today, and `issuePersonhoodName` would reject other users with `NotHolder` in that case too.

Every way of leaving a queue emits an event: `ReservationClaimed`, `ReservationRelinquished`, `ReservationExpired` or `ReservationsEvicted`, when governance evicts the queue or the name was registered while it was queued. Together with `ReservationQueued`, these let an indexer rebuild every queue. A claim or an eviction ends the reservation of everyone in the queue, so `ReservationClaimed` and `ReservationsEvicted` cover every user in it.

#### Clearing expired reservations

An expired reservation keeps its place at the front of the queue until a call clears it. Until then, the next user cannot claim the name, and the name stays blocked on the public flow.

Two calls clear a queue:

- **A gateway call** clears up to `MAX_QUEUE_STEPS_PER_CALL` (4) expired reservations from the front before doing its own work, counting entries left empty by users who dropped out, because the gateway pallet calls the controller under a fixed weight limit. A reservation keeps that progress, so a longer run clears over several reservations. A claim keeps it only if it succeeds: with the front still expired after 4, it reverts with `NotHolder` and the revert discards the clearing.
- **`expireReservation(label)`** clears the whole queue in one call. Anyone can call it; the gateway pallet never does.

When clearing reaches a user whose name was registered while it was queued, through a grant or on the public flow after the PopRules reservation lapsed, the queue ends with `ReservationsEvicted` and its PopRules slot is released, so no user is left waiting for a name they can no longer claim.

Apps should therefore call `expireReservation(label)` before a gateway reservation or claim whenever the name's queue is not empty (`reservationMeta(labelhash)` reports its entries), and before a public purchase when PopRules reports the name reserved but `isReservedForClaim` returns false. The call changes nothing when no reservation has expired.

A queue holds at most `MAX_RESERVATION_QUEUE` entries. A user who leaves from the back frees their slot at once, so one account cannot fill a queue by joining and leaving it. A user who leaves from the middle leaves a slot that still counts until clearing reaches it, so a queue can turn new reservations away until its front user claims or leaves, or their reservation expires and a call clears the queue.

#### Gateway call budget

Other measures keep gateway calls within the same weight limit:

- **Expiry and claims write nothing per entry.** Clearing only moves the queue's front past expired entries, and a claim ends the whole queue at once. Users left behind read as having no reservation (`userReservation` and `reservationEntry` return empty) until they reserve again. A claim emits only `ReservationClaimed`, which ends the reservation of every user in that name's queue; indexers apply it to the open `ReservationQueued` events for the name. Expiry still emits `ReservationExpired` for each entry it clears.
- **Containers can be prepared.** The first device name in a numeric container also mints the container. `prepareDeviceContainer` (permissionless) mints it ahead of time, so the gateway call does not pay for it.
- **One queue per call.** A gateway call that moves a user to another name only empties their entry in the old queue, so it never clears two queues or updates PopRules for both.
- **One whitelist read.** Issuing or reserving a personhood name checks the name whitelist for a live grant once, by node, so the whitelist makes no lookup of its own.
- **One call per reservation move.** When the front of a queue changes hands, the controller moves the PopRules reservation with `reassignBaseNameForPop`, which emits the same events as a release followed by a reservation.

#### Deferred LabelStore deployment

Pop-gateway issuances mint the name and persist its label, but LabelStore deployment is deferred for users who have not yet interacted with the protocol from their own address. Root could deploy the store from the controller's frame, but every storage slot a Root dispatch writes records a deposit that pallet-revive never charges (see [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#4-root-written-storage-refunds-deposits-nobody-paid)), and a new store is a whole contract of such slots. The controller stamps a pending-claim entry instead, and settlement writes the label into the owner's store, deploying the store on the first write. Settlement is permissionless via settlePendingClaims: the owner settles their own store, or anyone settles a given owner's entries at any time and pays the cost. Settlement always writes the label and never drops the entry, so a pending name is never stranded. Once pallet-revive charges the deposit for Root writes, the controller can deploy the store at issuance, the deferred path collapses to a no-op and the issuance flow becomes one transaction end-to-end.

Deferred settlement does not affect transfers, because gateway-issued names are soulbound and cannot be transferred at all.

### DotnsRegistrar

ERC721-backed registrar that tokenises second-level names: a name's tokenId is `uint256(node)` (see [Identifiers](#identifiers)). Minting is restricted to every address in the controllers mapping; the mapping is set through addController and removeController, which Root or the bootstrap owner can call. Every other contract in the system that needs to check "is this address authorised to drive name state?" consults this mapping rather than keeping a parallel list, which is what lets multiple controllers coexist on the same registrar without per-contract configuration changes.

The registrar owns transferability. A name is marked soulbound at mint when the caller is the address registered under POP_CONTROLLER, so only the gateway path can issue a soulbound name and no other controller can lock a public one. The registrar reads the key at every mint, so whatever it names can mint soulbound names: it must only ever point at the PoP controller. Repointing it affects future mints only, since names already marked stay soulbound. The marker is set once and cleared only when governance revokes the name, and isSoulbound reports it. The transfer hook rejects every transfer of a soulbound name, including a move to the holder's own address and a release into escrow, so a gateway-issued name can never be moved out of its holder's wallet. Only a governance revocation ends the holding, by burning the name. Only the mint is exempt, because the marker is set just after it.

### DotnsRegistry

Forward registry mapping node to (owner, resolver) and supporting subnode creation. When a second-level name is minted on the registrar, the matching controller wires the node to the new owner through this registry. Privileged node wiring defers to the same controllers mapping on the registrar, so both controllers can write without the registry tracking controllers of its own.

Subnames are created by the parent name's owner. A subname carries its own (owner, resolver) and can in turn carry subnames, so the registry is the place the name hierarchy actually lives. Nesting is bounded twice. A new subname sits at most `MAX_SUBNAME_DEPTH` (8) levels below its second-level name, because every read of a subname checks each level above it (see [Clearing records and subnames](#clearing-records-and-subnames)). And the dotted parent path a caller submits is capped at 255 octets. That is a protocol limit rather than the RFC 1035 figure it resembles, since the RFC bound counts a wire-format name including its length bytes and its TLD. Each level of a subname is stored as its full dotted name in the owner's LabelStore, and that row cannot be deleted, so an uncapped path would let a parent owner write an arbitrarily long permanent row into an address they chose.

#### Clearing records and subnames

Neither a name's text records nor its subnames can be listed on chain, so clearing never visits them. The registry keeps versions per node instead, and bumping one is a single write whatever the name holds:

- `clearRecords(node)` bumps the node's record version. Resolvers stamp every record with the version it was written under and read anything stamped with an older one as unset. It also points the node back at the default resolver.
- `clearSubnames(node)` bumps the node's subname version. A subname resolves only while the version it was created under is still its parent's, all the way up, so every subname beneath the node stops resolving: its owner reads as zero, it has no authority, and its records read as unset.
- `clear(node)` does both. The escrow calls it on release.
- `deleteSubname(parent, labelhash)` removes one subname and everything beneath it. Subnames are parent-sovereign, so this is the parent's call, not the subname holder's.

All four take the same authority as any other write to the node, or for `deleteSubname` to its parent. A cleared or deleted subname can be created again and starts empty, even for the same holder. A clear leaves the bytes written before in storage, where nothing reads them, and their storage deposit stays locked.

Deleting is how an owner gets that deposit back, and only what the owner knows about can be deleted:

- Writing an empty value deletes a record: `setAddress(node, address(0))`, `setContenthash(node, "")`, `setText(node, key, "")`. The value and its version stamp are both zeroed, and so is the block a contenthash was written in. This also frees a text key a clear has already hidden.
- `deleteSubname` zeroes the subname's record and its parent link. One version slot stays, so the subname, created again, cannot pick up its old records or children. Subnames beneath it are cleared but keep their storage, so to free everything, delete from the deepest subname up. Consumers that index records or subnames learn of a clear from the registry's `RecordsCleared` and `SubnamesCleared` events, one per clear, since descendants emit nothing of their own.

A record stamped zero matches the version every node starts at, so it stays readable until its node is first cleared. A subname with no recorded parent needs linking (`linkSubname`, permissionless) before a clear above it reaches it, and so does every level between it and that clear.

The registry exposes isAuthorised(node, account) as the canonical check for whether an address may manage a node: the stored owner for a subname, or the ERC-721 holder, a single-token approvee, or an operator-for-all on the registrar for a tokenised name. Sibling contracts consult this view so a single registrar-level approval delegates management across the protocol rather than each contract maintaining its own approval list.

### PopRules

PoP-aware name classification and pricing. Classification reads the label's **base length** and whether the label carries the gateway's separator, then maps to one of four tiers: NoStatus (base length 9 or more, open to anyone at the cost-model price), Personhood (base length 6-8, requires proof of personhood), Devicehood (a separated `stem.NN` device name whose stem is 6-8 characters, issued by the gateway to accounts with devicehood), and Reserved (base length 5 or fewer, governed by the protocol).

A device name is a stem of lowercase letters, one separator, then exactly two digits (`joseph.42`), the shape the gateway pallet issues; the stem's length is bounded by the bands below rather than by the shape. Base length is the label measured as written, except for a device name, whose separator and two allocated digits are removed first. The gateway allocates those digits to distinguish people who chose the same stem, so removing them recovers what the candidate picked; no such allocation stands behind the digits in an ordinary name, so `web3` is a four-character word rather than `web` with a counter. Digits carry no protocol meaning outside the separated form: any count is accepted on an ordinary label, and none makes it Devicehood. A label's base name is the label with any device suffix removed: a device name's stem, or any other label as written. PopRules keys reservations by it. The classification determines the price and the eligibility gate the commit-reveal controller enforces.

#### Classification examples and failure modes

An ordinary label is measured as written; only a separated `stem.NN` label is shortened. The price column gives what the eligible path charges; a rejected name has no price.

| Label | Base length | Classification | Eligible path | Price | Notes |
| --- | ---: | --- | --- | ---: | --- |
| alice | 5 | Reserved | Grant or Root only | Not sold; issued at 0 | Five characters or fewer is governance-reserved. |
| andrew.01 | 6 | Devicehood | Gateway path only | Gateway grant is free | The separated form. Its stem is six characters, and the separator with its two digits is the suffix. |
| alicebob.42 | 8 | Devicehood | Gateway path only | Gateway grant is free | Eight-character stem; the whole label is eleven characters. |
| andrewsays.01 | 10 | NoStatus | Gateway path only | Gateway grant is free | A device name with a long stem classifies NoStatus, so devicehood is an issuance property here rather than an economic tier. |
| andrew | 6 | Personhood | Gateway path, for a verified person | Gateway grant is free | Canonical personhood-name shape. With the short-name switch on, a verified person can also buy it for 10 DOT. |
| andrew01 | 8 | Personhood | Gateway path, for a verified person | Gateway grant is free | Measured whole. The digits are part of the name and do not make it a device name. |
| andrew1 | 7 | Personhood | Gateway path, for a verified person | Gateway grant is free | Any digit count is accepted on an ordinary label. |
| web3 | 4 | Reserved | Grant or Root only | Not sold; issued at 0 | A four-character word, not `web` with a counter. |
| andrewsays | 10 | NoStatus | Anyone | 10 DOT | The amount is the flat refundable deposit. |
| andrewsays01 | 12 | NoStatus | Anyone | 10 DOT | Measured whole and still NoStatus, at the same flat deposit. |
| Andrew01 | n/a | Rejected by canonical label validator | None | n/a | Labels must be lowercase ASCII DNS labels. |
| andrew.4 | n/a | Rejected | None | n/a | A separator is legal only on a device name, which carries exactly two digits. |
| andrew.123 | n/a | Rejected | None | n/a | Three digits is not the device-name suffix. |
| alice.42 | 5 | Reserved | Gateway path only | Not sold; not issued | A well-formed device name whose five-letter stem is governance-reserved, so the gateway path does not issue it. |
| andr3w.01 | n/a | Rejected | None | n/a | The stem is letters only, so a digit in it is not a device name. |
| andrew-x.01 | n/a | Rejected | None | n/a | Hyphens are valid in a DNS label but not in a device-name stem. |

A separated label reaches the chain only through the gateway path: the public path requires a single DNS label, which admits no separator. That is what reserves the dotted space to the gateway path, and it is why a reader cannot take the separator alone as proof of personhood for an arbitrary string. The controller publishes `isPopIssued(label)` for that.

Tier assignment is read on every pricing call, not stored: PopRules queries the alias-accounts personhood precompile at DotnsConstants.PERSONHOOD with the dotns context (bytes32("dotns")), and translates the returned status byte into a PopStatus (0=NoStatus, 1=Devicehood, 2=Personhood; the precompile itself names them None, Lite and Full). Unknown tier bytes collapse to NoStatus, so a future precompile addition fails closed rather than silently being treated as a higher tier. There is no self-attestation: an account's status is whatever the alias-accounts pallet on Asset Hub reports through the precompile.

Classification is not the same thing as effective holder context. A long label such as andrewsays is always a NoStatus-tier label by shape, but it may be held by a Personhood, Devicehood, or NoStatus account. Consumers that need to know what rules apply to that live name should combine three reads: classify the label, query the registrar owner, then query the owner's dotns-context PoP status through the precompile (`PopRules.popStatusOf`). The escrow position is the economic qualifier: if the token has an active release position with a non-zero amount, it came through the paid public path, whoever paid; if no such deposit exists, the name was issued for free, so a verified holder can own the same long label without it being deposit-backed. In other words, andrewsays does not become a Personhood-tier label when a Personhood account owns it, but the owner can still hold personhood for reverse resolution and UI display. Any transferable name moves for free whatever its holder's tier.

Name grants are the exception path for users or organisations that need to register without satisfying the live PoP tier check. dotNS still does not accept self-attestation: the contracts only consume PoP status from the personhood precompile, and a user cannot set or prove their own status inside dotNS. Instead, `DotnsNameWhitelist` binds a specific label to a specific beneficiary, and registerReserved mints it at zero base cost, bypassing the PoP pricing gate while still using the normal commit-reveal and availability checks. Only governance issues a grant: every decision about who holds a name on the whitelist requires a substrate Root dispatch, so no key can grant a name, the bootstrap owner or the maintainer account included. A Root dispatch can also mint a reserved name directly, without a grant. That covers the whitelist path. The registrar's controller set and the protocol registry's keys are managed by Root or the bootstrap owner, so a bootstrap owner keeps other routes to the same outcome until it is renounced.

A grant is deliberately narrow. It names one label rather than permitting any available name, it names the address the name must mint to, and it is spent by that mint, so it cannot seed a second registration. While it is live, it binds the label on every path: the paid `register` path and the gateway refuse the label for everyone, the grantee included, so `registerReserved` is the only way to register it. A grant expires a governance-set period after it is made, 30 days by default. The label is then open to every path again, and governance can grant it afresh without revoking the old grant. The gate reads the intended owner rather than the caller, so a relayer may submit the registration on the beneficiary's behalf; the name still lands on the beneficiary. The reserved path writes no reverse record, because the submitter is not necessarily the beneficiary and setReverseName overwrites unconditionally; the owner claims their own primary afterwards through claimReverseRecord.

A granted name moves through the same release lifecycle as any other name. The grant is free, so the mint seeds a zero-amount escrow position rather than a refundable deposit, but the position is what `release` checks, so the holder can release the name and, once the redeem window passes, it becomes reclaimable and available again. A long label that comes back this way can be re-registered by anyone through the ordinary paid path. A reserved-tier label cannot, because `register` refuses it, so it waits for a fresh grant or a direct Root dispatch; either way `registerReserved` reclaims it out of escrow rather than minting, since the token still exists.

A grant is a governance action. `grantName` is Root-only, so on a production network it is proposed and decided on-chain as a referendum, and on a test network it is a sudo-dispatched call. See [Name grants](./DEPLOYMENTS.md#name-grants-whitelisting) for the dispatch. 

A grant does not register a name or bypass ownership rules; it only permits the named address to register that one label without a PoP status, and keeps everyone else off it until the grant is spent or expires.

PopRules also holds the cross-flow reservation table, keyed by base name. The PoP controller writes it on every reservation-queue head transition: it takes a base name directly and rejects the update when the slot is held by a different user, so the caller's local queue bookkeeping never silently diverges from the PopRules state. The commit-reveal controller writes no reservation: it reads the slot when it prices a name, and clears a reclaimed name's stale slot. `reserveBaseName` is the write path for any other authorised controller, bounded to base lengths 6 to 8.

Two read paths, priceWithCheck and priceWithoutCheck, are what the public flow consults. Both look the reservation up by base name, and only a separated label is shortened to reach one. So a live entry on `andrew` blocks `andrew` and `andrew.01`, while `andrew01` is a different name and is unaffected. PopRules holds a slot for at most 12 weeks, a fixed limit. The PoP controller's queue applies its own `reservationDuration`, 30 days at launch, which is what ends a gateway reservation first.

### DotnsReverseResolver

Reverse records mapping an address to its primary name, with two write paths. The first, setReverseName, is the controller-only seeder: on the paid registration path, when the registrant asks for a default primary, registers under their own key, and has no existing primary, the commit-reveal controller calls this entry point. All three conditions matter, because this entry point overwrites unconditionally. The grant-gated reserved path never calls it: the submitter there is not necessarily the beneficiary, so writing would let a third party relabel another address. Writes through this path are restricted to the addresses registered under CONTROLLER and REGISTRAR on the protocol registry. The second, claimReverseRecord, is the self-service path open to any current name owner: the caller hands in a label and the resolver checks that registrar.ownerOf(namehash(label)) equals the caller before overwriting their reverse entry. Past ownership is never sufficient; the registrar is the single source of truth for the gate.

Reads are open but fail-closed: nameOf(address) re-validates current ownership against the registrar before returning the stored name, so an address that has transferred their primary away resolves to the empty string until they claim a new name they currently hold. The protocol still best-effort clears reverse entries on transfer (cheaper reads, no behavioural change), but the security guarantee is the fail-closed read, not the eager clear.

### DotnsContentResolver

Stores contenthash and text records per node. This is where external content links (for example IPFS hashes) and arbitrary key-value text records (for example social handles, verification metadata) live. Every text write emits two events. `TextUpdated` logs the key only as its hash, which lets a consumer filter by key but not read it. `TextChanged`, emitted alongside it in the shape of the ENS public resolver's event, also carries the key in its data, so an indexer can list the keys a node has set. `contenthashUpdatedAtBlock(node)` returns the block in which the current contenthash was written, so a client can tell how recently a name's content changed without scanning logs; it reads zero once the hash is deleted or cleared. Writes accept the node owner, any address the registry recognises as authorised for the node through isAuthorised (the ERC-721 holder, a single-token approvee, or an operator-for-all on the registrar), or an operator approved directly on this resolver; reads are open. The registry-recognised path lets a registrar-level name admin manage records without a separate grant, while the resolver-local operator is a narrower record-only delegation that confers no power over ownership or transfer. Authority is evaluated against the current owner on every write, so transferring a name reassigns write access to it automatically. That covers the node transferred and not the nodes beneath it: a subname carries its own owner in the registry, and transferring the parent does not change it. A seller therefore keeps write access to every subname they minted until the buyer takes them back: one at a time with `deleteSubname`, or all at once with `clearSubnames`; reassigning one with `setSubnodeOwner` keeps its records and the subnames beneath it (see [Clearing records and subnames](#clearing-records-and-subnames)). The set is derivable from the registry's `NewOwner` events.

Choosing a delegation mechanism:

| Goal | Use | Why |
| --- | --- | --- |
| Delegate full control of one name, including the right to transfer it, automatically revoked on sale | registrar `approve(operator, tokenId)` | Single-token approval. ERC-721 clears it on every transfer, so it cannot follow the name to a buyer. |
| Delegate full control of all your names, current and future, including transferring them | registrar `setApprovalForAll(operator, true)` | The name-admin role. Persists until revoked and spans every name you hold. It grants transfer power, so grant it only to fully trusted managers; this is the approval marketplaces and escrows require. |
| Delegate record edits only, with no power over ownership or transfer | content resolver `setApprovalForAll(operator, true)` | The narrowest grant. Resolver-local and record-scoped: the operator can set text and contenthash but cannot transfer the name or change its owner. |

Revoke any grant with the inverse call (`approve(address(0), tokenId)` or `setApprovalForAll(operator, false)`). Because every write re-reads the current owner, a transfer drops all delegates the prior owner had set.

### DotnsResolver

Stores forward-resolution address records per node. This is the conventional "name to address" lookup: a client has a .dot name and wants to know the Ethereum address behind it. Only the node's owner can write, and reads are open. An operator approved on the registrar or on the content resolver cannot set an address record.

### DotnsPopResolver

Per-node resolver for records produced by the gateway path. Three record kinds. The chat key is ECDH public-key bytes keyed by node; it is written by the PoP controller when it issues a device name and during any personhood issuance, either inherited from a prior device name or supplied fresh in the payload, and is what gives verified users an on-chain discovery channel for end-to-end encrypted messaging. The two link directions take and return different identifiers. `deviceLabelhashOf(personhoodNode)` answers "which device name is this personhood name linked to?": it takes a personhood-name node and returns a device-name labelhash. `personhoodNodeOf(deviceLabelhash)` is the reverse direction, "which personhood name is this device name linked to?": it takes a device-name labelhash, the hash of the full `stem.NN` text (see [Identifiers](#identifiers)), and returns a personhood-name node. The forward and reverse links are written by the same call, so they stay in lockstep; downstream consumers that look up by device name resolve the personhood name without scanning events.

Writer authorisation is dynamic: the PoP controller address is fetched from the protocol registry on every write. Rotating the PoP controller is a single set call on the protocol registry with no resolver upgrade required.

### DotnsProtocolRegistry

On-chain lookup table mapping well-known bytes32 keys (declared in DotnsConstants) to contract addresses. Every dotNS contract resolves its siblings through this registry at runtime.

Without it, each contract would store direct addresses to every contract it calls. An upgrade that changes one address would require a separate owner transaction for every contract that references it. The protocol registry reduces this to one: update the key in the registry, and every caller picks up the new address on its next call. The indirection also means a governance-driven rotation of, say, the PoP controller does not break any consumer that has already been deployed.

The registered keys are PROTOCOL_REGISTRY, REGISTRAR, CONTROLLER, REGISTRY, REVERSE_RESOLVER, RESOLVER, CONTENT_RESOLVER, POP_RULES, COST_MODEL, STORE_FACTORY, POP_CONTROLLER, POP_RESOLVER, POP_LENS, NAME_ESCROW and NAME_WHITELIST, plus MAINTAINER, which names the maintainer account once Root sets it. Multicall3 is not among them: it is a generic call forwarder rather than a protocol component, and registry membership is a trust signal protocol contracts read. Its address comes from the deployment manifest.

`keys()` lists every key that holds an address, so a client that holds only the registry's address can read the whole set: each key is its ASCII label padded to 32 bytes (`bytes32("registrar")`), and `get(key)` resolves it.

### Multicall3

Generic arbitrary-target batching helper using the standard Multicall3 interface. It is protocol infrastructure rather than a dotNS-specific authorisation surface: anyone can call it, and each target contract still enforces its own permissions.

For read batching, Multicall3 lets clients collect several results from the same block through one call. For write batching, callers must remember that target contracts observe Multicall3 as the caller, not the original externally owned account. That means public owner-gated dotNS writes should not be routed through Multicall3 unless the target flow explicitly supports that caller model.

### StoreFactory, LabelStore, and UserStore

Stores are the per-user storage layer. They exist because two query paths the rest of the system needs are not answerable from anywhere else: "what names has this address ever held?" cannot be served by resolvers (keyed per-node) or the registry (live ownership only, no history), and "what user-controlled records does this address publish?" has nowhere on a resolver to live since the data is not bound to any one name. Each address gets at most one of each store, forever, and the factory is the single source of truth for which store belongs to which user.

LabelStore is the protocol-managed half. The registrar and the controller set write a label entry once and the slot is permanently locked. The invariant is labels only: every per-name record category (reverse, content, forward address, chat key, device link) goes to a dedicated resolver, and the Store stays the durable per-owner registration ledger. Because entries are append-only, transferring a name writes a fresh entry on the recipient and leaves the sender's locked entry in place, so LabelStore doubles as the address's lifetime-of-ownership ledger while the registry continues to answer for live ownership.

The reason a label needs storing at all is that the chain never sees it. A name is hashed into a node before it reaches any contract, and hashing is one-way: from `joseph.dot` you can always compute the node, but from the node you can never recover the text. Since pricing and classification both read the label's length and shape, the string has to be kept deliberately. `LabelStore` is that record, and the only route back from a node to the name it came from.

UserStore is the user-claimed half. The bound owner is the only writer and prior values are snapshotted into a per-key history. It exists so that user-controlled records that do not belong to a name have a home that bills the user's own contract rather than polluting a shared resolver. The labels-only invariant is preserved by the split: nothing user-written ever lands on the protocol-managed side.

### Deployments

Addresses are recorded per network in `deployments/<network>/<chain-id>.json`, and published with each release as `deployments.json`. See [DEPLOYMENTS.md](./DEPLOYMENTS.md) for how a deployment is run and [RELEASE_ARTIFACTS.md](./RELEASE_ARTIFACTS.md) for what a release contains.

### Build and test

Builds and tests are run with Foundry. Fork tests use the local Paseo Asset Hub adapter described in [DEPLOYMENTS.md](./DEPLOYMENTS.md); ordinary unit, fuzz, and invariant tests run against Foundry's in-process EVM. A weekly benchmark measures the critical paths on pallet-revive against live Asset Hub state; see [CONTRIBUTING.md](./CONTRIBUTING.md#pallet-revive-benchmark).

## Security

Before deploying it for real use cases, you are responsible for:

- Reviewing the code yourself, we publish a reference, not a hardened production build
- Checking that the dependencies are up to date and free of known vulnerabilities
- Securing your own fork or deployment environment (keys, secrets, network configuration)
- Tracking the latest tagged release/commits for security fixes; older releases are not backported (exceptions might apply)

For Parity's security disclosure process, and Bug Bounty program, feel free to visit:  https://parity.io/bug-bounty

## Known limitations

The protocol carries a handful of constraints worth knowing before deploying or building against it. Most stem from the current pallet-revive runtime rather than from protocol design, and collapse to a no-op once the runtime gains the corresponding capability. [KNOWN_ISSUES.md](./KNOWN_ISSUES.md) is the consolidated reference; each issue is also described in full in the section its entry links to.

- **Deferred LabelStore deployment** (runtime). See [DotnsPopController](#deferred-labelstore-deployment).
- **No standalone user-status mapping** (current implementation). See [DotnsPopController](#dotnspopcontroller).
- **Clearing hides records rather than erasing them** (current implementation). See [Clearing records and subnames](#clearing-records-and-subnames).
- **Root-written storage refunds deposits nobody paid** (runtime). Releasing, reclaiming or revoking a name governance minted zeroes storage Root wrote, refunding a deposit that was never charged. See [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#4-root-written-storage-refunds-deposits-nobody-paid).
- **A revoked personhood holder stays registered in the gateway pallet** (gateway pallet). See [Revoking a name](#revoking-a-name) and [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#5-a-revoked-personhood-holder-stays-registered-in-the-gateway-pallet).
- **A grant strands a reservation queued before it** (current implementation). See [DotnsPopController](#dotnspopcontroller) and [KNOWN_ISSUES.md](./KNOWN_ISSUES.md#6-a-grant-strands-a-reservation-queued-before-it).

## License

Licensed under the MIT License. See [LICENSE](./LICENSE) and [NOTICE](./NOTICE). External interface definitions under `contracts/external/` retain their upstream licences (the SPDX header in each file is authoritative). Security policy and disclosure: see [SECURITY.md](./SECURITY.md).
