// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {Initializable} from "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {
    OwnableUpgradeable
} from "@openzeppelin/contracts-upgradeable/access/OwnableUpgradeable.sol";
import {
    ERC165Upgradeable
} from "@openzeppelin/contracts-upgradeable/utils/introspection/ERC165Upgradeable.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

import {IDotnsRegistrarOld} from "./IDotnsRegistrarOld.sol";
import {IDotnsReverseResolver} from "../resolvers/IDotnsReverseResolver.sol";
import {IPopRulesOld} from "../pop/IPopRulesOld.sol";
import {IDotnsCostModelRegistryOld} from "../pop/IDotnsCostModelRegistryOld.sol";
import {StringUtils} from "../utils/StringUtils.sol";
import {IDotnsRegistrarControllerOld} from "./IDotnsRegistrarControllerOld.sol";
import {IDotnsNameEscrowOld} from "../escrow/IDotnsNameEscrowOld.sol";
import {IDotnsNameWhitelistOld} from "../whitelist/IDotnsNameWhitelistOld.sol";
import {IStoreFactoryOld} from "../store/IStoreFactoryOld.sol";
import {IDotnsProtocolRegistryOld} from "../registry/IDotnsProtocolRegistryOld.sol";
import {IDotnsRegistryOld} from "../registry/IDotnsRegistryOld.sol";
import {DotnsConstantsOld} from "../utils/DotnsConstantsOld.sol";
import {LabelUtils} from "../utils/LabelUtils.sol";
import {RegistrationUtilsOld} from "../utils/RegistrationUtilsOld.sol";
import {StoreUtilsOld} from "../utils/StoreUtilsOld.sol";
import {SystemUtilsOld} from "../utils/SystemUtilsOld.sol";

/// @title dotNS Registrar Controller
/// @notice Allocates top-level labels using a commit reveal scheme.
/// @dev Orchestrates allocation, PoP validation, pricing enforcement, forward registry
/// wiring, default reverse resolution, and immutable store writing.
///
/// Tokenisation: the minted ERC721 tokenId is `uint256(node)`, where
/// `node = namehash(tldNode, labelhash)`. The registry stores a sentinel owner
/// (`address(0)`) for tokenised nodes and derives ownership from the ERC721 registrar for
/// authorisation.
/// @custom:security-contact admin@parity.io
contract DotnsRegistrarControllerOld is
    Initializable,
    UUPSUpgradeable,
    OwnableUpgradeable,
    ERC165Upgradeable,
    ReentrancyGuardTransient,
    IDotnsRegistrarControllerOld
{
    using StringUtils for *;
    using StoreUtilsOld for IStoreFactoryOld;

    /// @notice One role's membership and its admin role.
    /// @dev Member of the reserved AccessControl namespace, unused because gating is Root only.
    /// @param hasRole Whether an account holds the role.
    /// @param adminRole Admin role that manages the role.
    struct RoleData {
        mapping(address account => bool) hasRole;
        bytes32 adminRole;
    }

    /// @notice Reserved OpenZeppelin access-control namespace held at its ERC-7201 slot.
    /// @dev Declared and left unused so the namespace stays present in the layout. Its slot derives
    ///      from the label, disjoint from the sequential slots below, so it consumes none of them.
    /// @param _roles Role data keyed by role identifier.
    /// @custom:storage-location erc7201:openzeppelin.storage.AccessControl
    struct AccessControlStorage {
        mapping(bytes32 role => RoleData) _roles;
    }

    /// @notice Upper bound for commitment validity to cap storage griefing risk.
    uint256 public constant MAX_ALLOWED_COMMITMENT_AGE = 7 days;

    /// @notice Minimum age a commitment must reach before reveal.
    uint256 public minCommitmentAge;

    /// @notice Maximum age after which a commitment expires.
    uint256 public maxCommitmentAge;

    /// @notice Stores Mapping of commitment hashes to timestamp committed.
    mapping(bytes32 hash => uint256 timestamp) public commitments;

    /// @notice Cost-model version stamped on a commitment at commit time.
    /// @dev Recorded from the registry's current version when `commit` runs, so the reveal can bind
    ///      a registration to the version that was current then. A caller cannot commit against an
    ///      arbitrary earlier, cheaper version: the reveal rejects a `pricingVersion` that differs
    ///      from this stamp.
    mapping(bytes32 hash => uint256 version) public committedPricingVersion;

    /// @dev Reserved slot held so the sequential storage layout stays fixed across the in-place
    ///      upgrade. Unused: name eligibility lives in @custom:contract DotnsNameWhitelist.
    /// @custom:oz-renamed-from whiteList
    mapping(address account => bool retained) private __whiteListSlot;

    /// @notice Protocol-level address registry for all dotNS contracts.
    IDotnsProtocolRegistryOld public protocolRegistry;

    /// @dev Reserved storage space to allow for layout changes in the future. The retained
    ///      whitelist slot above holds one slot, so the gap holds 49 to keep the footprint fixed.
    uint256[49] private __gap;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @notice Initialises the registrar controller.
    /// @dev Callable once through the UUPS proxy; direct calls on the implementation revert
    /// with @custom:reverts InvalidInitialization, and any nested call outside an active
    /// initialiser scope reverts with @custom:reverts NotInitializing. Validates the
    /// commitment window bounds: `minAge` must be strictly positive (otherwise
    /// @custom:reverts MinCommitmentAgeZero) so a reveal cannot land in the same block as
    /// its commit; `maxAge` must exceed `minAge` (otherwise
    /// @custom:reverts MaxCommitmentAgeTooLow) and must stay within
    /// `MAX_ALLOWED_COMMITMENT_AGE` (otherwise @custom:reverts MaxCommitmentAgeTooHigh) before
    /// wiring the protocol registry.
    /// @param initialOwner Address that owns the contract once initialised.
    function initialize(
        address initialOwner,
        IDotnsProtocolRegistryOld registry,
        uint256 minAge,
        uint256 maxAge
    )
        external
        initializer
    {
        __ERC165_init();
        __Ownable_init(initialOwner);

        require(minAge > 0, MinCommitmentAgeZero());
        require(maxAge > minAge, MaxCommitmentAgeTooLow());
        require(maxAge <= MAX_ALLOWED_COMMITMENT_AGE, MaxCommitmentAgeTooHigh());

        protocolRegistry = registry;

        minCommitmentAge = minAge;
        maxCommitmentAge = maxAge;
    }

    /// @inheritdoc IDotnsRegistrarControllerOld
    function available(string calldata label) public view override returns (bool) {
        bytes32 node;
        (, node) = _validatedLabelNode(label);
        IDotnsRegistrarOld registrar =
            IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        return registrar.available(uint256(node));
    }

    /// @inheritdoc IDotnsRegistrarControllerOld
    function makeCommitment(Registration calldata registration)
        public
        pure
        override
        returns (bytes32 commitment)
    {
        commitment = keccak256(
            abi.encode(
                registration.label,
                registration.owner,
                registration.secret,
                registration.reserved,
                registration.maxPrice,
                registration.pricingVersion
            )
        );
    }

    /// @inheritdoc IDotnsRegistrarControllerOld
    function commit(bytes32 commitment) external override {
        uint256 prior = commitments[commitment];
        require(
            prior == 0 || prior + maxCommitmentAge <= block.timestamp,
            UnexpiredCommitmentExists(commitment)
        );

        commitments[commitment] = block.timestamp;
        committedPricingVersion[commitment] = _currentPricingVersion();
        emit NameCommitted(commitment);
    }

    /// @notice Reads the cost model's current version through the protocol registry.
    /// @dev Resolved at commit time so the stamp binds the version live then, not at reveal.
    /// @return pricingVersion The current cost-model version.
    function _currentPricingVersion() internal view returns (uint256 pricingVersion) {
        return IDotnsCostModelRegistryOld(protocolRegistry.get(DotnsConstantsOld.COST_MODEL))
            .currentVersion();
    }

    /// @inheritdoc IDotnsRegistrarControllerOld
    function register(Registration calldata registration) external payable override nonReentrant {
        (IDotnsRegistrarOld registrar, bytes32 labelhash, bytes32 node) =
            _requireAvailableLabel(registration.label);
        _consumeCommitment(registration);

        address escrow = _escrow();
        IPopRulesOld rules = IPopRulesOld(protocolRegistry.get(DotnsConstantsOld.POP_RULES));

        uint256 tokenId = uint256(node);
        bool isReclaim = registrar.exists(tokenId);

        // Runs before pricing: the price reads below enforce reservations against the new owner,
        // so a slot the previous holder left behind would otherwise block this registration.
        // Non-reclaim paths intentionally leave an existing reservation in place: the slot belongs
        // to the sibling controller that wrote it (e.g. the PoP queue head stamp), and clearing it
        // from here would brick that controller's release and advance paths.
        if (isReclaim) {
            _clearStaleReservation(rules, escrow, tokenId, registration.label);
        }

        bool isDirect = msg.sender == registration.owner;
        IPopRulesOld.PriceWithMeta memory priced;
        if (isDirect) {
            priced = rules.priceWithCheckAtVersion(
                registration.label, registration.owner, registration.pricingVersion
            );
        } else {
            priced = rules.priceWithoutCheckAtVersion(
                registration.label, registration.owner, registration.pricingVersion
            );
            if (priced.status == IPopRulesOld.PopStatus.Reserved) {
                (IPopRulesOld.PopStatus required,) = rules.classifyName(registration.label);
                if (required == IPopRulesOld.PopStatus.Reserved) {
                    revert IPopRulesOld.GovernanceReserved(registration.label);
                }
                revert IPopRulesOld.NameReserved(registration.label);
            }
            require(
                priced.userStatus >= priced.status,
                IPopRulesOld.OwnerStatusInsufficient(
                    registration.label, priced.userStatus, priced.status
                )
            );
        }

        uint256 totalCharged = priced.price;
        require(
            totalCharged <= registration.maxPrice,
            PriceExceedsMax(registration.label, totalCharged, registration.maxPrice)
        );
        require(msg.value >= totalCharged, InsufficientValue());

        IDotnsReverseResolver reverse;
        bool setReverseRecord;
        if (registration.reserved && isDirect) {
            reverse =
                IDotnsReverseResolver(protocolRegistry.get(DotnsConstantsOld.REVERSE_RESOLVER));
            setReverseRecord = bytes(reverse.nameOf(registration.owner)).length == 0;
        }

        _completeRegistration(
            registration, labelhash, node, priced.price, setReverseRecord, reverse, isReclaim
        );

        if (isReclaim) {
            _reclaimFromEscrow(escrow, tokenId, node, registration.owner);
        }

        _settleEscrow(escrow, tokenId, registration.owner, isDirect, totalCharged);

        if (msg.value > totalCharged) {
            uint256 refund = msg.value - totalCharged;
            (bool ok,) = payable(msg.sender).call{value: refund}("");
            if (ok) {
                emit OverpaymentRefunded(msg.sender, refund);
            } else {
                IDotnsNameEscrowOld(payable(escrow)).creditOverpayment{value: refund}(msg.sender);
            }
        }
    }

    /// @notice Settles every escrow side-effect of a successful registration.
    /// @dev Extracted to keep `register` under the stack-depth ceiling. On a direct
    ///      registration the full `chargeAmount` lands in the refundable deposit position
    ///      keyed to `nameOwner`. On a cross-payer registration the deposit position is
    ///      seeded with a zero amount so the release lifecycle stays reachable, and the same
    ///      `chargeAmount` routes to the protocol fee pot via `depositProtocolFee` keyed to
    ///      `msg.sender` as the payer.
    function _settleEscrow(
        address escrow,
        uint256 tokenId,
        address nameOwner,
        bool isDirect,
        uint256 chargeAmount
    )
        internal
    {
        uint256 depositAmount = isDirect ? chargeAmount : 0;
        _seedReleasePosition(escrow, tokenId, nameOwner, depositAmount);

        if (!isDirect && chargeAmount > 0) {
            IDotnsNameEscrowOld(payable(escrow)).depositProtocolFee{value: chargeAmount}(
                IDotnsNameEscrowOld.ProtocolFeeDepositParams({
                    tokenId: tokenId, payer: msg.sender, recipient: nameOwner
                })
            );
        }
    }

    /// @inheritdoc IDotnsRegistrarControllerOld
    function registerReserved(Registration calldata registration) external override nonReentrant {
        // Read Root once, up front. Everything below must stay callable under a substrate Root
        // origin, which has no account, so no branch may read `msg.sender`: the grant is checked
        // against `registration.owner`, the commitment is keyed on its own hash, and the mint
        // targets the owner.
        bool isRoot = SystemUtilsOld.originIsRoot();
        IDotnsNameWhitelistOld whitelist;
        if (!isRoot) {
            whitelist = _nameWhitelist();
            require(
                whitelist.isGrantedTo(registration.label, registration.owner),
                NameNotGranted(registration.label, registration.owner)
            );
        }

        (IDotnsRegistrarOld registrar, bytes32 labelhash, bytes32 node) =
            _requireAvailableLabel(registration.label);
        _consumeCommitment(registration);

        // Spend the grant before minting so a grant in the wrong state fails before any name is
        // issued. Root skips it: a governance mint must not consume a grant held by someone else.
        //
        // A consequence worth knowing: if Root mints a label that is `Claimed` or `Reserved` on
        // the whitelist, that record survives the mint. The beneficiary's own `registerReserved`
        // then fails `NameNotAvailable`, and the node stays in the whitelist's active set until
        // governance calls `revokeName`. Nothing is lost, but the grant is stranded.
        if (!isRoot) {
            whitelist.consume(registration.label, registration.owner);
        }

        address escrow = _escrow();
        uint256 tokenId = uint256(node);
        // `available` is true both for a never-minted label and for one the escrow still holds
        // past its redeem window, so a grant can land on either and this path has to serve both:
        // `DotnsRegistrar.register` rejects an id the escrow holds, so an existing token is
        // reclaimed rather than minted. Reserved-tier labels reach circulation only through this
        // function, so a released grant has no other route back out of custody.
        bool isReclaim = registrar.exists(tokenId);

        // No reverse record. `setReverseName` overwrites unconditionally, and the gate above lets
        // anyone submit for the beneficiary, so writing here would let a third party relabel
        // another address. The owner claims their own record through `claimReverseRecord`, which
        // checks ownership and writes only their own key.
        _completeRegistration(
            registration, labelhash, node, 0, false, IDotnsReverseResolver(address(0)), isReclaim
        );

        if (isReclaim) {
            _clearStaleReservation(
                IPopRulesOld(protocolRegistry.get(DotnsConstantsOld.POP_RULES)),
                escrow,
                tokenId,
                registration.label
            );
            _reclaimFromEscrow(escrow, tokenId, node, registration.owner);
        }

        // Seed the position last, after `reclaim` has deleted whatever the previous holder left
        // behind. A grant costs nothing, so there is no deposit to lock, but the position is also
        // the lifecycle marker: `release` rejects a token whose position carries no recipient, so
        // a name minted without one can never be released, never becomes reclaimable, and never
        // returns to circulation.
        _seedReleasePosition(escrow, tokenId, registration.owner, 0);
    }

    /// @inheritdoc IERC165
    function supportsInterface(bytes4 interfaceId)
        public
        view
        override(ERC165Upgradeable, IERC165)
        returns (bool)
    {
        return interfaceId == type(IDotnsRegistrarControllerOld).interfaceId
            || super.supportsInterface(interfaceId);
    }

    /// @notice Validates label shape and derives `(labelhash, node)`.
    /// @dev Delegates hashing to @custom:contract LabelUtils so the assembly sequence lives in
    /// exactly one place across the codebase. Error ownership stays on this interface: shape
    /// violations revert with `InvalidLabel()`; labels below the minimum length revert with
    /// `LabelTooShort(label)` so off-chain consumers can distinguish "shape-valid but below
    /// the policy minimum" from "shape-valid but already minted".
    function _validatedLabelNode(string calldata label)
        internal
        view
        returns (bytes32 labelhash, bytes32 node)
    {
        require(label.isSingleLabel(), InvalidLabel());
        require(bytes(label).length >= 3, LabelTooShort(label));
        (labelhash, node) = LabelUtils.deriveNode(protocolRegistry.tldNode(), label);
    }

    function _requireAvailableLabel(string calldata label)
        internal
        view
        returns (IDotnsRegistrarOld registrar, bytes32 labelhash, bytes32 node)
    {
        (labelhash, node) = _validatedLabelNode(label);
        registrar = IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR));
        require(registrar.available(uint256(node)), NameNotAvailable(label));
    }

    function _consumeCommitment(Registration calldata registration) internal {
        bytes32 commitment = makeCommitment(registration);
        uint256 committedAt = commitments[commitment];

        require(committedAt != 0, CommitmentNotFound(commitment));
        require(
            committedAt + minCommitmentAge <= block.timestamp,
            CommitmentTooNew(commitment, committedAt + minCommitmentAge, block.timestamp)
        );
        require(
            committedAt + maxCommitmentAge > block.timestamp,
            CommitmentTooOld(commitment, committedAt + maxCommitmentAge, block.timestamp)
        );

        uint256 stamped = committedPricingVersion[commitment];
        require(
            registration.pricingVersion == stamped,
            IDotnsCostModelRegistryOld.PricingVersionMismatch(stamped, registration.pricingVersion)
        );

        delete commitments[commitment];
        delete committedPricingVersion[commitment];
    }

    /// @notice Completes a commit-reveal registration: mints (or skips when reclaiming),
    /// wires forward registry, optionally sets the reverse record, and writes the owner's
    /// Store.
    /// @dev On a fresh mint the triad of mint + forward-registry + store-write is delegated
    /// to @custom:function RegistrationUtils.registerAndStore, the single canonical implementation
    /// shared across every dotNS registration flow. On a reclaim the mint step is skipped (the
    /// escrow has already moved custody) and only the registry wiring and store write run.
    /// Reverse-record setting and the priced-registration event stay here because they are
    /// commit-reveal-specific policy.
    function _completeRegistration(
        Registration calldata registration,
        bytes32 labelhash,
        bytes32 node,
        uint256 baseCost,
        bool setReverseRecord,
        IDotnsReverseResolver reverse,
        bool isReclaim
    )
        internal
    {
        address labelStore;
        if (!isReclaim) {
            labelStore = RegistrationUtilsOld.registerAndStore(
                RegistrationUtilsOld.RegistrationContext({
                    protocolRegistry: protocolRegistry,
                    user: registration.owner,
                    label: registration.label,
                    labelhash: labelhash,
                    node: node
                })
            );
        } else {
            // Registry reset on reclaim is deferred until after `escrow.reclaim` runs (see
            // @custom:function register) so the registry's `ownerOf` check sees the new holder.
            IStoreFactoryOld factory =
                IStoreFactoryOld(protocolRegistry.get(DotnsConstantsOld.STORE_FACTORY));
            string memory fullName = string.concat(registration.label, protocolRegistry.tld());
            labelStore = factory.writeNewLabel(registration.owner, node, fullName);
        }

        if (setReverseRecord) {
            reverse.setReverseName(
                registration.owner, string.concat(registration.label, protocolRegistry.tld())
            );
        }

        emit NameRegistered(registration.label, labelhash, registration.owner, baseCost, labelStore);
    }

    /// @notice Returns the configured name escrow from the protocol registry.
    function _escrow() internal view returns (address escrow) {
        escrow = protocolRegistry.get(DotnsConstantsOld.NAME_ESCROW);
        require(escrow != address(0), EscrowNotConfigured());
    }

    /// @notice Clears the base-name reservation that the previous holder of a reclaimed name still
    ///         owns.
    /// @dev Shared by both registration paths so their reclaim clean-up cannot drift apart. The
    ///      previous holder may own a reservation on the name's base name, written by a sibling
    ///      controller (e.g. the PoP queue head stamp). Once the name moves on, that slot is
    ///      garbage, and left alone it blocks the base name for everyone else until it expires.
    ///      Only a slot owned by the previous holder is cleared; a slot held by anyone else is
    ///      still theirs and stays. Must run before `escrow.reclaim`, which deletes the position
    ///      the previous holder is read from. Reads no `msg.sender`, so it is safe under a Root
    ///      origin: `PopRules` sees this controller as its caller either way.
    /// @param rules Configured PopRules.
    /// @param escrow Configured name escrow.
    /// @param tokenId Token being reclaimed.
    /// @param label Label being registered.
    function _clearStaleReservation(
        IPopRulesOld rules,
        address escrow,
        uint256 tokenId,
        string calldata label
    )
        internal
    {
        string memory baseName = rules.stripDigits(label);
        if (!baseName.isSingleLabelMemory()) return;

        (address reservationOwner,) = rules.getBaseNameReservation(baseName);
        address previousHolder =
            IDotnsNameEscrowOld(payable(escrow)).getReleasePosition(tokenId).recipient;
        if (reservationOwner != address(0) && reservationOwner == previousHolder) {
            rules.releaseReservationForReclaim(baseName, previousHolder);
        }
    }

    /// @notice Takes a name out of escrow custody and repoints the forward registry at its new
    ///         holder.
    /// @dev Shared by both registration paths so the ordering constraint lives in one place: the
    ///      registry write must follow `escrow.reclaim`, because `setOwner` checks `ownerOf` and
    ///      would otherwise see the escrow rather than `newOwner`. Without the rewrite the prior
    ///      owner's resolver pointer follows the name to its new holder.
    /// @param escrow Configured name escrow.
    /// @param tokenId Token being reclaimed, equal to `uint256(node)`.
    /// @param node Namehash of the label, as the forward registry keys it.
    /// @param newOwner Address taking custody of the name.
    function _reclaimFromEscrow(
        address escrow,
        uint256 tokenId,
        bytes32 node,
        address newOwner
    )
        internal
    {
        IDotnsNameEscrowOld(payable(escrow)).reclaim(tokenId, newOwner);
        IDotnsRegistryOld(protocolRegistry.get(DotnsConstantsOld.REGISTRY)).setOwner(node, newOwner);
    }

    /// @notice Opens the escrow release position that every registration path must leave behind.
    /// @dev The single construction site for a position, so "every minted name is releasable" is
    ///      one rule rather than one per path. `amount` is the refundable deposit and may be zero:
    ///      `DotnsNameEscrow` treats `recipient` as the presence sentinel, so a zero-amount
    ///      position is still a position. Cross-payer registrations seed zero because the charge
    ///      goes to the protocol fee pot instead, and grant-backed reserved registrations seed
    ///      zero because they charge nothing at all. In both cases the position carries no value
    ///      and exists only so `release`, `redeem` and `reclaim` stay reachable.
    /// @param escrow Configured name escrow.
    /// @param tokenId Token the position is keyed to.
    /// @param recipient Address the deposit (when non-zero) and the lifecycle are keyed to.
    /// @param amount Refundable deposit to lock, forwarded as `msg.value`.
    function _seedReleasePosition(
        address escrow,
        uint256 tokenId,
        address recipient,
        uint256 amount
    )
        internal
    {
        IDotnsNameEscrowOld(payable(escrow)).deposit{value: amount}(
            IDotnsNameEscrowOld.DepositParams({
                tokenId: tokenId, asset: address(0), amount: amount, recipient: recipient
            })
        );
    }

    /// @notice Returns the release this network declares it runs, read live from the protocol
    ///         registry so every dotNS contract reports one synchronised value.
    /// @dev Mirror of `IDotnsProtocolRegistry.protocolVersion`, kept under the historical
    ///      `version()` selector for ABI compatibility. It reports the network's declaration,
    ///      not this contract's build; per-contract identity is the codehash declared on the
    ///      registry.
    /// @return versionString Declared release as bare semver, empty when never declared.
    function version() external view virtual returns (string memory versionString) {
        versionString = protocolRegistry.protocolVersion();
    }

    /// @notice Returns the configured name whitelist from the protocol registry.
    function _nameWhitelist() internal view returns (IDotnsNameWhitelistOld whitelist) {
        address configured = protocolRegistry.get(DotnsConstantsOld.NAME_WHITELIST);
        require(configured != address(0), WhitelistNotConfigured());
        whitelist = IDotnsNameWhitelistOld(configured);
    }

    /// @inheritdoc UUPSUpgradeable
    function _authorizeUpgrade(address newImplementation) internal override onlyOwner {}
}
