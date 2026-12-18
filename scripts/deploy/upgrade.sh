#!/usr/bin/env bash
set -euo pipefail

# Runs a single step of an in-place upgrade against the resolved deployer account. A step
# deploys the implementations it needs and writes the calls Root has to make to
# root-calls/<network>/<Step>.json. It reuses the shared forge flags from _account.sh (legacy,
# slow, and the gas limit matching the block gas limit) so a deployment cannot drift from the
# deploy pipeline. The step resolves its target proxies from the on-disk manifest and runs the
# OpenZeppelin layout diff before it deploys; the simulation is never skipped.
#
# The deployer account pays for the deployments and needs no role on the contracts.
# `scripts/js/root-call.mjs` turns the plan into the call for Root.
#
# Usage:
#   SCRIPT=<Step> ACCOUNT_NAME=<keystore> RPC_URL=<network> ./scripts/deploy/upgrade.sh
#
#   SCRIPT              Name of a step in scripts/deploy, without the .s.sol suffix.
#   ACCOUNT_NAME        Foundry keystore account, passed to forge as --account.
#   RPC_URL             Network RPC alias or URL, same meaning as the deploy runner.
#   DEPLOYMENT_NETWORK  Optional manifest subdirectory override, same meaning as
#                       the deploy runner.

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"

SCRIPT="${SCRIPT:?set SCRIPT to the name of a step in scripts/deploy}"
UPGRADE_SCRIPT_GAS_LIMIT=1000000000000

# shellcheck source=scripts/deploy/_account.sh
. "$(dirname "$0")/_account.sh"

# Exported only when set so the forge script resolves the same manifest folder the
# deploy runner does; sourcing .env does not auto-export.
if [ -n "${DEPLOYMENT_NETWORK:-}" ]; then
  export DEPLOYMENT_NETWORK
fi

# A step that upgrades many proxies loads every artefact it validates into memory, and memory
# expansion gas is quadratic, so its simulation runs past the limit the deploy pipeline uses.
# The limit bounds the script's own execution only: each broadcast transaction is estimated
# on its own.
export FOUNDRY_BLOCK_GAS_LIMIT="$UPGRADE_SCRIPT_GAS_LIMIT"
for i in "${!FORGE_DEPLOY_ARGS[@]}"; do
  if [ "${FORGE_DEPLOY_ARGS[$i]}" = "--gas-limit" ]; then
    FORGE_DEPLOY_ARGS[i + 1]="$UPGRADE_SCRIPT_GAS_LIMIT"
  fi
done

forge script "scripts/deploy/${SCRIPT}.s.sol:${SCRIPT}" "${FORGE_DEPLOY_ARGS[@]}" -vvvvv
