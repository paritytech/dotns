#!/usr/bin/env bash
set -euo pipefail

# Checks the two things the dotNS gateway pallet on the target network needs before
# DotnsPopController is upgraded to this build.
#
# It calls the current entrypoints. This build of the controller has only `issueDeviceName`,
# `issueDeviceNameWithReservation` and `issuePersonhoodName`. A gateway that still encodes the
# entrypoints they replaced reverts on every issuance and reservation. The spec version does
# not settle which one a runtime carries, so this reads the runtime metadata and looks for
# `AccountAlreadyHasDeviceName`, an error the pallet gained together with the current
# entrypoints.
#
# It dispatches straight to the controller. The controller accepts a gateway call only when
# Root is its immediate caller. A gateway that dispatches through an intermediate contract
# reaches the controller with that contract as the caller, so every call reverts. This reads
# `DotnsGateway.DispatcherAddress` and compares it with the manifest.
#
# Both are runtime state, which the ETH-RPC adapter cannot read, so they come from a node's
# JSON-RPC.
#
# Usage:
#   scripts/shell/check-gateway.sh
#   SUBSTRATE_RPC_URL=https://paseo-asset-hub-next-rpc.polkadot.io ...
#   DOTNS_NETWORK=paseo-assethub DOTNS_CHAIN_ID=420420417 ...

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

SUBSTRATE_RPC_URL="${SUBSTRATE_RPC_URL:-https://paseo-asset-hub-next-rpc.polkadot.io}"
NETWORK="${DOTNS_NETWORK:-paseo-assethub}"
CHAIN_ID="${DOTNS_CHAIN_ID:-420420417}"
manifest="deployments/${NETWORK}/${CHAIN_ID}.json"

# Where `DotnsGateway.DispatcherAddress` is stored: twox128("DotnsGateway"), then
# twox128("DispatcherAddress").
DISPATCHER_PALLET_PREFIX="57ca9018d648b40a8286a471e82c3808"
DISPATCHER_ITEM_PREFIX="f31ce5ec278db3dff6304333f0019302"
DISPATCHER_STORAGE="0x${DISPATCHER_PALLET_PREFIX}${DISPATCHER_ITEM_PREFIX}"

SUBSTRATE_RPC_URL="$SUBSTRATE_RPC_URL" MANIFEST="$manifest" DISPATCHER_STORAGE="$DISPATCHER_STORAGE" python3 - <<'PY'
import json, os, sys, time, urllib.request

rpc = os.environ["SUBSTRATE_RPC_URL"]
controller = json.load(open(os.environ["MANIFEST"]))["DotnsPopController"].lower()
# An error the gateway pallet declares since it calls the current controller entrypoints.
CURRENT_ENTRYPOINTS_MARKER = b"AccountAlreadyHasDeviceName"


def call(method, params):
    last = None
    for attempt in range(3):
        try:
            request = urllib.request.Request(
                rpc,
                data=json.dumps(
                    {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
                ).encode(),
                headers={"content-type": "application/json", "user-agent": "dotns-check-gateway"},
            )
            return json.load(urllib.request.urlopen(request, timeout=60)).get("result")
        except Exception as error:  # noqa: BLE001 - anything transient deserves the retry
            last = error
            time.sleep(1 + 2 * attempt)
    raise last


failed = False

spec = call("state_getRuntimeVersion", [])["specVersion"]
metadata = bytes.fromhex(call("state_getMetadata", [])[2:])
if CURRENT_ENTRYPOINTS_MARKER in metadata:
    print(f"check-gateway: the gateway of spec {spec} calls the current entrypoints")
else:
    failed = True
    print(
        "check-gateway: FAILED\n"
        f"  the gateway pallet of spec {spec} on {rpc} still calls the removed entrypoints\n"
        "The network needs a runtime with individuality-community v0.3.7 or later before the "
        "controller is upgraded.",
        file=sys.stderr,
    )

dispatcher = call("state_getStorage", [os.environ["DISPATCHER_STORAGE"]])
if not dispatcher:
    failed = True
    print(f"check-gateway: FAILED\n  no dispatcher address is set on {rpc}", file=sys.stderr)
elif dispatcher.lower() != controller:
    failed = True
    print(
        "check-gateway: FAILED\n"
        f"  the gateway dispatches to {dispatcher}\n"
        f"  the manifest's DotnsPopController is {controller}\n"
        "Root has to point the pallet at the controller with "
        "`DotnsGateway.set_dispatcher_address` before the controller is upgraded.",
        file=sys.stderr,
    )
else:
    print(f"check-gateway: the gateway dispatches to DotnsPopController {controller}")

sys.exit(1 if failed else 0)
PY
