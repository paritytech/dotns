// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: © 2026 Parity Technologies
pragma solidity ^0.8.34;

import {IDotnsRegistrarOld} from "../registrars/IDotnsRegistrarOld.sol";
import {IDotnsRegistryOld} from "../registry/IDotnsRegistryOld.sol";
import {IDotnsProtocolRegistryOld} from "../registry/IDotnsProtocolRegistryOld.sol";
import {IStoreFactoryOld} from "../store/IStoreFactoryOld.sol";
import {StoreUtilsOld} from "./StoreUtilsOld.sol";
import {DotnsConstantsOld} from "./DotnsConstantsOld.sol";

/// @title dotNS Registration Utilities Library
/// @notice Single canonical implementation of the "mint + forward-registry + store-write"
///         triad used by every dotNS registration flow.
/// @dev Exists so that every controller (public commit-reveal, gateway path, future
///      privileged flows) calls the same sequence. Without this library each controller
///      re-implements the sequence, and the implementations drift.
/// @dev Scope: this library is deliberately minimal. It only performs the steps
///      that every registration flow needs regardless of policy:
///        1. Mint the ERC721 name token on the base registrar.
///        2. Write the forward registry entry (node => owner + default resolver).
///        3. Resolve the per-user `LabelStore` (deploying on demand) so the caller
///           can pass it back. The registrar writes the labels-only store entry
///           internally.
///      Flow-specific concerns (pricing, reverse-record setting, chat-key persistence,
///      reservation queue mutation) stay inside the calling controller.
/// @custom:security-contact admin@parity.io
library RegistrationUtilsOld {
    using StoreUtilsOld for IStoreFactoryOld;

    /// @notice Inputs describing a single name registration.
    /// @dev Passed as a struct so callers do not have to thread a growing positional
    ///      argument list, and so future additions (e.g. a subname parent node) can
    ///      be made additively without breaking call sites.
    /// @param protocolRegistry The protocol-level address registry for sibling lookups.
    /// @param user Address receiving the name.
    /// @param label Human-readable label (without the TLD).
    /// @param labelhash `keccak256(bytes(label))`.
    /// @param node `namehash(tldNode, labelhash)`.
    struct RegistrationContext {
        IDotnsProtocolRegistryOld protocolRegistry;
        address user;
        string label;
        bytes32 labelhash;
        bytes32 node;
    }

    /// @notice Resolved sibling contracts for a registration call.
    /// @dev Held as a struct internally so the helper can pass a single value to the
    ///      downstream steps rather than three separate locals. Never returned to
    ///      callers; kept in memory for the lifetime of one `registerAndStore`.
    struct Siblings {
        IDotnsRegistrarOld registrar;
        IDotnsRegistryOld registry;
        IStoreFactoryOld storeFactory;
    }

    /// @notice Performs the canonical mint + forward-registry + store-write sequence.
    /// @dev Callable by any authorised controller. Emits no events; each controller
    ///      emits its own flow-level event after this returns, so behavioural drift
    ///      between flows stays contained at the emission layer rather than at the
    ///      underlying state-transition layer. Store authorisation is resolved against the
    ///      protocol registry on every write (@custom:function StoreAuth.isStoreWriter), so no
    ///      per-store allowlist bookkeeping is needed here.
    /// @dev The registrar writes the `LabelStore` entry directly inside `register`
    ///      so this helper deliberately does not call `StoreUtils.writeNewLabel`.
    ///      Doing it twice would deploy or touch the store on every flow and
    ///      could conflict with the registrar's locked-entry semantics.
    /// @param context Registration inputs. See @custom:struct RegistrationContext.
    /// @return labelStore The resolved or newly deployed `LabelStore` address for `context.user`.
    function registerAndStore(RegistrationContext memory context)
        internal
        returns (address labelStore)
    {
        Siblings memory siblings = _resolveSiblings(context.protocolRegistry);

        registerName(
            siblings.registrar, siblings.registry, context.node, context.user, context.label
        );

        labelStore = siblings.storeFactory.getLabelStore(context.user);
    }

    /// @notice Mints the name token for `node` to `user` and points the forward registry at
    /// them: the first two steps of the triad.
    /// @dev For a controller that already holds the registrar and registry addresses, so it
    ///      runs the same steps as @custom:function registerAndStore without resolving them
    ///      again. A non-empty `label` makes the registrar write the owner's `LabelStore` entry;
    ///      an empty one leaves the store write to the caller.
    /// @param registrar The base registrar.
    /// @param registry The forward registry.
    /// @param node `namehash(tldNode, labelhash)`.
    /// @param user Address receiving the name.
    /// @param label Label for the registrar's store write, or empty to skip it.
    function registerName(
        IDotnsRegistrarOld registrar,
        IDotnsRegistryOld registry,
        bytes32 node,
        address user,
        string memory label
    )
        internal
    {
        registrar.register(uint256(node), user, label);
        registry.setOwner(node, user);
    }

    /// @notice Resolves sibling contracts via the protocol registry.
    /// @dev Exists so that resolution is one round-trip through a single helper and
    ///      not duplicated inline at every call site. If protocol-registry key
    ///      conventions change, the change lands here.
    function _resolveSiblings(IDotnsProtocolRegistryOld protocolRegistry)
        private
        view
        returns (Siblings memory siblings)
    {
        siblings = Siblings({
            registrar: IDotnsRegistrarOld(protocolRegistry.get(DotnsConstantsOld.REGISTRAR)),
            registry: IDotnsRegistryOld(protocolRegistry.get(DotnsConstantsOld.REGISTRY)),
            storeFactory: IStoreFactoryOld(protocolRegistry.get(DotnsConstantsOld.STORE_FACTORY))
        });
    }
}
